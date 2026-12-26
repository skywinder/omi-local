"""Run bounded voice samples through the paired server's selected diarizer."""
import hashlib
import hmac
import io
import json
import math
import re
import threading
import wave

from . import local_provider_http as transport
from .local_providers import SettingsError

MAX_AUDIO_BYTES = 60 * 32000 + 4096
MAX_RESPONSE_BYTES = 4 * 1024 * 1024
_capacity = threading.BoundedSemaphore(2)


def bridge_authorized(cfg, supplied):
    try:
        pairing = json.loads((cfg.layout.state_root / 'pairing.json').read_text())
        key = bytes.fromhex(pairing['key_sha256'])
        expected = hmac.digest(key, b'omi-local/voice-inference/v1', 'sha256').hex()
        return len(key) == 32 and isinstance(supplied, str) and supplied.isascii() and hmac.compare_digest(expected, supplied)
    except (KeyError, TypeError, OSError, ValueError):
        return False


def infer(registry, wav, permitted_routes):
    """Only the harness resolves provider credentials and transmits audio."""
    try:
        with wave.open(io.BytesIO(wav)) as audio:
            duration = audio.getnframes() / 16000
            if ((audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) != (1, 2, 16000)
                    or not 0 < duration <= 60 or len(audio.readframes(audio.getnframes())) != audio.getnframes() * 2):
                raise ValueError()
    except (wave.Error, ValueError, EOFError, OSError):
        raise SettingsError('Invalid voice sample.', status=422) from None
    profile = registry.snapshot('diarization')
    if not profile or profile.get('kind') != 'mycelia':
        raise SettingsError('Select a compatible Mycelia diarization provider.', status=503)
    endpoint = transport.validate_url(profile['settings']['base_url'])
    route = hashlib.sha256((profile['id'] + '\n' + endpoint).encode()).hexdigest()
    if permitted_routes is not None and route not in permitted_routes:
        raise SettingsError('Voice profile belongs to a different provider.', status=409)
    if not _capacity.acquire(blocking=False):
        raise SettingsError('Voice recognition is busy.', status=503)
    try:
        with transport.client(key=registry.key(profile), timeout=40) as client:
            data = transport.post_json(client, endpoint + '/diarize', limit=MAX_RESPONSE_BYTES, deadline_seconds=40,
                                       files={'file': ('speech.wav', wav, 'audio/wav')})
        space, segments = data.get('embeddingSpaceId'), data.get('segments')
        if not isinstance(space, str) or not re.fullmatch('[0-9a-f]{64}', space) or not isinstance(segments, list):
            raise ValueError()
        turns = []
        for item in segments:
            start, end, speaker, vector = (item[k] for k in ('start', 'end', 'speaker', 'embedding'))
            if (not all(type(x) in (int, float) and math.isfinite(x) for x in (start, end))
                    or not 0 <= start < end <= duration + 1 or not isinstance(speaker, str) or not 0 < len(speaker) <= 200
                    or not isinstance(vector, list) or len(vector) != 256
                    or not all(type(x) in (int, float) and math.isfinite(x) and abs(x) <= 1.001 for x in vector)
                    or not 0.98 < sum(x*x for x in vector) < 1.02):
                raise ValueError()
            if start < duration:
                turns.append({'start': start, 'end': min(duration, end), 'speaker': speaker, 'embedding': vector})
        return {'space': route + '.' + space, 'turns': turns}
    except (ValueError, TypeError, KeyError, AttributeError, OSError):
        raise SettingsError('Voice provider unavailable or incompatible.', status=503) from None
    finally:
        _capacity.release()
