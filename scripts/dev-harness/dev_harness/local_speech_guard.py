"""Check paired ASR output against the original 16 kHz PCM sample clock."""

import hashlib
import logging
import math
import os
import re
import tempfile
import wave
from pathlib import Path

from .local_capture_wav import RATE, read_wave, write_slice

FRAME = 512
PADDING = RATE // 5
MIN_TRIMMABLE_TAIL = RATE // 2
DRAFT_LOOKBACK = 5 * RATE  # Covers delayed cumulative drafts from local Parakeet.
POLICY_VERSION = '1'
OFF = 'off'
SHADOW = f'shadow-v{POLICY_VERSION}'
ENFORCE = f'enforce-v{POLICY_VERSION}'
UNKNOWN, QUIET, SPEECH = range(3)
logger = logging.getLogger(__name__)


def configured_mode(stage):
    return {'off': OFF, 'shadow': SHADOW, 'enforce': ENFORCE}.get(
        os.getenv(f'OMI_LOCAL_{stage.upper()}_SPEECH_GUARD', 'off'), OFF)


class SpeechEvidence:
    """Keep one classification byte per 32 ms and at most one partial PCM frame."""

    def __init__(self, stage):
        self.stage = stage
        self.frames = bytearray()
        self.tail = b''
        self.samples = 0
        self.analyze_frame = None
        self.available = True

    def _initialize(self):
        import numpy as np
        from utils.stt import silero

        state, context = silero.make_fresh_state()

        def classify(pcm):
            nonlocal state, context
            samples = np.frombuffer(pcm, dtype='<i2').astype(np.float32) / 32768.0
            probability, state, context = silero.run_vad_window(samples, state, context)
            if probability >= 0.50:
                return SPEECH
            if 0 <= probability < 0.35:
                return QUIET
            return UNKNOWN

        self.analyze_frame = classify

    def feed(self, pcm, *, final=False):
        if not self.available:
            return
        data = self.tail + pcm
        self.samples += len(pcm) // 2
        try:
            if self.analyze_frame is None:
                self._initialize()
            frame_bytes = FRAME * 2
            complete = len(data) // frame_bytes * frame_bytes
            self.frames.extend(self.analyze_frame(data[i:i + frame_bytes])
                               for i in range(0, complete, frame_bytes))
            self.tail = data[complete:]
            if final and self.tail:
                self.frames.append(self.analyze_frame(self.tail.ljust(frame_bytes, b'\0')))
                self.tail = b''
        except Exception:
            # An unavailable detector is unknown evidence, even after some frames succeeded.
            from utils.observability.fallback import record_fallback

            self.available = False
            self.frames.clear()
            self.tail = b''
            record_fallback(component='vad', from_mode=f'local_{self.stage}_speech_guard',
                            to_mode='provider_transcript', reason='capability_mismatch', outcome='degraded')

    @property
    def observed_samples(self):
        return min(self.samples, len(self.frames) * FRAME)

    def quiet(self, start, end, *, padding=0):
        observed = self.observed_samples
        if not self.available or not 0 <= start < end <= observed:
            return False
        first = max(0, start - padding) // FRAME
        stop = (min(observed, end + padding) + FRAME - 1) // FRAME
        return self.frames.count(QUIET, first, stop) == stop - first

    def quiet_interval(self, start, end):
        if type(start) not in (int, float) or type(end) not in (int, float):
            return False
        if not (math.isfinite(start) and math.isfinite(end) and 0 <= start < end <= self.samples / RATE):
            return False
        return self.quiet(math.floor(start * RATE), math.ceil(end * RATE), padding=PADDING)


def inspect_wav(audio, expected_sha256):
    """Build evidence from the same verified WAV bytes the adapter will receive."""
    evidence = SpeechEvidence('archive')
    with audio.open('rb') as source:
        stat = os.fstat(source.fileno())
        if hashlib.file_digest(source, 'sha256').hexdigest() != expected_sha256:
            raise ValueError('WAV changed before speech analysis')
        with read_wave(source) as wav:
            while pcm := wav.readframes(4 * RATE):
                evidence.feed(pcm)
                if not evidence.available:
                    break
            if evidence.available and evidence.samples != wav.getnframes():
                raise ValueError('Incomplete WAV during speech analysis')
            evidence.feed(b'', final=True)
        if os.fstat(source.fileno()).st_ctime_ns != stat.st_ctime_ns:
            raise ValueError('WAV changed during speech analysis')
    return evidence


