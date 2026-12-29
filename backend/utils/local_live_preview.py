"""Optional RAM-only WLK preview. Finished-WAV transcription remains separate."""

from __future__ import annotations

import asyncio
import json
import logging
import math
import os
import re
import uuid
from urllib.parse import urlsplit

import websockets
from websockets.exceptions import ConnectionClosed

from utils.async_tasks import create_named_task, drain_tasks
from utils.local_live_voice import LiveVoiceIdentity
from utils.observability.fallback import record_fallback

logger = logging.getLogger(__name__)


def normalize_translation_language(value) -> str | None:
    if not isinstance(value, str):
        return None
    value = value.strip().lower()
    return value if re.fullmatch(r'[a-z]{2,3}', value) else None


def normalize_translation_languages(language, other_language=None):
    language = normalize_translation_language(language)
    if other_language in (None, ''):
        return language, None
    other_language = normalize_translation_language(other_language)
    if not language or not other_language or language == other_language:
        return None, None
    return language, other_language


def normalize_translation_revision(value):
    return value if type(value) is int and 0 <= value <= 9007199254740991 else None


def preview_url() -> str | None:
    value = os.getenv('OMI_LOCAL_LIVE_PREVIEW_URL', '').strip()
    if not value:
        return None
    url = urlsplit(value)
    if (url.scheme != 'ws' or url.hostname != '127.0.0.1' or not url.port
            or url.path != '/asr' or url.query or url.fragment or url.username or url.password):
        raise ValueError('Live preview requires ws://127.0.0.1:<port>/asr')
    return value


