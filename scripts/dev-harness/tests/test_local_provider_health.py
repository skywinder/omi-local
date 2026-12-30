import json
import os
import stat
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from dev_harness import local_provider_health as health
from dev_harness.local_providers import Registry, SettingsError


@pytest.fixture
def cfg(tmp_path):
    state = tmp_path / 'state'
    state.mkdir()
    (state / 'stt-engine.json').write_text(json.dumps({'engine': 'openai-compatible',
        'provider_url': 'http://127.0.0.1:10301/v1', 'model': 'synthetic', 'language': 'auto', 'diarization_model': 'none'}))
    return SimpleNamespace(repo_root=tmp_path, backend_port=20000,
                           layout=SimpleNamespace(state_root=state, services_dir=tmp_path / 'services'))


def activate(registry, profile, key=None):
    state = registry.read()
    saved = registry.save({'revision': state['revision'], 'profile': profile, **({'api_key': key} if key else {})})
    saved_profile = saved['profiles'][-1]
    registry.activate({'revision': saved['revision'], 'stage': profile['stage'], 'id': saved_profile['id']},
                      prepare=lambda _snapshot, publish: publish())
    return saved_profile


def test_no_registry_reports_only_the_legacy_engine(cfg):
    report = health.collect(cfg, probe=lambda *_a, **_k: pytest.fail('legacy engines are not probed'))
    assert report['version'] == 1 and report['stages'] == {}


def test_report_probes_remote_stages_and_never_leaks_keys(cfg, tmp_path):
    registry = Registry(cfg)
    activate(registry, {'name': 'GPU whisper', 'stage': 'stt', 'kind': 'openai-compatible',
                        'settings': {'provider_url': 'http://100.100.12.34:8001/v1', 'model': 'large-v3-turbo', 'language': 'auto'}},
             key='private-test-key')
    activate(registry, {'name': 'GPU pyannote', 'stage': 'diarization', 'kind': 'mycelia',
                        'settings': {'base_url': 'http://100.100.12.34:8085'}})
    probed = []

    def probe(_cfg, profile, *, key='', models=False):
        probed.append((profile['stage'], key))
        return {'state': 'ready' if profile['stage'] == 'stt' else 'unavailable', 'message': 'private text', 'latency_ms': 7}

    report = health.collect(cfg, probe=probe, now=1_700_000_000)
    assert sorted(probed) == [('diarization', ''), ('stt', 'private-test-key')]
    assert report['stages']['stt'] == {'status': 'ready', 'kind': 'openai-compatible', 'name': 'GPU whisper',
                                      'configuration_revision': registry.snapshot('stt')['configuration_revision'], 'latency_ms': 7}
    assert report['stages']['diarization']['status'] == 'unavailable'
    assert report['stages']['live'] == {'status': 'disabled'} and report['stages']['summary'] == {'status': 'disabled'}
    assert report['checked_at'] == 1_700_000_000
    serialized = json.dumps(report)
    assert 'private' not in serialized and 'message' not in serialized

    health.write(cfg, report)
    path = health.path(cfg)
    assert json.loads(path.read_text()) == report
    assert (os.stat(path).st_mode & 0o777) == 0o600


def test_reachability_alone_is_not_model_readiness(cfg):
    registry = Registry(cfg)
    activate(registry, {'name': 'Pinned', 'stage': 'summary', 'kind': 'openai-compatible',
                        'settings': {'base_url': 'http://127.0.0.1:10001/v1', 'model': 'pinned'}})
    report = health.collect(cfg, probe=lambda *a, **kw: {'state': 'available'})
    assert report['stages']['summary']['status'] == 'available'
    health.write(cfg, report)
    assert health.observed_summary_ready(cfg, registry.snapshot('summary'))
    assert health.observed_summary_model(cfg, registry.snapshot('summary')) is None


def test_local_engines_count_as_ready_without_a_probe(cfg):
    registry = Registry(cfg)
    activate(registry, {'name': 'This Mac', 'stage': 'stt', 'kind': 'whisperkit',
                        'settings': {'model': 'openai_whisper-large-v3-v20240930_626MB', 'language': 'auto'}})
    report = health.collect(cfg, probe=lambda *_a, **_k: pytest.fail('local engines are validated by the worker'))
    assert report['stages']['stt'] == {'status': 'ready', 'kind': 'whisperkit', 'name': 'This Mac',
                                      'configuration_revision': registry.snapshot('stt')['configuration_revision']}


