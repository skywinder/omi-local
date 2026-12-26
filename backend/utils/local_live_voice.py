"""Match bounded windows of session-local PCM independently of live transcription."""

import asyncio
from bisect import bisect_right
from dataclasses import dataclass
import io
import threading
import wave
import weakref

from utils.async_tasks import create_named_task
from utils.executors import run_blocking, sync_executor
from utils.observability.fallback import record_fallback


_BYTES_PER_SECOND = 32000  # Paired capture and WLK use mono PCM16 at 16 kHz.
_WINDOW = 24 * _BYTES_PER_SECOND
_STEP = 6 * _BYTES_PER_SECOND
_MAX_WINDOWS = 1024
_SCAN_SLOTS = threading.BoundedSemaphore(2)
_sessions = weakref.WeakSet()
_sessions_lock = threading.Lock()


def invalidate(uid):
    """A committed change on a request thread also retracts idle live labels."""
    with _sessions_lock:
        sessions = [session for session in _sessions if session.uid == uid]
    for session in sessions:
        try:
            session.loop.call_soon_threadsafe(session.profiles_changed)
        except RuntimeError:
            pass  # Its event loop has already closed.


@dataclass
class EvidenceWindow:
    start: float
    end: float
    turns: list


def _scan(uid, pcm, start):
    # Import only for the local paired path, never while bootstrapping cloud routes.
    from database.local_voice_profiles import generation, snapshot
    from utils.local_voice_engine import analyze_clip, match_turns

    token, profiles = snapshot(uid)
    turns = []
    names = {}
    if profiles:
        wav = io.BytesIO()
        with wave.open(wav, 'wb') as output:
            output.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
            output.writeframes(pcm)
        space, measured = analyze_clip(wav.getvalue(), spaces={p['space'] for p in profiles.values()})
        matched = match_turns(space, measured, profiles)
        # Keep only times + identities in preview history; embeddings expire here.
        turns = [
            {'start': start + t['start'], 'end': start + t['end'], 'speaker': matched.get(t['speaker'], '')}
            for t in measured
        ]
        names = {target: profiles[target]['name'] for target in matched.values()}
    if profiles and generation(uid) != token:
        return None
    return token, names, EvidenceWindow(start, start + len(pcm) / _BYTES_PER_SECOND, turns)


class LiveVoiceIdentity:
    def __init__(self, uid, on_update):
        self.uid = uid
        self.on_update = on_update
        self.loop = asyncio.get_running_loop()
        self.closed = False
        self.started = False
        self.busy = False
        self.epoch = 0
        self.floor = 0
        self.end = 0
        self.last_attempt = 0
        self.pcm = bytearray()
        self.token = None
        self.names = {}
        self.windows = []
        self.starts = []
        self.degraded = False
        with _sessions_lock:
            _sessions.add(self)

    def start(self):
        self.started = True
        self._schedule()

    def reset(self, floor):
        self.epoch += 1
        self.floor = round(floor * _BYTES_PER_SECOND)
        self.last_attempt = max(self.floor, self.end)
        self.pcm.clear()
        self.windows.clear()
        self.starts.clear()
        self.names.clear()

    def profiles_changed(self):
        if not self.closed:
            self.token = None
            self.reset(self.end / _BYTES_PER_SECOND)
            self.on_update()

    def close(self):
        self.closed = True
        self.reset(self.end / _BYTES_PER_SECOND)
        with _sessions_lock:
            _sessions.discard(self)

    def feed(self, pcm, end):
        if self.closed:
            return
        self.end = end
        keep = min(len(pcm), _WINDOW, max(0, end - self.floor))
        if keep:
            excess = len(self.pcm) + keep - _WINDOW
            if excess > 0:
                del self.pcm[:excess]
            self.pcm.extend(memoryview(pcm)[-keep:])
        self._schedule()

    def _schedule(self):
        if (self.closed or not self.started or self.busy or len(self.pcm) < _STEP
                or self.end - self.last_attempt < _STEP):
            return
        self.last_attempt = self.end
        if not _SCAN_SLOTS.acquire(blocking=False):
            return
        self.busy = True
        start = (self.end - len(self.pcm)) / _BYTES_PER_SECOND
        create_named_task(self._run(self.epoch, bytes(self.pcm), start), name='local-live-voice')

    async def _run(self, epoch, pcm, start):
        try:
            # The bounded worker finishes even if this socket closes. close/reset
            # invalidate its epoch; reconnects cannot start unbounded engine calls.
            result = await run_blocking(sync_executor, _scan, self.uid, pcm, start)
            if self.closed or epoch != self.epoch:
                return
            if result is None:
                self.profiles_changed()
                return
            token, names, window = result
            if token != self.token:
                self.windows.clear()
                self.starts.clear()
                self.names.clear()
                self.token = token
            self.names.update(names)
            self._replace(window)
            self.degraded = False
            self.on_update()
        except Exception:
            if not self.closed and epoch == self.epoch:
                self.windows.clear()
                self.starts.clear()
                self.names.clear()
                self.on_update()
                if not self.degraded:
                    self.degraded = True
                    record_fallback(component='stt_selection', from_mode='local_voice_profile',
                                    to_mode='unlabeled', reason='other', outcome='degraded')
        finally:
            _SCAN_SLOTS.release()
            self.busy = False
            self._schedule()

    def _replace(self, window):
        # New inference owns all of its time range, including uncertain results.
        # Labels from a preceding window cannot survive inside a revised overlap.
        while self.windows and self.windows[-1].start >= window.start:
            self.windows.pop()
            self.starts.pop()
        if self.windows:
            self.windows[-1].end = min(self.windows[-1].end, window.start)
        self.windows.append(window)
        self.starts.append(window.start)
        if len(self.windows) > _MAX_WINDOWS:
            del self.windows[0], self.starts[0]

    def label(self, start, end):
        if not self.names or end <= start:
            return {}
        from utils.local_voice_engine import target_for_interval

        index = max(0, bisect_right(self.starts, start) - 1)
        selected = []
        covered_end = start
        while index < len(self.windows):
            window = self.windows[index]
            if window.start >= end or window.start > covered_end:
                break
            for turn in window.turns:
                left = max(window.start, start, turn['start'])
                right = min(window.end, end, turn['end'])
                if right > left:
                    selected.append({'start': left, 'end': right, 'speaker': turn['speaker']})
            covered_end = max(covered_end, window.end)
            if covered_end >= end:
                break
            index += 1
        if covered_end < end:
            return {}
        target = target_for_interval(start, end, selected, {t['speaker']: t['speaker'] for t in selected if t['speaker']})
        if target == 'self':
            return {'is_user': True, 'speaker_label_source': 'auto'}
        if target is not None and target in self.names:
            return {'person_id': target, 'person_name': self.names[target], 'speaker_label_source': 'auto'}
        return {}
