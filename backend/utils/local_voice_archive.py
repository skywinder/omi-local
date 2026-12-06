"""Select verified recording audio and publish only locally determined identities."""
import hashlib
import io
import json
import math
import os
import wave
from pathlib import Path

from utils.local_playback import open_playback
from utils.other.local_storage import local_storage_root_from_env


class VoiceArchiveError(ValueError):
    def __init__(self, status, code):
        self.status = status
        super().__init__(code)


def _label_source(segment):
    return segment.get('speaker_label_source') or ('manual' if segment.get('is_user') or segment.get('person_id') else None)


def transcript_revision(row):
    source = (row.get('external_data') or {}).get('local_transcript') or {}
    digest = hashlib.sha256(str(source.get('audio_sha256', '')).encode())
    for segment in row.get('transcript_segments') or []:
        fields = [segment.get(k) for k in ('id', 'text', 'start', 'end', 'is_user', 'person_id')]
        fields.append(_label_source(segment))
        digest.update(json.dumps(fields, separators=(',', ':'), allow_nan=False).encode())
    return digest.hexdigest()


def with_voice_revision(row):
    data = row.get('external_data') or {}
    local = data.get('local_transcript')
    if not local or not local.get('audio_sha256') or row.get('is_locked') or not row.get('transcript_segments'):
        return row
    info = {**local, 'voice_revision': transcript_revision(row)}
    if row.get('local_voice_job') in {'pending', 'ready', 'changed', 'unavailable'}:
        info['voice_recognition_status'] = row['local_voice_job']
        if row['local_voice_job'] == 'ready':
            info['voice_matched_segments'] = row.get('local_voice_matches_count', 0)
    segments = [{**s, 'speaker_label_source': source} if (source := _label_source(s)) else s
                for s in row['transcript_segments']]
    return {**{k: v for k, v in row.items() if not k.startswith('local_voice_')},
            'transcript_segments': segments, 'external_data': {**data, 'local_transcript': info}}


def _source(uid, identifier, revision):
    from database import local_recording_chat as archive
    try:
        version, row = archive.recording(uid, identifier)
    except archive.RecordingUnavailable:
        raise VoiceArchiveError(404, 'voice_audio_unavailable') from None
    if not (row.get('external_data') or {}).get('local_transcript'):
        raise VoiceArchiveError(404, 'voice_audio_unavailable')
    if revision is not None and transcript_revision(row) != revision:
        raise VoiceArchiveError(409, 'voice_source_changed')
    return version, row


def _open(uid, identifier, row):
    root = local_storage_root_from_env()
    stream = root and open_playback(uid, identifier, root, Path(os.environ['OMI_HARNESS_STATE_ROOT']), lambda *_: row)
    if stream is None:
        raise VoiceArchiveError(404, 'voice_audio_unavailable')
    return stream


def _rate(wav):
    if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getcomptype()) != (1, 2, 16_000, 'NONE'):
        raise VoiceArchiveError(422, 'voice_sample_unsuitable')
    return wav.getframerate()


def _wav(frames):
    output = io.BytesIO()
    with wave.open(output, 'wb') as target:
        target.setparams((1, 2, 16_000, 0, 'NONE', 'not compressed'))
        target.writeframes(frames)
    return output.getvalue()


def selected_clip(wav, segments, identifiers):
    rate = _rate(wav)
    wanted = set(identifiers)
    selected = [s for s in segments if s.get('id') in wanted]
    if len(selected) != len(identifiers) or len(wanted) != len(identifiers):
        raise VoiceArchiveError(409, 'voice_source_changed')
    intervals = []
    for s in selected:
        start, end = s.get('start'), s.get('end')
        if (not all(type(t) in (int, float) and math.isfinite(t) for t in (start, end))
                or not 0 <= start < end or end > wav.getnframes() / rate + .1):
            raise VoiceArchiveError(422, 'voice_sample_unsuitable')
        left, right = round(start * rate), min(wav.getnframes(), round(end * rate))
        if intervals and left < intervals[-1][1]:
            raise VoiceArchiveError(422, 'voice_sample_unsuitable')
        intervals.append((left, right))
    duration = sum(right - left for left, right in intervals)
    if not 5 * rate <= duration <= 60 * rate:
        raise VoiceArchiveError(422, 'voice_sample_unsuitable')
    pcm = bytearray()
    for left, right in intervals:
        wav.setpos(left)
        pcm.extend(wav.readframes(right - left))
    if len(pcm) != duration * 2:
        raise VoiceArchiveError(404, 'voice_audio_unavailable')
    return _wav(pcm)