def _letters(text):
    return re.sub(r'[^\w]', '', text.casefold())


def filter_transcript(result, evidence):
    """Suppress only fully observed quiet intervals. Keep unaligned words in mixed segments."""
    kept = []
    dropped_segments = dropped_words = 0
    for segment in result['segments']:
        words = segment.get('words', [])
        if evidence.quiet_interval(segment['start'], segment['end']) and not any(
                type(word.get('start')) in (int, float) and type(word.get('end')) in (int, float)
                and (word['start'] < segment['start'] or word['end'] > segment['end'])
                and not evidence.quiet_interval(word['start'], word['end']) for word in words):
            dropped_segments += 1
            continue
        retained = [word for word in words if not evidence.quiet_interval(word.get('start'), word.get('end'))]
        if (0 < len(retained) < len(words)
                and _letters(segment['text']) == _letters(''.join(word['word'] for word in words))):
            text = ' '.join(word['word'].strip() for word in retained).strip()
            if text:
                dropped_words += len(words) - len(retained)
                text = re.sub(r' +([,.!?…:;%)\]»])', r'\1', text)
                segment = {**segment, 'text': text, 'words': retained}
                if all(word.get('start') is not None and word.get('end') is not None for word in retained):
                    start = min(word['start'] for word in retained)
                    end = max(word['end'] for word in retained)
                    if start < end:
                        segment.update(start=start, end=end)
        kept.append(segment)
    if not dropped_segments and not dropped_words:
        return result, 0, 0
    clean = {**result, 'segments': sorted(kept, key=lambda row: row['start'])}
    if 'text' in clean:
        clean['text'] = ' '.join(segment['text'] for segment in clean['segments'])
    if 'word_segments' in clean:
        clean['word_segments'] = [word for segment in clean['segments'] for word in segment.get('words', [])]
    if not kept:
        clean['outcome'] = 'no_speech'
    return clean, dropped_segments, dropped_words


def _write_verified_prefix(audio, expected_sha256, target, stop):
    with audio.open('rb') as source:
        stat = os.fstat(source.fileno())
        if hashlib.file_digest(source, 'sha256').hexdigest() != expected_sha256:
            raise ValueError('WAV changed before speech analysis')
        with read_wave(source) as wav:
            write_slice(wav, target, 0, stop)
        if os.fstat(source.fileno()).st_ctime_ns != stat.st_ctime_ns:
            raise ValueError('WAV changed during speech analysis')
    with target.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def archive_transcript(audio, folder, manifest, mode, infer):
    from .local_pipeline import validate_transcript
    from .local_stt import TranscriptionError

    try:
        evidence = inspect_wav(audio, manifest['audio_sha256'])
    except (OSError, ValueError, EOFError, wave.Error):
        raise TranscriptionError('WAV could not be verified for speech analysis', code='invalid_audio') from None
    if evidence.quiet(0, evidence.samples):
        logger.warning('local_speech_guard stage=archive mode=%s quiet_windows=1', mode)
        if mode == ENFORCE:
            return {'language': '', 'segments': [], 'outcome': 'no_speech'}

    # Keep every non-quiet frame and a release margin. Trimming only the tail
    # keeps recognition timestamps on the original sample clock.
    stop = len(evidence.frames.rstrip(bytes((QUIET,)))) * FRAME + PADDING
    trim = evidence.available and stop > PADDING and evidence.samples - stop >= MIN_TRIMMABLE_TAIL
    if trim:
        logger.warning('local_speech_guard stage=archive mode=%s quiet_tail_samples=%d',
                       mode, evidence.samples - stop)
    if trim and mode == ENFORCE:
        with tempfile.TemporaryDirectory(dir=folder, prefix='.speech-guard-') as temporary:
            piece = Path(temporary) / 'audio.wav'
            try:
                digest = _write_verified_prefix(audio, manifest['audio_sha256'], piece, stop)
            except (OSError, ValueError, EOFError, wave.Error):
                raise TranscriptionError('WAV speech prefix could not be prepared') from None
            info = {**manifest, 'audio_sha256': digest, 'duration_seconds': stop / RATE}
            result = infer(piece, info)
    else:
        info = manifest
        result = infer(audio, info)

    validate_transcript(result, info['duration_seconds'])
    clean, segments, words = filter_transcript(result, evidence)
    if segments or words:
        logger.warning('local_speech_guard stage=archive mode=%s quiet_segments=%d quiet_words=%d',
                       mode, segments, words)
    return clean if mode == ENFORCE else result


