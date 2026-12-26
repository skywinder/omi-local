"""Paired speaker verification. Only the harness may resolve a provider destination."""
from __future__ import annotations

from collections import defaultdict
import hmac
import json
import math
import re

import httpx
from fastapi import HTTPException

from routers.local_processing import library_origin
from utils.local_transport_auth import load_pairing

# Conservative starting operating point from Omi's final-pass speaker policy.
MIN_SPEECH = 5.0
MIN_SIMILARITY = 0.50
MATCH_MARGIN = 0.10
MAX_CLIPS = 3


class VoiceEngineError(ValueError):
    """No usable result from the selected server."""


class VoiceSampleError(VoiceEngineError):
    """Ask for a longer, clean sample of one voice."""


def analyze_clip(wav_bytes, *, spaces=None):
    """Bounded mono 16 kHz PCM WAV. Restrict automatic jobs to enrolled destinations."""
    if not 44 < len(wav_bytes) <= 60 * 32000 + 4096:
        raise VoiceSampleError('Select up to one minute of speech.')
    try:
        origin = library_origin()
        digest = bytes.fromhex(load_pairing()['key_sha256'])
        headers = {'Content-Type': 'audio/wav', 'X-Omiloc-Request': 'voice-inference',
                   'X-Omiloc-Voice-Key': hmac.digest(digest, b'omi-local/voice-inference/v1', 'sha256').hex()}
        if spaces is not None:
            routes = {s.split('.', 1)[0] for s in spaces if re.fullmatch(r'[a-f0-9]{64}\.[a-f0-9]{64}', s)}
            if not routes:
                raise VoiceEngineError('Voice profiles are unavailable.')
            headers['X-Omiloc-Voice-Routes'] = ','.join(sorted(routes))
        with httpx.Client(trust_env=False, follow_redirects=False, timeout=45) as client:
            with client.stream('POST', origin + '/internal/voice-inference', headers=headers, content=wav_bytes) as reply:
                if reply.status_code == 422:
                    raise VoiceSampleError('Select a clean speech sample.')
                if reply.status_code != 200:
                    raise VoiceEngineError('Voice service unavailable. Check the selected diarization provider.')
                data = bytearray()
                for chunk in reply.iter_bytes(65536):
                    if len(data) + len(chunk) > 4 * 1024 * 1024:
                        raise VoiceEngineError('Invalid voice analysis.')
                    data.extend(chunk)
        report = json.loads(data)
        if not isinstance(report['turns'], list) or not re.fullmatch(r'[a-f0-9]{64}\.[a-f0-9]{64}', report['space']):
            raise VoiceEngineError('Invalid voice analysis.')
        if spaces is not None and report['space'] not in spaces:
            raise VoiceEngineError('The voice model changed. Enroll a new sample.')
        return report['space'], report['turns']
    except VoiceEngineError:
        raise
    except (OSError, ValueError, TypeError, KeyError, httpx.HTTPError, HTTPException):
        raise VoiceEngineError('Voice service unavailable. Check the selected diarization provider.') from None


def _unit(vector):
    if not vector or not all(type(x) in (int, float) and math.isfinite(x) for x in vector):
        return None
    norm = math.hypot(*vector)
    return [x / norm for x in vector] if norm else None


def _centroid(vectors):
    if not vectors or any(v is None or len(v) != len(vectors[0]) for v in vectors):
        return None
    return _unit([sum(coords) for coords in zip(*vectors)])


def _cosine(left, right):
    if left is None or right is None or len(left) != len(right):
        return -1.0
    return sum(x*y for x, y in zip(left, right))


def _intersects(a, b):
    return a['start'] < b['end'] and b['start'] < a['end']


def _evidence(turns):
    groups = defaultdict(list)
    for turn in turns:
        if (turn['end'] - turn['start'] >= 0.5
                and not any(other['speaker'] != turn['speaker'] and _intersects(turn, other) for other in turns)):
            groups[turn['speaker']].append(turn)
    evidence = {}
    for speaker, clean in groups.items():
        # Some providers can repeat overlapping turns. One interval counts once.
        selected = []
        for turn in sorted(clean, key=lambda t: t['start'] - t['end']):
            if not any(_intersects(turn, previous) for previous in selected):
                selected.append(turn)
            if len(selected) == MAX_CLIPS:
                break
        vectors = [_unit(t['embedding']) for t in selected]
        centroid = _centroid(vectors)
        if centroid:
            evidence[speaker] = (centroid, sum(t['end'] - t['start'] for t in selected))
    return evidence


def enroll_clip(wav_bytes):
    space, turns = analyze_clip(wav_bytes)
    if len({t['speaker'] for t in turns}) != 1:
        raise VoiceSampleError('Select clean intervals containing only the same speaker.')
    evidence = _evidence(turns)
    if not evidence:
        raise VoiceSampleError('Select a longer interval of clear speech.')
    vector, seconds = next(iter(evidence.values()))
    if seconds < 1:
        raise VoiceSampleError('Select a longer interval of clear speech.')
    return space, vector, seconds


def match_turns(space, turns, profiles):
    """A clear winner across profiles and across competing voices is required."""
    candidates = {key: _centroid([_unit(v) for v in profile['vectors']])
                  for key, profile in profiles.items() if profile['space'] == space}
    evidence = _evidence(turns)
    scores = {speaker: {key: _cosine(vector, ref) for key, ref in candidates.items()}
              for speaker, (vector, _) in evidence.items()}
    matches = {}
    for speaker, choices in scores.items():
        if not choices or evidence[speaker][1] < MIN_SPEECH:
            continue
        ranked = sorted(choices, key=choices.get, reverse=True)
        target = ranked[0]
        score = choices[target]
        if score <= MIN_SIMILARITY or (len(ranked) > 1 and score - choices[ranked[1]] < MATCH_MARGIN):
            continue
        if any(other != speaker and score - values[target] < MATCH_MARGIN for other, values in scores.items()):
            continue
        matches[speaker] = target
    return matches


def target_for_interval(start, end, turns, matches):
    """Project only well-covered, single-voice intervals onto the transcript."""
    if end <= start:
        return None
    spans = sorted((max(start, t['start']), min(end, t['end']), t['speaker']) for t in turns
                   if t['start'] < end and start < t['end'])
    if not spans or len({speaker for _, _, speaker in spans}) != 1:
        return None
    covered, previous_end = 0.0, start
    for left, right, _ in spans:
        covered += max(0, right - max(left, previous_end))
        previous_end = max(previous_end, right)
    return matches.get(spans[0][2]) if covered >= 0.65 * (end - start) else None