class PreviewSegment:
    """Project authoritative provider snapshots without inventing speaker labels.

    WLK's full mode supplies committed lines plus distinct pending buffers.
    Revisions replace the complete local preview, including retracted rows.
    """

    def __init__(self):
        self.id = f'local-preview-{uuid.uuid4()}'
        self.text = ''
        self.segments = []
        self.revision = 0
        self.diarization = False
        self.configured_diarization = False
        self.provider = 'custom-live'
        self.last_snapshot = None
        self.last_audio_seconds = 0.0
        self.voice = None
        self.last_translation_revision = None
        self.conversation_floor = 0.0
        self.awaiting_speech = False
        self.previous_draft = ''
        self.previous_cumulative = ''
        self.withdrawn = None

    @staticmethod
    def _pending_line(line):
        return line.get('is_draft') is True or line.get('start') is None or line.get('end') is None

    def begin_conversation(self, audio_seconds):
        now = self.last_snapshot or {}
        self.previous_draft = ' '.join(now.get(k, '').strip() for k in ('buffer_diarization', 'buffer_transcription')
                                       if isinstance(now.get(k), str) and now[k].strip())
        self.previous_cumulative = ' '.join(row.get('text', '').strip() for row in now.get('lines', [])
                                            if isinstance(row, dict) and row.get('speaker') != -2
                                            and self._pending_line(row) and isinstance(row.get('text'), str))
        self.withdrawn = None
        self.conversation_floor = audio_seconds
        if self.voice is not None:
            self.voice.reset(audio_seconds)
        self.awaiting_speech = True
        self.segments = []
        self.text = ''
        self.revision += 1
        return {'type': 'local_transcript_snapshot', 'preview_id': self.id,
                'revision': self.revision, 'segments': []}

    def resume_after_silence(self, onset_seconds):
        if self.awaiting_speech:
            self.conversation_floor = max(self.conversation_floor, onset_seconds)
            self.awaiting_speech = False
            if self.voice is not None:
                self.voice.reset(self.conversation_floor)

    def configure(self, message: dict) -> None:
        # WLK emits a placeholder speaker even with diarization disabled. Only
        # an explicit capability authorizes interpreting provider labels.
        self.diarization = self.configured_diarization = message.get('diarization') is True
        provider = message.get('stt_provider')
        if isinstance(provider, str) and re.fullmatch(r'[A-Za-z0-9._-]{1,64}', provider):
            self.provider = provider

    @staticmethod
    def _time(value, duration: float) -> float:
        if isinstance(value, str) and re.fullmatch(r'\d+:\d{2}:\d{2}(?:\.\d+)?', value):
            hours, minutes, seconds = value.split(':')
            if int(minutes) >= 60 or float(seconds) >= 60:
                raise ValueError('Invalid preview timestamp')
            value = int(hours) * 3600 + int(minutes) * 60 + float(seconds)
        if (isinstance(value, bool) or not isinstance(value, (float, int))
                or not math.isfinite(value) or value < 0 or value > duration + 0.1):
            raise ValueError('Invalid preview timestamp')
        return min(float(value), duration)

    def _speaker(self, value):
        if not self.diarization:
            return None, -1
        if isinstance(value, str) and re.fullmatch(r'SPEAKER_\d+', value):
            value = int(value.split('_')[1])
        if type(value) is int and 0 <= value <= 9999:
            return f'SPEAKER_{value:02d}', value
        return None, -1

    def _row(self, key, text, start, end, *, speaker=None, translations=None, draft=False):
        label, number = self._speaker(speaker) if not draft else (None, -1)
        return {'id': f'{self.id}-{key}', 'text': text, 'start': start, 'end': end,
                'speaker': label, 'speaker_id': number, 'is_user': False,
                'stt_provider': self.provider, 'is_draft': draft,
                'translations': translations or []}

    @staticmethod
    def _translations(line):
        result = []
        for translation in line.get('translations') or []:
            if (isinstance(translation, dict) and isinstance(translation.get('lang'), str)
                    and isinstance(translation.get('text'), str)
                    and translation['lang'].strip() and translation['text'].strip()):
                result.append({'lang': translation['lang'].strip(), 'text': translation['text'].strip()})
        return result

    def update(self, snapshot: dict, audio_seconds: float) -> dict | None:
        if self.awaiting_speech or 'lines' not in snapshot or 'buffer_transcription' not in snapshot:
            return None
        lines = snapshot['lines']
        if not isinstance(lines, list) or any(not isinstance(line, dict) for line in lines):
            raise ValueError('Invalid preview lines')
        lines = [line for line in lines if line.get('speaker') != -2 and line.get('text')]
        if any(not isinstance(line['text'], str) for line in lines):
            raise ValueError('Invalid preview text')
        pending = [snapshot.get(name, '') for name in ('buffer_diarization', 'buffer_transcription')]
        if any(not isinstance(text, str) for text in pending):
            raise ValueError('Invalid preview buffer')
        segments = []
        hypotheses = []
        for index, line in enumerate(lines):
            # A provider can send timed turns and an unfinished hypothesis in
            # the same snapshot. Only the unfinished row belongs in the bubble.
            if self._pending_line(line):
                hypotheses.append(line['text'].strip())
                continue
            original_start = self._time(line['start'], audio_seconds)
            original_end = self._time(line['end'], audio_seconds)
            start, end = original_start, original_end
            if end < start:
                raise ValueError('Invalid preview range')
            if self.conversation_floor and end <= self.conversation_floor:
                continue
            start, end = max(0.0, start - self.conversation_floor), end - self.conversation_floor
            if segments and start < segments[-1]['start']:
                raise ValueError('Unordered preview timestamps')
            if line['text'].strip():
                row = self._row(f'line-{index}', line['text'].strip(), start, end,
                                speaker=line.get('speaker'), translations=self._translations(line))
                # The text of a line straddling a silence cut can contain
                # another speaker from the previous conversation.
                if self.voice is not None and original_start >= self.conversation_floor:
                    row.update(self.voice.label(original_start, original_end))
                segments.append(row)
        cumulative = ' '.join(hypotheses)
        if self.previous_cumulative and cumulative.startswith(self.previous_cumulative):
            cumulative = cumulative[len(self.previous_cumulative):].strip()
        draft = ' '.join(text.strip() for text in pending if text.strip())
        if self.previous_draft:
            if draft.startswith(self.previous_draft):
                draft = draft[len(self.previous_draft):].strip()
            else:
                self.previous_draft = ''
        draft = ' '.join(part for part in (cumulative, draft) if part)
        short_preview = 'omi_preview_span' in snapshot
        if short_preview:
            span = snapshot['omi_preview_span']
            if not isinstance(span, list) or len(span) not in (0, 2):
                raise ValueError('Invalid short preview span')
            if span and pending[1].strip():
                start, end = (self._time(value, audio_seconds) for value in span)
                if end < start or end - start > 2.001:
                    raise ValueError('Invalid short preview duration')
                if end > self.conversation_floor:
                    segments.append(self._row('draft', pending[1].strip(),
                                              max(0.0, start - self.conversation_floor),
                                              end - self.conversation_floor, draft=True))
        elif draft:
            segments.append(self._row('draft', draft, segments[-1]['end'] if segments else 0.0,
                                      max(0.0, audio_seconds - self.conversation_floor), draft=True))
        self.last_snapshot = snapshot
        self.last_audio_seconds = audio_seconds
        translation_revision = normalize_translation_revision(snapshot.get('translation_revision'))
        if segments == self.segments and translation_revision == self.last_translation_revision:
            return None
        self.last_translation_revision = translation_revision
        text = ' '.join(row['text'] for row in segments)
        if text != self.text:
            # A full snapshot can withdraw a hypothesis before any replacement
            # arrives. Keep one bounded tail as a separately labelled RAM-only
            # hint. Authoritative rows and their translations still retract.
            self.withdrawn = None
            prefix = text + ' ' if text else ''
            if not short_preview and not draft and self.segments and self.text.startswith(prefix):
                last = self.segments[-1]
                if len(last['text']) <= 2048:
                    self.withdrawn = {'text': last['text'], 'end': last['end']}
        self.segments = segments
        self.text = text
        self.revision += 1
        return {'type': 'local_transcript_snapshot', 'preview_id': self.id,
                'revision': self.revision, 'segments': segments,
                **({'withdrawn': self.withdrawn} if self.withdrawn else {}),
                **({'translation_revision': translation_revision} if translation_revision is not None else {})}