def test_monitor_writes_on_first_tick_then_on_interval(cfg):
    calls = []
    monitor = health.Monitor(cfg, interval=60, collect=lambda _cfg, now: calls.append(now) or {'version': 1, 'checked_at': now, 'stages': {}})
    monitor.tick(now=1000)
    monitor.tick(now=1030)
    monitor.tick(now=1061)
    assert calls == [1000, 1061]
    assert json.loads(health.path(cfg).read_text())['checked_at'] == 1061


def test_delayed_legacy_live_probe_cannot_publish_after_same_name_url_change(cfg, monkeypatch):
    from utils.local_transcription_status import provider_stages

    root = cfg.layout.state_root
    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(root))
    (root / 'live-stt.json').write_text(json.dumps({
        'enabled': True, 'provider': 'external', 'url': 'wss://before.example/asr/omi',
    }))
    registry = Registry(cfg)
    original = registry.snapshot('live')
    assert 'configuration_revision' not in original
    draft = {**original, 'settings': {'url': 'wss://after.example/asr/omi'}}
    saved = registry.save({'revision': 0, 'profile': draft})
    assert registry.snapshot('live') == original

    def probe(_cfg, profile, **_kwargs):
        if profile['stage'] == 'live':
            return {'state': 'unavailable' if profile == original else 'ready'}
        return {'state': 'ready'}

    observations = []

    def collect(_cfg, now):
        def delayed(config, profile, **kwargs):
            # Live was already probed when the slower STT check began.
            if now == 160 and profile['stage'] == 'stt':
                registry.activate({'revision': saved['revision'], 'stage': 'live', 'id': original['id']},
                                  prepare=lambda _, publish: publish())
                observations.append(provider_stages(now=now))
            return probe(config, profile, **kwargs)

        return health.collect(cfg, probe=delayed, now=now)

    monitor = health.Monitor(cfg, collect=collect)
    monitor.tick(100)
    assert provider_stages(now=100)['live']['status'] == 'unavailable'
    monitor.tick(160)
    current, = observations
    assert 'live' not in current and current['stt']['status'] == 'ready'
    assert 'live' not in json.loads(health.path(cfg).read_text())['stages']
    assert 'live' not in provider_stages(now=160)
    monitor.tick(161)  # A superseded observation should retry on the next worker tick.
    live = provider_stages(now=161)['live']
    assert live['status'] == 'ready' and live['configuration_revision'] == 1
    assert 'example' not in health.path(cfg).read_text()


def test_live_report_survives_draft_but_cannot_replace_newer_result_after_off_and_return(cfg):
    registry = Registry(cfg)
    live = activate(registry, {'stage': 'live', 'kind': 'external', 'name': 'Live',
                               'settings': {'url': 'wss://first.example/asr'}})
    first = health.collect(cfg, now=100, probe=lambda *a, **kw: {'state': 'ready'})
    registry.save({'revision': 2, 'profile': {'name': 'Draft', 'stage': 'live', 'kind': 'external',
                                              'settings': {'url': 'wss://backup.example/asr'}}})
    health.write(cfg, first)
    assert json.loads(health.path(cfg).read_text())['stages']['live']['name'] == 'Live'
    registry.activate({'stage': 'live', 'revision': 3, 'id': None}, prepare=lambda _, publish: publish())
    off = health.collect(cfg, now=160, probe=lambda *a, **kw: {'state': 'ready'})
    health.write(cfg, off)
    assert json.loads(health.path(cfg).read_text())['stages']['live']['status'] == 'disabled'
    registry.activate({'stage': 'live', 'revision': 4, 'id': live['id']}, prepare=lambda _, publish: publish())
    assert registry.snapshot('live')['configuration_revision'] == live['configuration_revision']
    current = health.collect(cfg, now=220, probe=lambda *a, **kw: {'state': 'unavailable'})
    health.write(cfg, current)
    health.write(cfg, off)
    health.write(cfg, first)
    assert json.loads(health.path(cfg).read_text()) == current


