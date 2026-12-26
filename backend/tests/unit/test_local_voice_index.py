from types import SimpleNamespace

import pytest

from utils import local_voice_index as index
from utils.local_voice_engine import VoiceEngineError


class Query:
    def __init__(self, doc):
        self.doc = doc
    def order_by(self, field):
        assert field == '__name__'
        return self
    def start_after(self, value):
        self.after = value
        return self
    def document(self, name):
        return name
    def limit(self, count):
        return self
    def stream(self, timeout):
        return [self.doc] if self.doc else []


def test_index_uses_cursor_and_retries_service_without_advancing(monkeypatch):
    job = {'status': 'running', 'generation': 'g', 'cursor': 'previous', 'attempts': 0}
    record = SimpleNamespace(id='next', to_dict=lambda: {'status': 'completed',
        'external_data': {'local_transcript': {'audio_sha256': 'digest'}}})
    query = Query(record)
    ref = SimpleNamespace(get=lambda **kwargs: SimpleNamespace(to_dict=lambda: job))
    class DB:
        def collection(self, name):
            return self
        def document(self, name):
            return name if name == 'previous' else self
        def order_by(self, field):
            return query.order_by(field)
    monkeypatch.setattr(index, '_index', lambda _: ref)
    monkeypatch.setattr(index, 'db', DB())
    monkeypatch.setattr(index.local_voice_profiles, 'generation', lambda _: 'g')
    actions = []
    monkeypatch.setattr(index, 'run_transactional', lambda db, func, *args: actions.append(args[-1]))
    monkeypatch.setattr(index, 'recognize', lambda *args, **kwargs: (_ for _ in ()).throw(VoiceEngineError()))
    assert index.run_one('owner', lambda: False) is False
    assert actions == ['retry']
    assert query.after == {'__name__': 'previous'}
    monkeypatch.setattr(index, 'recognize', lambda *args, **kwargs: 1)
    assert index.run_one('owner', lambda: False)
    assert actions[-1] == ('next', 'completed')


def test_index_skips_prior_result_and_unavailable_audio(monkeypatch):
    current = {'status': 'running', 'generation': 'g', 'cursor': '', 'attempts': 0}
    record = SimpleNamespace(id='a', to_dict=lambda: {'status': 'completed',
        'external_data': {'local_transcript': {'audio_sha256': 'digest'}},
        'local_voice_job': 'ready', 'local_voice_generation': 'g'})
    query = Query(record)
    ref = SimpleNamespace(get=lambda **kwargs: SimpleNamespace(to_dict=lambda: current))
    class DB:
        def collection(self, name): return self
        def document(self, name): return self
        def order_by(self, field): return query
    monkeypatch.setattr(index, '_index', lambda _: ref)
    monkeypatch.setattr(index, 'db', DB())
    monkeypatch.setattr(index.local_voice_profiles, 'generation', lambda _: 'g')
    monkeypatch.setattr(index, 'recognize', lambda *args, **kwargs: pytest.fail('already processed'))
    actions = []
    monkeypatch.setattr(index, 'run_transactional', lambda db, func, *args: actions.append(args[-1]))
    assert index.run_one('owner', lambda: False)
    assert actions == [('a', 'skipped')]