def _live_time(value):
    if isinstance(value, str) and len(value) <= 32 and re.fullmatch(r'\d+:\d{2}:\d{2}(?:\.\d+)?', value):
        hours, minutes, seconds = value.split(':')
        if int(minutes) < 60 and float(seconds) < 60:
            return int(hours) * 3600 + int(minutes) * 60 + float(seconds)
    if type(value) in (int, float) and 0 <= value < math.inf:
        return value
    return None


class LiveSpeechGuard:
    """Check full provider snapshots before translation, including the EOF drain."""

    def __init__(self, mode):
        self.mode = mode
        self.evidence = SpeechEvidence('live')
        self.quiet_snapshots = 0
        self.previous = {}

    @staticmethod
    def _draft(line):
        return (line.get('speaker') != -2 and isinstance(line.get('text'), str)
                and (line.get('is_draft') is True or line.get('start') is None or line.get('end') is None))

    @staticmethod
    def _keep_prefix(text, previous):
        if previous and (text == previous or text.startswith(previous + ' ')):
            return previous
        return ''

    def filter(self, snapshot):
        lines = snapshot.get('lines')
        if not isinstance(lines, list) or any(not isinstance(line, dict) for line in lines):
            return snapshot
        confirmed_end = 0
        visible_lines = []
        for line in lines:
            start, end = _live_time(line.get('start')), _live_time(line.get('end'))
            if line.get('speaker') == -2 or not line.get('text'):
                visible_lines.append(line)
            elif start is None or end is None or self._draft(line):
                visible_lines.append(line)
            elif not self.evidence.quiet_interval(start, end):
                visible_lines.append(line)
                if start <= end <= self.evidence.samples / RATE:
                    confirmed_end = max(confirmed_end, math.floor(end * RATE))

        # Admit new untimed text only outside verified silence. Keep a
        # previously admitted prefix of a cumulative draft, including Parakeet.
        observed = self.evidence.observed_samples
        start = max(0, observed - DRAFT_LOOKBACK, confirmed_end - PADDING)
        quiet_draft = (self.evidence.available and self.evidence.samples == 0
                       or self.evidence.quiet(start, observed))
        clean = {**snapshot, 'lines': visible_lines}
        if quiet_draft:
            previous_drafts = [line for line in self.previous.get('lines', []) if self._draft(line)]
            clean['lines'] = [line for line in visible_lines if not self._draft(line)]
            for line, previous in zip((line for line in visible_lines if self._draft(line)), previous_drafts):
                text = self._keep_prefix(line['text'].strip(), previous['text'].strip())
                if text:
                    clean['lines'].append(previous)
            for key in ('buffer_transcription', 'buffer_diarization'):
                if isinstance(clean.get(key), str):
                    previous = self.previous.get(key)
                    clean[key] = self._keep_prefix(clean[key].strip(), previous.strip() if isinstance(previous, str) else '')
        self.previous = clean
        if clean != snapshot:
            self.quiet_snapshots += 1
        return clean if self.mode == ENFORCE else snapshot

    def log(self):
        if self.quiet_snapshots:
            logger.warning('local_speech_guard stage=live mode=%s quiet_snapshots=%d',
                           self.mode, self.quiet_snapshots)