class LocalLivePreview:
    # Transport limits, not ASR quality/latency acceptance criteria. If a local
    # socket stalls for a whole trial recording, stop preview and preserve WAV.
    MAX_PENDING_BYTES = 60 * 32000
    MAX_SNAPSHOT_BYTES = 16 * 1024 * 1024
    FINISH_TIMEOUT = 60.0
    STATUS_TIMEOUT = 1.0

    TRANSLATION_STATUSES = frozenset({'ready', 'unconfigured', 'failed'})

    def __init__(self, url, send_segments, *, unavailable_reason='disabled', translation_language=None,
                 translation_other_language=None, translation_revision=None, voice_uid=None, outbox_preview_only=False):
        self.url = url
        self.outbox_preview_only = outbox_preview_only
        self.send_segments = send_segments
        self.queue = asyncio.Queue()
        self.translation_language, self.translation_other_language = normalize_translation_languages(
            translation_language, translation_other_language)
        self.translation_revision = normalize_translation_revision(translation_revision)
        self.control_ready = False
        self.pending_bytes = 0
        self.audio_bytes = 0
        self.segment = PreviewSegment()
        self.snapshot_lock = asyncio.Lock()
        self.voice_snapshot_task = None
        self.voice_dirty = False
        if voice_uid and url:
            self.segment.voice = LiveVoiceIdentity(voice_uid, self._voice_changed)
        self.accepting = True
        self.deliver = True
        self.failed = False
        self.disabled = False
        self.updates = 0
        self.eof_ack = False
        self.diarization_capability = None
        self.unavailable_reason = unavailable_reason
        self.failure_status_task = None
        self.task = create_named_task(self._run(), name='local-preview-session')

    @property
    def diarization_status(self):
        """Current session evidence; ordinary ASR placeholders never count."""
        state, labeled = 'unknown', 0
        if self.disabled or self.diarization_capability is False:
            state = 'disabled'
        elif self.failed:
            state = 'failed'
        elif self.diarization_capability is True:
            if not self.segment.diarization:
                state = 'degraded'
            else:
                labeled = sum(not row['is_draft'] and row['speaker'] is not None for row in self.segment.segments)
                state = 'labeled' if labeled else 'pending'
        return {'state': state, 'labeled_segments': labeled}

    @classmethod
    def from_environment(cls, send_segments, *, translation_language=None, translation_other_language=None,
                         translation_revision=None, voice_uid=None, outbox_preview_only=False):
        try:
            return cls(preview_url(), send_segments, translation_language=translation_language,
                       translation_other_language=translation_other_language, translation_revision=translation_revision,
                       voice_uid=voice_uid, outbox_preview_only=outbox_preview_only)
        except ValueError:
            # A preview configuration error must never disable WAV capture.
            return cls(None, send_segments, unavailable_reason='invalid_configuration')

    def set_translation(self, language, other_language=None, revision=None) -> None:
        """Relay-side live translation target; an invalid or empty code turns it off."""
        language, other_language = normalize_translation_languages(language, other_language)
        revision = normalize_translation_revision(revision)
        if (language, other_language, revision) == (self.translation_language, self.translation_other_language,
                                                   self.translation_revision):
            return
        self.translation_language = language
        self.translation_other_language = other_language
        self.translation_revision = revision
        if self.control_ready and self.accepting:
            self.queue.put_nowait(self._translation_frame())

    def _translation_frame(self) -> str:
        return json.dumps({'type': 'translation', 'language': self.translation_language or '',
                           **({'other_language': self.translation_other_language}
                              if self.translation_other_language else {}),
                           **({'revision': self.translation_revision}
                              if self.translation_revision is not None else {})})

    async def _send_status(self, status, reason=None, *, provider='local_live_preview', extra=None):
        if not self.deliver:
            return
        payload = {'type': 'service_status', 'status': status, 'provider': provider, **(extra or {})}
        if status == 'stt_failed':
            payload.update(outcome='unavailable', reason=reason, retryable=False)
        try:
            await asyncio.wait_for(self.send_segments(payload), self.STATUS_TIMEOUT)
        except Exception:
            # Status delivery cannot interrupt audio or expose adapter errors.
            pass

    def _fail(self, reason, *, status_reason='unavailable'):
        if not self.failed:
            self.failed = True
            record_fallback(component='stt_selection', from_mode='local_live_preview',
                            to_mode='offline_capture', reason=reason, outcome='degraded')
            self.failure_status_task = create_named_task(
                self._send_status('stt_failed', status_reason), name='local-preview-status')

    def feed(self, pcm: bytes) -> None:
        if not self.accepting or self.task.done():
            return
        if self.pending_bytes + len(pcm) > self.MAX_PENDING_BYTES:
            self._fail('capacity_full', status_reason='buffer_full')
            self.accepting = False
            self.task.cancel()
            return
        self.audio_bytes += len(pcm)
        self.pending_bytes += len(pcm)
        self.queue.put_nowait(pcm)
        if self.segment.voice is not None and not self.segment.awaiting_speech:
            self.segment.voice.feed(pcm, self.audio_bytes)

    async def _send(self, socket):
        while True:
            pcm = await self.queue.get()
            if pcm is None:
                await socket.send(b'')  # WLK's explicit end-of-input contract.
                return
            if isinstance(pcm, str):
                await socket.send(pcm)  # Relay control frame; never counted as audio.
                continue
            self.pending_bytes -= len(pcm)
            await socket.send(pcm)

    async def _receive(self, socket):
        async for raw in socket:
            message = json.loads(raw)
            if message.get('type') == 'ready_to_stop':
                self.eof_ack = True
                return
            if message.get('type') == 'error' or message.get('status') == 'error':
                raise RuntimeError('local_preview_error')
            if message.get('type') == 'translation_status':
                # Forward only fixed contract values; the relay never sends content here.
                if message.get('status') in self.TRANSLATION_STATUSES:
                    revision = normalize_translation_revision(message.get('revision'))
                    await self._send_status(message['status'], provider='local_live_translation',
                                            extra={'revision': revision} if revision is not None else None)
                continue
            if message.get('type') == 'live_tuning_status':
                status = message.get('status')
                revision, speakers = message.get('revision'), message.get('max_speakers')
                if status == 'unsupported':
                    await self._send_status(status, provider='local_live_tuning')
                elif (status in {'applied', 'failed'} and type(revision) is int and revision >= 0
                      and type(speakers) is int and 1 <= speakers <= 4):
                    await self._send_status(status, provider='local_live_tuning',
                                            extra={'revision': revision, 'max_speakers': speakers})
                continue
            status = (message.get('status') if message.get('type') == 'diarization_status'
                      else message.get('diarization_status'))
            if status in {'degraded', 'ready'}:
                enabled = self.segment.configured_diarization and status == 'ready'
                if enabled != self.segment.diarization:
                    self.segment.diarization = enabled
                    record_fallback(component='stt_selection',
                                    from_mode='local_live_preview' if enabled else 'local_live_diarization',
                                    to_mode='local_live_diarization' if enabled else 'local_live_preview',
                                    reason='local_heal' if enabled else 'other',
                                    outcome='recovered' if enabled else 'degraded')
                if message.get('type') == 'diarization_status':
                    # Immediately clear previous inferred labels, even before
                    # the ASR produces another update. Audio/text keep flowing.
                    message = self.segment.last_snapshot or {}
            segments = self.segment.update(message, self.audio_bytes / 32000)
            if segments is not None:
                await self._publish_snapshot(segments)
        if not self.eof_ack:
            raise RuntimeError('local_preview_closed_without_eof')

    async def _publish_snapshot(self, snapshot):
        async with self.snapshot_lock:
            if not self.deliver or snapshot['revision'] != self.segment.revision:
                return
            try:
                await self.send_segments(snapshot)
                self.updates += 1
                if self.updates == 1:
                    logger.warning('Local preview: first_segment_sent')
            except Exception:
                # Phone Stop closes /v4/listen. Still consume /asr to EOF.
                self.deliver = False

    def _voice_changed(self):
        # Serialize with provider revisions. Reading the latest snapshot inside
        # the task also coalesces profile invalidations during a slow phone send.
        if not self.deliver or self.segment.last_snapshot is None or self.segment.awaiting_speech:
            return
        self.voice_dirty = True
        if self.voice_snapshot_task is None or self.voice_snapshot_task.done():
            self.voice_snapshot_task = create_named_task(self._publish_voice_changes(), name='local-live-voice-labels')

    async def _publish_voice_changes(self):
        while self.voice_dirty and self.deliver:
            self.voice_dirty = False
            if self.segment.last_snapshot is None or self.segment.awaiting_speech:
                return
            snapshot = self.segment.update(self.segment.last_snapshot, self.segment.last_audio_seconds)
            if snapshot is not None:
                await self._publish_snapshot(snapshot)

    async def _run(self):
        sender = None
        try:
            if not self.url:
                if self.unavailable_reason == 'disabled':
                    self.disabled = True
                else:
                    self._fail('config_incomplete', status_reason=self.unavailable_reason)
                return
            async with websockets.connect(self.url, open_timeout=3, close_timeout=2,
                                          max_size=self.MAX_SNAPSHOT_BYTES) as socket:
                # The loopback relay may first negotiate TLS and the selected
                # remote WLK handshake; only that relay can contact the provider.
                relay = os.getenv('OMI_LOCAL_LIVE_PROVIDER_RELAY') == '1'
                handshake_timeout = 12 if relay else 3
                config = json.loads(await asyncio.wait_for(socket.recv(), handshake_timeout))
                if isinstance(config, dict) and config.get('type') == 'error' and config.get('error') == 'live session busy':
                    self._fail('capacity_full', status_reason='session_limit')
                    return
                if config.get('type') != 'config' or config.get('useAudioWorklet') is not True:
                    raise RuntimeError('local_preview_pcm_contract')
                if config.get('enabled') is False:
                    self.disabled = True
                    return
                self.diarization_capability = config.get('diarization') if type(config.get('diarization')) is bool else None
                self.segment.configure(config)
                if self.segment.voice is not None:
                    self.segment.voice.start()
                if self.failed:
                    return
                if relay:
                    # Only the loopback relay understands control frames; a direct
                    # WLK socket must keep receiving nothing but PCM16 and EOF.
                    self.control_ready = True
                    if self.translation_language:
                        await socket.send(self._translation_frame())
                await self._send_status('ready', extra={'supports_finish': True} if self.outbox_preview_only else None)
                sender = create_named_task(self._send(socket), name='local-preview-send')
                receiver = create_named_task(self._receive(socket), name='local-preview-receive')
                try:
                    done, _ = await asyncio.wait([sender, receiver], return_when=asyncio.FIRST_COMPLETED)
                    for task in done:
                        task.result()
                    if receiver in done and not sender.done():
                        raise RuntimeError('local_preview_early_eof')
                    await receiver
                finally:
                    await drain_tasks([sender, receiver], timeout=2, label='local_preview', cancel=True)
        except asyncio.CancelledError:
            raise
        except ConnectionClosed as error:
            code = error.rcvd.code if error.rcvd is not None else None
            # 1013 also covers a recovering or unavailable native worker.
            # Forward only our fixed contract values, never raw close reasons.
            status_reason = {
                'live_preview_busy': 'busy',
                'final_transcription_busy': 'busy',
                'live_preview_recovering': 'recovering',
                'live_preview_unavailable': 'unavailable',
            }.get(error.rcvd.reason, 'unavailable') if code == 1013 else 'unavailable'
            if code == 4409:
                status_reason = 'session_limit'
            self._fail('capacity_full' if status_reason in {'busy', 'session_limit'} else 'other', status_reason=status_reason)
        except (ValueError, TypeError, RuntimeError):
            self._fail('other', status_reason='protocol_error')
        except Exception:
            self._fail('other')
        finally:
            self.accepting = False
            if self.segment.voice is not None:
                self.segment.voice.close()
            if self.voice_snapshot_task is not None:
                await drain_tasks([self.voice_snapshot_task], timeout=1, label='local_voice_preview', cancel=True)
            self.segment.text = ''
            self.segment.segments = []
            self.segment.last_snapshot = None
            self.segment.withdrawn = None
            while not self.queue.empty():
                self.queue.get_nowait()
            self.pending_bytes = 0

    def _seal_input(self) -> None:
        if self.accepting:
            self.accepting = False
            self.queue.put_nowait(None)

    async def drain_to_client(self) -> None:
        """Only paired outbox previews can end input while keeping the phone receiver open."""
        if not self.outbox_preview_only or not self.accepting:
            return
        self._seal_input()
        await self._wait_for_provider()
        if self.eof_ack and not self.failed and self.deliver:
            await self._send_status('finished')

    def end_input(self) -> None:
        # A disconnect, including legacy WAV capture, has no receiver for the tail.
        self.deliver = False
        if self.segment.voice is not None:
            self.segment.voice.close()
        self._seal_input()

    async def finish(self) -> None:
        self.end_input()
        await self._wait_for_provider()
        logger.warning('Local preview ended updates=%d eof_ack=%s failed=%s',
                       self.updates, self.eof_ack, self.failed)

    async def _wait_for_provider(self) -> None:
        try:
            await asyncio.wait_for(asyncio.shield(self.task), self.FINISH_TIMEOUT)
        except asyncio.TimeoutError:
            self._fail('timeout')
            await drain_tasks([self.task], timeout=2, label='local_preview', cancel=True)
        except asyncio.CancelledError:
            await drain_tasks([self.task], timeout=2, label='local_preview', cancel=True)
            if asyncio.current_task().cancelling():
                raise
        finally:
            if self.failure_status_task is not None:
                await drain_tasks([self.failure_status_task], timeout=self.STATUS_TIMEOUT + 0.1,
                                  label='local_preview_status', cancel=False)