@pytest.mark.parametrize('failure', ['read', 'directory_sync', 'commit', 'rollback'])
def test_failed_live_change_preserves_the_previous_selection_and_health(cfg, monkeypatch, failure):
    from dev_harness import local_providers
    from utils.local_transcription_status import provider_stages

    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(cfg.layout.state_root))
    registry = Registry(cfg)
    activate(registry, {'stage': 'live', 'kind': 'external', 'name': 'Live',
                        'settings': {'url': 'wss://first.example/asr'}})
    saved = registry.read()
    report = health.collect(cfg, now=100, probe=lambda *a, **kw: {'state': 'ready'})
    health.write(cfg, report)
    expected = provider_stages(now=100)
    assert expected['live']['status'] == 'ready'
    if failure == 'read':
        read_text = Path.read_text

        def fail_once(path, *args, **kwargs):
            if path == health.path(cfg):
                monkeypatch.setattr(Path, 'read_text', read_text)
                raise OSError('interrupted')
            return read_text(path, *args, **kwargs)

        monkeypatch.setattr(Path, 'read_text', fail_once)
    if failure == 'directory_sync':
        fsync = os.fsync

        def fail_after_replace(fd):
            if stat.S_ISDIR(os.fstat(fd).st_mode):
                monkeypatch.setattr(os, 'fsync', fsync)
                assert 'live' not in provider_stages(now=100)
                raise OSError('directory sync failed')
            return fsync(fd)

        monkeypatch.setattr(os, 'fsync', fail_after_replace)
    if failure == 'commit':
        def fail_commit(path, state):
            assert path == registry.path
            raise OSError('write failed')

        monkeypatch.setattr(local_providers, 'atomic_json', fail_commit)

    def prepare(_profile, publish):
        publish()
        if failure == 'rollback':
            raise OSError('aborted after publication')

    with pytest.raises((OSError, SettingsError)):
        registry.activate({'stage': 'live', 'revision': saved['revision'], 'id': None}, prepare=prepare)
    assert registry.read() == saved
    assert provider_stages(now=100) == expected
    assert json.loads(health.path(cfg).read_text()) == report


def test_malformed_health_cache_does_not_block_live_and_is_replaced_on_next_check(cfg):
    registry = Registry(cfg)
    health.path(cfg).write_text('{')
    activate(registry, {'stage': 'live', 'kind': 'external', 'name': 'Live',
                        'settings': {'url': 'wss://first.example/asr'}})
    report = health.collect(cfg, probe=lambda *a, **kw: {'state': 'ready'})
    assert health.write(cfg, report)
    assert json.loads(health.path(cfg).read_text())['stages']['live']['status'] == 'ready'


def test_health_publication_and_activation_use_the_same_registry_lock(cfg, monkeypatch):
    registry = Registry(cfg)
    live = activate(registry, {'stage': 'live', 'kind': 'external', 'name': 'Live',
                               'settings': {'url': 'wss://first.example/asr'}})
    atomic = health.atomic_json
    observed = []

    def during_write(path, report):
        with pytest.raises(SettingsError) as conflict:
            registry.activate({'stage': 'live', 'revision': 2, 'id': None}, prepare=lambda _, publish: publish())
        observed.append(conflict.value.status)
        atomic(path, report)

    monkeypatch.setattr(health, 'atomic_json', during_write)
    health.write(cfg, health.collect(cfg, probe=lambda *a, **kw: {'state': 'ready'}))
    assert observed == [409] and registry.snapshot('live')['id'] == live['id']


def test_busy_registry_defers_monitor_without_stopping_transcription(cfg):
    registry = Registry(cfg)
    monitor = health.Monitor(cfg)
    with registry._edit(0):
        monitor.tick(100)
        assert not health.path(cfg).exists()
    monitor.tick(101)
    assert json.loads(health.path(cfg).read_text())['checked_at'] == 101


def test_probe_errors_do_not_stop_the_worker(cfg):
    registry = Registry(cfg)
    activate(registry, {'name': 'LLM', 'stage': 'summary', 'kind': 'openai-compatible',
                        'settings': {'base_url': 'http://100.100.12.34:11434/v1', 'model': 'm'}})

    def probe(*_a, **_k):
        raise RuntimeError('boom')

    report = health.collect(cfg, probe=probe)
    assert report['stages']['summary']['status'] == 'unavailable'