def enroll(uid, target, identifier, identifiers, revision):
    from database import local_voice_profiles as profiles
    from utils.local_voice_engine import enroll_clip
    version, row = _source(uid, identifier, revision)
    token = profiles.generation(uid)
    if target != 'self' and not profiles.person_exists(uid, target):
        raise VoiceArchiveError(404, 'voice_person_unavailable')
    with _open(uid, identifier, row) as stream, wave.open(stream) as wav:
        clip = selected_clip(wav, row['transcript_segments'], identifiers)
    space, vector, clean_seconds = enroll_clip(clip)
    if not math.isfinite(clean_seconds) or clean_seconds < 5:
        raise VoiceArchiveError(422, 'voice_sample_unsuitable')
    key = hashlib.sha256(clip).hexdigest()
    return profiles.change(uid, target, token=token, sample=(key, space, vector, identifiers),
                           conversation_id=identifier, version=version)


def recognize_wav(wav, segments, profiles, stopped):
    from utils.local_voice_engine import analyze_clip, match_turns, target_for_interval, VoiceSampleError
    rate = _rate(wav)
    spaces = {p['space'] for p in profiles.values()}
    targets = {target: target for target in profiles}
    # Limit each inference independently of recording length. Context on both
    # sides resolves voices near seams. Only the disjoint center contributes.
    attributed = []
    total = wav.getnframes()
    for left in range(0, total, 30 * rate):
        if stopped():
            raise InterruptedError()
        end = min(total, left + 30 * rate)
        first, last = max(0, left - 3 * rate), min(total, end + 3 * rate)
        wav.setpos(first)
        frames = wav.readframes(last - first)
        if len(frames) != (last - first) * 2:
            raise VoiceArchiveError(404, 'voice_audio_unavailable')
        try:
            space, turns = analyze_clip(_wav(frames), spaces=spaces)
        except VoiceSampleError:
            continue
        matches = match_turns(space, turns, profiles)
        for turn in turns:
            start = max(left / rate, first / rate + turn['start'])
            stop = min(end / rate, first / rate + turn['end'])
            if stop > start:
                attributed.append({'start': start, 'end': stop, 'speaker': matches.get(turn['speaker'], '')})
    attributed.sort(key=lambda t: t['start'])
    assignments = {}
    first = 0
    for segment in segments:
        start, end = segment['start'], segment['end']
        while first < len(attributed) and attributed[first]['end'] <= start:
            first += 1
        last = first
        while last < len(attributed) and attributed[last]['start'] < end:
            last += 1
        person = target_for_interval(start, end, attributed[first:last], targets)
        if person:
            assignments[segment['id']] = person
    return assignments


def recognize(uid, identifier, revision, *, expected_token=None, stopped=lambda: False):
    from database import conversations, local_voice_profiles as catalog
    token, profiles = catalog.snapshot(uid)
    if expected_token is not None and expected_token != token:
        raise catalog.VoiceConflict('voice_profiles_changed')
    if not profiles:
        raise VoiceArchiveError(409, 'voice_profiles_empty')
    version, row = _source(uid, identifier, revision)
    with _open(uid, identifier, row) as stream, wave.open(stream) as wav:
        assignments = recognize_wav(wav, row['transcript_segments'], profiles, stopped)
    return conversations.publish_local_voice_matches(uid, identifier, version, token, assignments, stopped)


def request_recognition(uid, identifier, revision):
    from database import local_voice_profiles as catalog
    token = catalog.active_generation(uid)
    if not token:
        raise VoiceArchiveError(409, 'voice_profiles_empty')
    for attempt in range(2):
        version, row = _source(uid, identifier, None)
        try:
            return catalog.queue_recognition(uid, identifier, version, revision, transcript_revision(row), token)
        except catalog.VoiceConflict as error:
            # Another client can enqueue or publish between reading the transcript and the transaction.
            if attempt or str(error) != 'voice_source_changed':
                raise
