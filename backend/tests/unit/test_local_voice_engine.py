import math

import pytest

from utils import local_voice_engine as voice


def turn(start, end, speaker, vector):
    return dict(start=start, end=end, speaker=speaker, embedding=vector)


def profiles(**voices):
    return {name: dict(space='model', vectors=[vector]) for name, vector in voices.items()}


def test_independent_voices_and_ambiguous_owner():
    turns = [turn(0, 5, 'A', [1, 0]), turn(5, 12, 'B', [0, 1])]
    assert voice.match_turns('model', turns, profiles(self=[1, 0], friend=[0, 1])) == {'A': 'self', 'B': 'friend'}
    assert voice.match_turns('model', turns, profiles(self=[1, 0])) == {'A': 'self'}
    assert voice.match_turns('new-model', turns, profiles(self=[1, 0])) == {}
    turns[1]['embedding'] = [0.99, 0.01]
    assert voice.match_turns('model', turns, profiles(self=[1, 0])) == {}
    assert not voice.match_turns('model', turns[:1], profiles(self=[1, 0], friend=[1, 0.1]))


def test_reject_mixed_and_insufficient_speech_without_guessing(monkeypatch):
    short = turn(0, 3, 'A', [1, 0])
    # A duplicate timestamp is not additional evidence.
    assert voice.match_turns('model', [short, short], profiles(self=[1, 0])) == {}
    overlap = [turn(0, 7, 'A', [1, 0]), turn(4, 14, 'B', [0, 1])]
    monkeypatch.setattr(voice, 'analyze_clip', lambda _: ('model', overlap))
    with pytest.raises(voice.VoiceSampleError):
        voice.enroll_clip(b'test')
    assert voice.match_turns('model', overlap, profiles(self=[1, 0])) == {}
    assert voice.target_for_interval(3, 6, overlap, {'A': 'self'}) is None
    assert voice.target_for_interval(0, 3, overlap, {'A': 'self'}) == 'self'
    assert voice.target_for_interval(12, 22, overlap, {'B': 'self'}) is None
    assert not voice.match_turns('model', overlap[:1], profiles(self=[math.nan, 0]))


def test_enroll_normalizes_multiple_clean_turns(monkeypatch):
    sample = [turn(0, 3, 'A', [1, 0]), turn(3.5, 6.5, 'A', [1, 0.1])]
    monkeypatch.setattr(voice, 'analyze_clip', lambda _: ('model', sample))
    space, vector, seconds = voice.enroll_clip(b'test')
    assert space == 'model' and seconds == 6 and math.hypot(*vector) == pytest.approx(1)
