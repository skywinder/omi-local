import asyncio
from contextlib import AsyncExitStack
import fcntl
import io
import json
import os
from pathlib import Path
import sys
from types import SimpleNamespace

import httpx
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from dev_harness.local_providers import Registry, SettingsError
from dev_harness.local_provider_api import Settings
from dev_harness.local_provider_http import validate_url
from dev_harness.local_provider_probe import probe
from dev_harness.local_library import Library, handler


@pytest.fixture
def cfg(tmp_path):
    state = tmp_path / 'state'
    state.mkdir()
    (state / 'stt-engine.json').write_text(json.dumps({'engine': 'openai-compatible',
        'provider_url': 'http://127.0.0.1:10301/v1', 'model': 'synthetic', 'language': 'auto', 'diarization_model': 'none'}))
    return SimpleNamespace(repo_root=tmp_path, backend_port=20000,
                           layout=SimpleNamespace(state_root=state, services_dir=tmp_path / 'services'))


def summary(name='Synthetic LLM', base='https://llm.example/v1'):
    return {'name': name, 'stage': 'summary', 'kind': 'openai-compatible',
            'settings': {'base_url': base, 'model': 'synthetic-model'}}


@pytest.mark.parametrize('library_environment', [False, True])
def test_first_save_preserves_default_managed_live_and_explicit_off(cfg, monkeypatch, library_environment):
    cfg.local_transport = 'tailscale'
    cfg.container_runtime = False
    if library_environment:
        monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')
    else:
        monkeypatch.delenv('OMI_LOCAL_LIVE_PREVIEW_URL', raising=False)
    registry = Registry(cfg)
    assert registry.snapshot('live')['kind'] == 'parakeet-local'
    registry.save({'revision': 0, 'profile': summary()})
    assert registry.snapshot('live')['name'] == 'Parakeet on this Mac'
    registry.activate({'revision': 1, 'stage': 'live', 'id': None}, prepare=lambda _, publish: publish())
    assert registry.snapshot('live') is None
    assert Registry(cfg).snapshot('live') is None


def test_first_save_respects_explicitly_disabled_legacy_live(cfg):
    cfg.local_transport = 'tailscale'
    cfg.container_runtime = False
    (cfg.layout.state_root / 'live-preview.json').write_text('{"enabled": false}')
    registry = Registry(cfg)
    registry.save({'revision': 0, 'profile': summary()})
    assert registry.snapshot('live') is None


def test_managed_parakeet_card_derives_its_port_and_cannot_target_another(cfg):
    cfg.backend_port = 21000
    registry = Registry(cfg)
    card = {'name': 'Local Parakeet', 'stage': 'live', 'kind': 'parakeet-local', 'settings': {}}
    saved = registry.save({'revision': 0, 'profile': card})
    selected = next(p for p in saved['profiles'] if p['kind'] == 'parakeet-local')
    assert selected['settings']['url'] == 'ws://127.0.0.1:19090/asr'
    with pytest.raises(SettingsError, match='port'):
        registry.save({'revision': saved['revision'], 'profile': {**card, 'settings': {'url': 'ws://127.0.0.1:18090/asr'}}})


def test_translation_defaults_to_applied_summary_and_keeps_credentials_pinned(cfg):
    registry = Registry(cfg)
    # Legacy users with only STT have no text model; never send text to ASR.
    assert registry.snapshot('translation') is None
    saved = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'summary-key'})
    card = saved['profiles'][-1]
    assert registry.snapshot('translation') is None  # A saved draft is not active.
    registry.activate({'revision': 1, 'stage': 'summary', 'id': card['id']},
                      prepare=lambda _, publish: publish())
    inherited = registry.snapshot('translation')
    assert inherited['inherited_from'] == 'summary'
    assert inherited['stage'] == 'translation'
    assert registry.key(inherited) == 'summary-key'
    assert registry.read()['active']['translation'] is None
    assert registry.read()['effective']['translation']['settings'] == card['settings']
    edited = {**card, 'settings': {**card['settings'], 'model': 'draft-only'}}
    registry.save({'revision': 2, 'profile': edited, 'api_key': 'new-key'})
    assert registry.snapshot('translation') == inherited
    assert registry.key(inherited) == 'summary-key'
    assert 'translation' not in registry.pipeline()
    registry.activate({'revision': 3, 'stage': 'summary', 'id': None},
                      prepare=lambda _, publish: publish())
    assert registry.snapshot('translation') is None


def test_explicit_translator_overrides_default_until_returning_to_automatic(cfg):
    registry = Registry(cfg)
    for stage in ('summary', 'translation'):
        saved = registry.save({'revision': registry.read()['revision'],
                               'profile': {**summary(), 'stage': stage}, 'api_key': stage + '-key'})
        registry.activate({'revision': saved['revision'], 'stage': stage, 'id': saved['profiles'][-1]['id']},
                          prepare=lambda _, publish: publish())
    selected = registry.snapshot('translation')
    assert 'inherited_from' not in selected
    assert registry.key(selected) == 'translation-key'
    registry.activate({'revision': registry.read()['revision'], 'stage': 'translation', 'id': None},
                      prepare=lambda _, publish: publish())
    assert registry.key(registry.snapshot('translation')) == 'summary-key'


def test_drafts_are_separate_and_secrets_keep_pinned_versions(cfg):
    registry = Registry(cfg)
    original = (registry.root / 'stt-engine.json').read_bytes()
    initial = registry.read()
    assert not registry.exists and initial['active']['stt'] == 'current-stt'
    saved = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'test-secret-first'})
    profile = saved['profiles'][-1]
    assert profile['has_key'] and saved['active']['summary'] is None
    assert 'test-secret' not in json.dumps(saved)
    assert 'credential_ref' not in json.dumps(saved)
    assert (os.stat(registry.secrets_path).st_mode & 0o777) == 0o600
    activated = registry.activate({'revision': 1, 'stage': 'summary', 'id': profile['id']},
                                  prepare=lambda _snapshot, publish: publish())
    pinned = registry.pipeline()['summary']
    edited = registry.save({'revision': 2, 'profile': {**profile, 'name': 'Renamed'}, 'api_key': 'test-secret-second'})
    assert edited['effective']['summary']['name'] == 'Synthetic LLM'
    assert registry.key(pinned) == 'test-secret-first'
    draft, key = registry.draft({'profile': edited['profiles'][-1]})
    assert key == 'test-secret-second'
    assert registry.key(draft) == key
    assert (registry.root / 'stt-engine.json').read_bytes() == original


def test_changed_endpoint_never_inherits_saved_key_in_probe_or_save(cfg):
    registry = Registry(cfg)
    profile = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'private-test-key'})['profiles'][-1]
    changed = {**profile, 'settings': {'base_url': 'https://different.example/v1', 'model': 'new'}}
    assert registry.draft({'profile': changed})[1] == ''
    updated = registry.save({'revision': 1, 'profile': changed})
    assert updated['profiles'][-1]['has_key'] is False
    assert registry.draft({'profile': updated['profiles'][-1]})[1] == ''


def test_failed_activation_restores_effective_and_rejects_stale_edits(cfg):
    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': summary()})
    def fail(_snapshot, publish):
        publish()
        raise SettingsError('Synthetic startup failed', status=409)
    with pytest.raises(SettingsError):
        registry.activate({'revision': 1, 'stage': 'summary', 'id': saved['profiles'][-1]['id']}, prepare=fail)
    assert registry.read() == saved
    with pytest.raises(SettingsError, match='another window'):
        registry.save({'revision': 0, 'profile': summary()})
    assert registry.read() == saved


def test_clear_key_keeps_active_and_queued_secret_until_explicit_apply(cfg):
    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'old-test-key'})
    profile = saved['profiles'][-1]
    registry.activate({'revision': 1, 'stage': 'summary', 'id': profile['id']}, prepare=lambda _, publish: publish())
    pinned = registry.pipeline()['summary']
    cleared = registry.save({'revision': 2, 'profile': profile, 'clear_key': True})
    assert not cleared['profiles'][-1]['has_key'] and cleared['effective']['summary']['has_key']
    assert registry.key(pinned) == 'old-test-key'
    with pytest.raises(SettingsError):
        registry.delete(profile['id'], 3)
    registry.activate({'revision': 3, 'stage': 'summary', 'id': None}, prepare=lambda _, publish: publish())
    registry.delete(profile['id'], 4)
    assert registry.key(pinned) == 'old-test-key'


@pytest.mark.parametrize('managed', [False, True])
def test_first_save_preserves_resolved_legacy_diarization(cfg, monkeypatch, managed):
    from dev_harness.local_stt import EngineConfig
    from dev_harness import stt_install
    legacy = {} if managed else {'engine': 'whisperx', 'model': 'small', 'language': 'ru'}
    (cfg.layout.state_root / 'stt-engine.json').write_text(json.dumps(legacy))
    if managed:
        (cfg.repo_root / '.local/stt').mkdir(parents=True)
        monkeypatch.setattr(stt_install, 'installed', lambda _: Path('/synthetic/whisperx/bin/python'))
    before = EngineConfig.load(cfg)
    registry = Registry(cfg)
    initial = registry.read()
    assert not registry.exists
    registry.save({'revision': 0, 'profile': summary()})
    after = EngineConfig.load(cfg)
    assert after.diarization_model == before.diarization_model
    assert after.python == before.python and after.model == before.model
    assert bool(initial['effective']['diarization']) == (before.diarization_model != 'none')


def test_stt_switch_cannot_silently_discard_or_restore_embedded_diarization(cfg):
    from dev_harness.local_stt import EngineConfig
    (cfg.layout.state_root / 'stt-engine.json').write_text(json.dumps(
        {'engine': 'whisperx', 'model': 'small', 'language': 'ru'}))
    registry = Registry(cfg)
    remote = {'name': 'Remote STT', 'stage': 'stt', 'kind': 'openai-compatible',
              'settings': {'provider_url': 'https://stt.example/v1', 'model': 'test', 'language': 'auto'}}
    saved = registry.save({'revision': 0, 'profile': remote})
    activate = lambda stage, profile_id: registry.activate(
        {'revision': registry.read()['revision'], 'stage': stage, 'id': profile_id},
        prepare=lambda _, publish: publish())
    with pytest.raises(SettingsError, match='separate diarization provider'):
        activate('stt', saved['profiles'][-1]['id'])
    status, reason = phone_request(cfg, '/activate', payload={
        'revision': saved['revision'], 'stage': 'stt', 'id': saved['profiles'][-1]['id']})
    assert status == 409 and reason['code'] == 'embedded_diarization'
    assert registry.read() == saved
    activate('diarization', None)
    activate('stt', 'current-stt')
    assert EngineConfig.load(cfg).diarization_model == 'none'
    activate('stt', saved['profiles'][-1]['id'])
    with pytest.raises(SettingsError, match='separate diarization provider'):
        activate('diarization', 'current-diarization')
    assert registry.snapshot('diarization') is None


@pytest.mark.parametrize('model', ['bad\x7fmodel', 'bad\x85model', 'bad\u200bmodel'])
def test_model_control_characters_are_rejected_consistently(cfg, model):
    from dev_harness.local_provider_http import model_ids
    profile = summary()
    profile['settings']['model'] = model
    with pytest.raises(SettingsError):
        Registry(cfg).save({'revision': 0, 'profile': profile})
    assert model_ids({'data': [{'id': model}, {'id': 'namespace:model'}]}) == ['namespace:model']


@pytest.mark.parametrize('endpoint,ws', [
    ('http://8.8.8.8/v1', False), ('ws://8.8.8.8/asr', True),
    ('https://user:key@example.com/v1', False), ('https://example.com/v1?key=secret', False),
    ('http://169.254.169.254/latest', False), ('https://example.com/v1\n', False),
])
def test_endpoint_policy_rejects_plain_public_metadata_and_embedded_keys(endpoint, ws):
    with pytest.raises(ValueError):
        validate_url(endpoint, websocket=ws)


def test_explicit_tls_and_lan_destinations_are_supported():
    assert validate_url('https://example.com/v1/') == 'https://example.com/v1'
    assert validate_url('http://192.168.1.2:8000/v1')
    assert validate_url('ws://100.100.1.2/asr', websocket=True)


def test_probe_never_sends_audio_and_does_not_follow_not_ready_to_health(cfg, monkeypatch):
    seen = []
    def respond(request):
        seen.append(request)
        assert request.method == 'GET' and request.content == b''
        return httpx.Response(503, json={'ready': False, 'private': 'must not reach UI'})
    from dev_harness import local_provider_probe
    monkeypatch.setattr(local_provider_probe.transport, 'client',
                        lambda **kwargs: httpx.Client(transport=httpx.MockTransport(respond)))
    report = probe(cfg, {'stage': 'diarization', 'kind': 'mycelia', 'settings': {'base_url': 'https://test.example'}})
    assert report['state'] == 'unavailable' and len(seen) == 1
    assert seen[0].url.path == '/ready'
    assert 'private' not in json.dumps(report)


def test_model_discovery_accepts_blank_model_but_save_reports_field(cfg, monkeypatch):
    api = Settings(cfg)
    draft = summary()
    draft['settings']['model'] = ''
    from dev_harness import local_provider_probe
    transport = httpx.MockTransport(lambda _: httpx.Response(200, json={'data': [{'id': 'namespace:model'}]}))
    monkeypatch.setattr(local_provider_probe.transport, 'client', lambda **_: httpx.Client(transport=transport))
    result = api.dispatch('POST', '/api/settings/models', {'profile': draft})
    assert result['models'] == ['namespace:model']
    with pytest.raises(SettingsError) as error:
        api.dispatch('POST', '/api/settings/save', {'revision': 0, 'profile': draft})
    assert error.value.field == 'model'
    assert not api.registry.exists


def test_explicit_negative_readiness_cannot_activate_diarization(cfg, monkeypatch):
    registry = Registry(cfg)
    draft = {'name': 'Diarization', 'stage': 'diarization', 'kind': 'mycelia',
             'settings': {'base_url': 'https://diarization.example'}}
    saved = registry.save({'revision': 0, 'profile': draft})
    from dev_harness import local_provider_probe
    transport = httpx.MockTransport(lambda _: httpx.Response(200, json={'ready': False}))
    monkeypatch.setattr(local_provider_probe.transport, 'client', lambda **_: httpx.Client(transport=transport))
    with pytest.raises(SettingsError):
        registry.activate({'revision': 1, 'stage': 'diarization', 'id': saved['profiles'][-1]['id']})
    assert registry.read() == saved


def http_request(cfg, path, *, method='POST', payload=None, overrides=None):
    body = json.dumps(payload or {}).encode()
    headers = {'Host': '127.0.0.1:20001', 'Origin': 'http://127.0.0.1:20001',
               'Content-Type': 'application/json', 'Content-Length': str(len(body)),
               'X-Omiloc-Request': 'settings', **(overrides or {})}
    raw = (f'{method} {path} HTTP/1.0\r\n' + ''.join(f'{k}: {v}\r\n' for k, v in headers.items()) + '\r\n').encode() + body
    class Socket:
        output = io.BytesIO()
        def makefile(self, *_):
            return io.BytesIO(raw)
        def sendall(self, value):
            self.output.write(value)
    sock = Socket()
    handler(Library(cfg.layout.services_dir), Path(__file__).resolve().parents[3] / 'web-local',
            settings=Settings(cfg))(sock, ('127.0.0.1', 1234), SimpleNamespace(server_port=20001))
    head, data = sock.output.getvalue().split(b'\r\n\r\n', 1)
    return int(head.split()[1]), json.loads(data)


def test_actual_http_settings_roundtrip_and_origin_guards(cfg):
    status, initial = http_request(cfg, '/api/settings', method='GET')
    assert status == 200 and initial['revision'] == 0
    payload = {'revision': 0, 'profile': summary(), 'api_key': 'synthetic-test-secret'}
    for invalid in ({'Origin': 'https://hostile.example'}, {'X-Forwarded-Host': '127.0.0.1:20001'},
                    {'X-Omiloc-Request': 'delete'}, {'Sec-Fetch-Site': 'cross-site'}):
        assert http_request(cfg, '/api/settings/save', payload=payload, overrides=invalid)[0] == 403
        assert not Registry(cfg).exists
    status, saved = http_request(cfg, '/api/settings/save', payload=payload)
    assert status == 200 and saved['profiles'][-1]['has_key']
    assert 'synthetic-test-secret' not in json.dumps(saved)
    assert http_request(cfg, '/api/settings/save', payload=payload)[0] == 409
    assert http_request(cfg, '/api/settings/save', payload=payload, overrides={'Content-Length': '999999'})[0] == 400


def phone_request(cfg, operation='', **kwargs):
    return http_request(cfg, '/api/processing' + operation,
                        overrides={'X-Omiloc-Request': 'processing'}, **kwargs)


def test_shared_summary_catalog_preserves_drafts_and_pins_only_the_applied_default(cfg):
    registry = Registry(cfg)
    assert http_request(cfg, '/api/processing/summary-settings', method='GET')[0] == 403
    code, initial = phone_request(cfg, '/summary-settings', method='GET')
    assert code == 200 and initial['revision'] == 0 and initial['default_template_id'] == 'standard'
    assert initial['default_profile_id'] is None
    prepared = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'fixture-summary-key'})
    identifier = prepared['profiles'][-1]['id']
    registry.activate({'revision': 1, 'stage': 'summary', 'id': identifier},
                      prepare=lambda _, publish: publish())
    before = registry.pipeline()['summary']
    assert 'template' not in before
    custom = {'id': 'decisions', 'name': 'Decisions', 'prompt': 'List decisions.\nInclude owners.'}
    body = {'revision': 2, 'templates': [*initial['templates'], custom], 'default_template_id': 'standard'}
    status, result = phone_request(cfg, '/summary-settings', payload=body)
    assert status == 200 and result['revision'] == 3
    assert result['default_profile_id'] == identifier
    assert 'fixture-summary-key' not in json.dumps(result)
    assert registry.pipeline()['summary'] == before
    assert phone_request(cfg, '/summary-settings', payload=body)[0] == 409
    updated = {**body, 'revision': 3, 'default_template_id': custom['id']}
    assert phone_request(cfg, '/summary-settings', payload={**updated, 'default_template_id': 'missing'})[0] == 400
    assert phone_request(cfg, '/summary-settings', payload=updated)[0] == 200
    after = registry.pipeline()['summary']
    assert after['template'] == custom and registry.key(after) == 'fixture-summary-key'
    assert registry.snapshot('summary') == before
    assert 'template' not in before


def test_summary_regeneration_uses_the_confirmed_model_and_template(cfg, monkeypatch):
    from dev_harness import local_summary_regeneration

    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'fixture-summary-key'})
    profile = saved['profiles'][-1]
    registry.activate({'revision': 1, 'stage': 'summary', 'id': profile['id']},
                      prepare=lambda _, publish: publish())
    code, data = phone_request(cfg, '/regenerate-summary', method='GET')
    assert code == 200 and 'fixture-summary-key' not in json.dumps(data)
    assert http_request(cfg, '/api/processing/regenerate-summary', method='GET')[0] == 403
    provider, = data['providers']
    template, = data['templates']
    body = {
        'provider_binding': provider['binding'], 'template_id': template['id'],
        'template_digest': '0' * 64, 'transcript': '[1.0] Corrected transcript.', 'prompt': 'Extract decisions.',
    }
    received = []

    def summarize(snapshot, key, transcript, *_args, **_kwargs):
        assert key == 'fixture-summary-key'
        received.append((snapshot, transcript))
        assert _kwargs['include_model']
        return {'title': 'Generated title', 'overview': 'Generated recap', 'model': 'loaded-model'}

    monkeypatch.setattr(local_summary_regeneration.local_pipeline, 'summarize_text', summarize)
    assert phone_request(cfg, '/regenerate-summary', payload=body)[0] == 409
    assert not received
    body['template_digest'] = template['digest']
    status, generated = phone_request(cfg, '/regenerate-summary', payload=body)
    assert status == 200
    assert generated['model'] == 'loaded-model'
    snapshot, transcript = received.pop()
    assert snapshot['template']['prompt'] == body['prompt'] and transcript == body['transcript']


def test_recording_chat_sends_transcript_only_to_the_confirmed_model(cfg, monkeypatch):
    from dev_harness import local_recording_chat

    registry = Registry(cfg)
    assert phone_request(cfg, '/recording-chat', method='GET') == (200, {'provider': None})
    state = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'fixture-chat-key'})
    profile = state['profiles'][-1]
    registry.activate({'revision': 1, 'stage': 'summary', 'id': profile['id']},
                      prepare=lambda _, publish: publish())
    status, data = phone_request(cfg, '/recording-chat', method='GET')
    assert status == 200
    assert data['provider']['host'] == 'llm.example'
    assert 'fixture-chat-key' not in json.dumps(data)
    assert http_request(cfg, '/api/processing/recording-chat', method='GET')[0] == 403

    citations = [1]
    sent = []

    def respond(client, url, **kwargs):
        assert url == 'https://llm.example/v1/chat/completions'
        assert client.headers['Authorization'] == 'Bearer fixture-chat-key'
        sent.append(kwargs['json'])
        return {'choices': [{'finish_reason': 'stop', 'message': {
            'content': json.dumps({'answer': 'The plan was accepted.', 'sources': citations}),
        }}]}

    monkeypatch.setattr(local_recording_chat.transport, 'post_json', respond)
    body = {'binding': '0' * 64, 'question': 'Was the plan accepted?', 'sources': ['We accepted the plan.'], 'history': []}
    assert phone_request(cfg, '/recording-chat', payload=body)[0] == 409
    assert sent == []
    body['binding'] = data['provider']['binding']
    assert phone_request(cfg, '/recording-chat', payload=body) == (200, {
        'answer': 'The plan was accepted.', 'sources': [1],
    })
    assert json.loads(sent[0]['messages'][1]['content'])['transcript'] == [
        {'source': 1, 'text': 'We accepted the plan.'},
    ]
    citations[:] = [2]
    assert phone_request(cfg, '/recording-chat', payload=body)[0] == 502
    assert phone_request(cfg, '/archive-chat', method='GET') == (200, data)
    assert phone_request(cfg, '/archive-chat', payload=body)[0] == 400
    body['sources'] = ['We accepted the plan.', 'We confirmed it later.']
    body['recordings'] = [
        {'recording': 1, 'title': 'First meeting', 'started_at': '2026-05-01T12:00:00+00:00'},
        {'recording': 2, 'title': 'Second meeting', 'started_at': '2026-05-08T12:00:00+00:00'},
    ]
    assert phone_request(cfg, '/archive-chat', payload=body) == (200, {
        'answer': 'The plan was accepted.', 'sources': [2],
    })
    assert json.loads(sent[-1]['messages'][1]['content'])['transcript'] == [
        {'source': index, 'text': line, **recording}
        for index, (line, recording) in enumerate(zip(body['sources'], body['recordings']), 1)
    ]


def test_daily_recap_sends_only_selected_excerpts_to_the_confirmed_model(cfg, monkeypatch):
    from dev_harness import local_recording_chat

    registry = Registry(cfg)
    state = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'fixture-daily-key'})
    registry.activate({'revision': 1, 'stage': 'summary', 'id': state['profiles'][-1]['id']},
                      prepare=lambda _, publish: publish())
    status, data = phone_request(cfg, '/daily-recap', method='GET')
    assert status == 200
    assert http_request(cfg, '/api/processing/daily-recap', method='GET')[0] == 403
    calls = []

    def complete(_registry, profile, payload):
        assert registry.key(profile) == 'fixture-daily-key'
        calls.append(json.loads(payload['messages'][-1]['content']))
        return {'headline': 'A day', 'overview': 'An overview', 'highlights': [], 'decisions': []}

    monkeypatch.setattr(local_recording_chat, '_complete', complete)
    excerpt = {'source': 1, 'title': 'Meeting', 'text': 'Saved evidence.', 'kind': 'recap'}
    request = {'binding': '0' * 64, 'sources': [excerpt]}
    assert phone_request(cfg, '/daily-recap', payload=request)[0] == 409
    assert not calls
    request['binding'] = data['provider']['binding']
    assert phone_request(cfg, '/daily-recap', payload=request)[0] == 200
    assert calls == [[excerpt]]


def test_task_suggestions_use_only_the_confirmed_model(cfg, monkeypatch):
    from dev_harness import local_recording_chat

    registry = Registry(cfg)
    assert phone_request(cfg, '/task-suggestions', method='GET') == (200, {'provider': None})
    state = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'fixture-task-key'})
    profile = state['profiles'][-1]
    registry.activate({'revision': 1, 'stage': 'summary', 'id': profile['id']},
                      prepare=lambda _, publish: publish())
    status, data = phone_request(cfg, '/task-suggestions', method='GET')
    assert status == 200 and data['provider']['host'] == 'llm.example'
    assert http_request(cfg, '/api/processing/task-suggestions', method='GET')[0] == 403
    sent = []
    reply = {'suggestions': [{'description': 'Send the budget', 'source': 1}]}

    def respond(client, url, **kwargs):
        assert url == 'https://llm.example/v1/chat/completions'
        assert client.headers['Authorization'] == 'Bearer fixture-task-key'
        sent.append(kwargs['json'])
        return {'choices': [{'message': {'content': json.dumps(reply)}}]}

    monkeypatch.setattr(local_recording_chat.transport, 'post_json', respond)
    body = {'binding': '0' * 64, 'sources': ['I will send the budget.']}
    assert phone_request(cfg, '/task-suggestions', payload=body)[0] == 409
    assert not sent
    body['binding'] = data['provider']['binding']
    assert phone_request(cfg, '/task-suggestions', payload=body) == (200, reply)
    assert json.loads(sent[0]['messages'][-1]['content']) == [{'source': 1, 'text': body['sources'][0]}]


def test_phone_remote_profile_roundtrip_reuses_keys_revision_and_activation(cfg, monkeypatch):
    from dev_harness import local_provider_probe
    monkeypatch.setattr(local_provider_probe, 'probe', lambda *_args, **_kwargs: {'state': 'ready'})
    profile = {'name': 'Synthetic server', 'stage': 'diarization', 'kind': 'mycelia',
               'settings': {'base_url': 'https://diarization.example', 'min_speakers': 1}}
    status, saved = phone_request(cfg, '/save', payload={'revision': 0, 'profile': profile, 'api_key': 'synthetic-secret'})
    selected = saved['profiles'][-1]
    assert status == 200 and selected['can_edit'] and selected['has_key']
    assert 'synthetic-secret' not in json.dumps(saved)
    assert phone_request(cfg, '/save', payload={'revision': 0, 'profile': profile})[0] == 409
    status, active = phone_request(cfg, '/activate', payload={'revision': 1, 'stage': 'diarization', 'id': selected['id']})
    assert status == 200 and active['effective']['diarization']['id'] == selected['id']
    status, disabled = phone_request(cfg, '/activate', payload={'revision': 2, 'stage': 'diarization', 'id': None})
    assert status == 200 and disabled['effective']['diarization'] is None
    assert phone_request(cfg, '/profiles/' + selected['id'], method='DELETE', payload={'revision': 3})[0] == 200


def test_phone_can_select_prepared_engines_but_never_edit_host_execution(cfg, monkeypatch):
    from dev_harness import local_provider_probe
    monkeypatch.setattr(local_provider_probe, 'probe', lambda *_args, **_kwargs: {'state': 'available'})
    registry = Registry(cfg)
    native = {'name': 'Prepared local', 'stage': 'stt', 'kind': 'whisperx',
              'settings': {'model': 'small', 'language': 'ru', 'python': '/synthetic/private/bin/python'}}
    saved = registry.save({'revision': 0, 'profile': native})
    native['id'] = saved['profiles'][-1]['id']
    status, public = phone_request(cfg, method='GET')
    assert status == 200 and not public['profiles'][-1]['can_edit']
    assert '/synthetic/private' not in json.dumps(public)
    assert phone_request(cfg, '/save', payload={'revision': 1, 'profile': native})[0] == 403
    assert phone_request(cfg, '/probe', payload={'profile': native})[0] == 403
    assert not public['profiles'][-1]['can_probe_saved']
    assert phone_request(cfg, '/probe', payload={'revision': 1, 'id': native['id']})[0] == 403
    assert phone_request(cfg, '/profiles/' + native['id'], method='DELETE', payload={'revision': 1})[0] == 403
    status, selected = phone_request(cfg, '/activate', payload={'revision': 1, 'stage': 'stt', 'id': native['id']})
    assert status == 200 and selected['active']['stt'] == native['id']


@pytest.mark.parametrize('status', [404, 405])
def test_live_probe_retains_nested_health_when_root_is_missing(cfg, monkeypatch, status):
    from dev_harness import local_provider_probe
    paths = []

    def respond(request):
        paths.append(request.url.path)
        assert request.method == 'GET' and not request.content
        return httpx.Response(status) if request.url.path == '/health' else httpx.Response(200, json={'ready': False})

    monkeypatch.setattr(local_provider_probe.transport, 'client',
                        lambda **_: httpx.Client(transport=httpx.MockTransport(respond)))
    card = {'stage': 'live', 'kind': 'external', 'settings': {'url': 'wss://test.example/asr/omi'}}
    assert probe(cfg, card)['state'] == 'unavailable'
    assert paths == ['/health', '/asr/health']


def test_saved_managed_live_check_only_looks_up_health(cfg, monkeypatch):
    from dev_harness import local_provider_probe
    card = {'stage': 'live', 'kind': 'whisperlivekit', 'name': 'Managed',
            'settings': {'url': 'ws://127.0.0.1:12345/asr', 'model_dir': '/private/model', 'python': '/missing/python'}}
    state = Registry(cfg).save({'revision': 0, 'profile': card})
    _, public = phone_request(cfg, method='GET')
    row = public['profiles'][-1]
    assert row['can_probe_saved'] and not row['can_edit']
    assert '/private/' not in json.dumps(public)
    paths = []

    def respond(request):
        paths.append(request.url.path)
        assert request.method == 'GET' and not request.content
        return httpx.Response(200, json={'ready': True})

    monkeypatch.setattr(local_provider_probe.transport, 'client',
                        lambda **_: httpx.Client(transport=httpx.MockTransport(respond)))
    status, result = phone_request(cfg, '/probe', payload={'revision': state['revision'], 'id': row['id']})
    assert status == 200 and result['state'] == 'ready'
    assert paths == ['/health'] and Registry(cfg).read() == state


def test_paired_non_live_switch_rechecks_idle_after_preparation_before_publication(cfg, monkeypatch):
    from dev_harness import local_provider_probe, local_provider_relay, local_stt_services
    cfg.local_transport = 'tailscale'
    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': summary()})
    change = {'revision': saved['revision'], 'stage': 'summary', 'id': saved['profiles'][-1]['id']}
    events = []

    def ready(*args, **kwargs):
        events.append('prepared')
        return {'state': 'ready'}

    def busy(_cfg):
        events.append('busy')
        raise local_stt_services.ServiceError('Recording started during preparation')

    monkeypatch.setattr(local_provider_probe, 'probe', ready)
    monkeypatch.setattr(local_stt_services, '_capture_status', busy)
    assert phone_request(cfg, '/activate', payload=change)[0] == 409
    assert events == ['prepared', 'busy'] and registry.read() == saved
    monkeypatch.setattr(local_stt_services, '_capture_status', lambda _: {'capture': {'state': 'idle'}})
    with local_provider_relay.session_gate(cfg):
        assert phone_request(cfg, '/activate', payload=change)[0] == 409
    assert registry.read() == saved
    assert phone_request(cfg, '/activate', payload=change)[0] == 200


@pytest.mark.parametrize('transport,stage', [('tailscale', 'summary'), ('ngrok', 'live')])
def test_capture_registration_after_idle_snapshot_prevents_publication(cfg, monkeypatch, transport, stage):
    from dev_harness import local_provider_probe, local_provider_relay, local_stt_services
    from routers.listen import registry as listen

    cfg.local_transport = transport
    cfg.provider_mode = 'offline'
    monkeypatch.setenv('OMI_LOCAL_TRANSPORT', transport)
    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(cfg.layout.state_root))
    (cfg.layout.state_root / 'live-stt.json').write_text('{"enabled":false}')
    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': summary()})
    assert registry.snapshot('live') is None
    change = {'revision': saved['revision'], 'stage': stage,
              'id': saved['profiles'][-1]['id'] if stage == 'summary' else None}
    monkeypatch.setattr(local_provider_probe, 'probe', lambda *a, **kw: {'state': 'ready'})
    monkeypatch.setattr(local_stt_services, 'start_provider_relay', lambda cfg: None)
    monkeypatch.setattr(local_stt_services, 'start_configured', lambda *a, **kw: None)
    idle = {'capture': {'state': 'idle'}, 'live_transcript': {'configurable': True}}

    class Session:
        offline_runtime = True
        request = SimpleNamespace(uid='synthetic-owner')

    async def race():
        loop = asyncio.get_running_loop()
        session = Session()
        calls = []

        def status(_cfg):
            calls.append('idle')
            if len(calls) == (2 if stage == 'live' else 1):
                # The backend has already sampled idle. A /listen session starts
                # before Apply sees that response. Live Off needs no open relay.
                enter = capture.enter_async_context(listen.registered(session))
                assert asyncio.run_coroutine_threadsafe(enter, loop).result(timeout=10)
            return idle

        monkeypatch.setattr(local_stt_services, '_capture_status', status)
        async with AsyncExitStack() as capture:
            request, path = ((phone_request, '/activate') if stage == 'summary'
                             else (http_request, '/api/settings/activate'))
            response = await asyncio.to_thread(request, cfg, path, payload=change)
            assert listen._sessions_for(session.request.uid) == [session]
            assert response[0] == 409
            assert registry.read() == saved
            with local_provider_relay.session_gate(cfg, exclusive=True):
                pass  # No relay session could have prevented this publication.
        assert not listen._sessions_for(session.request.uid)

    asyncio.run(race())
    monkeypatch.setattr(local_stt_services, '_capture_status', lambda _: idle)
    assert phone_request(cfg, '/activate', payload=change)[0] == 200


@pytest.mark.parametrize('direct', [None, 'ws://127.0.0.1:18094/asr', 'ws://127.0.0.1:18090/asr'])
def test_new_backend_can_register_capture_while_first_relay_attachment_is_being_verified(cfg, monkeypatch, direct):
    from dev_harness import cli, local_provider_relay, local_stt_services as services

    cfg.local_transport = 'ngrok'
    cfg.provider_mode = 'offline'
    if direct:
        (cfg.layout.state_root / 'live-preview.json').write_text(json.dumps({'enabled': True, 'url': direct}))
    else:
        (cfg.layout.state_root / 'live-stt.json').write_text('{"enabled":false}')
    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': {
        'stage': 'live', 'kind': 'external', 'name': 'Remote', 'settings': {'url': 'wss://new.example/asr'}}})
    change = {'revision': saved['revision'], 'stage': 'live', 'id': saved['profiles'][-1]['id']}
    started = []

    async def probe(*args, **kwargs):
        pass

    monkeypatch.setattr(services, 'start_provider_relay', lambda _: None)
    monkeypatch.setattr(services, 'start_configured', lambda *args, **kwargs: None)
    monkeypatch.setattr(local_provider_relay, 'probe', probe)
    monkeypatch.setattr(cli, '_service_record', lambda *_: {'pid': 123, 'local_live_preview_url': direct or ''})
    monkeypatch.setattr(cli, '_start_app_services', lambda *a, **kw: started.append(True))
    if direct:
        assert saved['effective']['live']['kind'] == 'external'
        assert saved['effective']['live']['settings'] == {'url': direct}

    with (cfg.layout.state_root / 'provider-capture.lock').open('a') as capture:
        def stop(*args):
            with pytest.raises(BlockingIOError):
                fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)

        def status(_cfg):
            if started:
                # The new backend can already admit a silence detector, although
                # the HTTP response confirming relay readiness is still pending.
                fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
                with local_provider_relay.session_gate(cfg):
                    old = registry.snapshot('live')
                    if direct:
                        assert local_provider_relay.upstream(old, cfg)[0] == direct
                    else:
                        assert old is None
            return {'capture': {'state': 'idle'}, 'live_transcript': {'configurable': bool(started)}}

        monkeypatch.setattr(cli, '_stop_single_service', stop)
        monkeypatch.setattr(services, '_capture_status', status)
        assert phone_request(cfg, '/activate', payload=change)[0] == 409
        assert started == [True] and registry.read() == saved
    monkeypatch.setattr(services, '_capture_status', lambda _: {'live_transcript': {'configurable': True}})
    assert phone_request(cfg, '/activate', payload=change)[0] == 200
    assert registry.snapshot('live')['id'] == change['id'] and started == [True]


def test_direct_backend_with_unrepresented_live_address_is_not_detached(cfg, monkeypatch):
    from dev_harness import cli, local_stt_services as services

    cfg.local_transport = 'ngrok'
    cfg.provider_mode = 'offline'
    # Older registries may already have lost the explicit preview during a draft save.
    (cfg.layout.state_root / 'live-preview.json').write_text('{"enabled":false}')
    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': summary()})
    address = 'ws://127.0.0.1:18094/asr'
    (cfg.layout.state_root / 'live-preview.json').write_text(json.dumps({'enabled': True, 'url': address}))
    monkeypatch.setattr(services, '_capture_status', lambda _: {'live_transcript': {}})
    monkeypatch.setattr(services, 'start_provider_relay', lambda _: None)
    monkeypatch.setattr(cli, '_service_record', lambda *_: {'pid': 123, 'local_live_preview_url': address})
    monkeypatch.setattr(cli, '_stop_single_service', lambda *_: pytest.fail('direct listener still in use'))
    with pytest.raises(services.ServiceError, match='direct'):
        registry.activate({'revision': 1, 'stage': 'live', 'id': None})
    assert registry.read() == saved


def test_paired_activation_pins_publication_and_rollback_but_not_preparation(cfg):
    cfg.local_transport = 'tailscale'
    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': summary()})
    change = {'revision': saved['revision'], 'stage': 'summary', 'id': saved['profiles'][-1]['id']}

    with (cfg.layout.state_root / 'provider-capture.lock').open('a') as capture:
        def prepare(_profile, publish):
            fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
            fcntl.flock(capture, fcntl.LOCK_UN)
            publish()
            with pytest.raises(BlockingIOError):
                fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
            raise RuntimeError('synthetic startup failure')

        with pytest.raises(RuntimeError, match='startup failure'):
            registry.activate(change, prepare=prepare)
        fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
        assert registry.read() == saved


def test_saved_network_probe_uses_only_the_revisioned_card_and_never_activates(cfg, monkeypatch):
    from dev_harness import local_provider_probe
    registry = Registry(cfg)
    live = {'name': 'Paired Live', 'stage': 'live', 'kind': 'external',
            'settings': {'url': 'wss://live.example/asr/omi', 'preview_mode': 'draft'}}
    stt = {'name': 'Second recognizer', 'stage': 'stt', 'kind': 'openai-compatible',
           'settings': {'provider_url': 'https://speech.example/v1', 'model': 'speech', 'runtime_revision': 'v2'}}
    for revision, profile in enumerate([live, stt]):
        saved = registry.save({'revision': revision, 'profile': profile, 'api_key': 'synthetic'})
    seen = []

    def respond(request):
        assert request.method == 'GET' and not request.content
        assert request.headers['authorization'] == 'Bearer synthetic'
        seen.append(request.url.path)
        if request.url.path == '/health':
            return httpx.Response(200, json={'ready': False})
        return httpx.Response(200, json={'data': [{'id': 'speech'}]})

    def client(*, key, timeout):
        return httpx.Client(transport=httpx.MockTransport(respond), headers={'Authorization': 'Bearer ' + key})

    monkeypatch.setattr(local_provider_probe.transport, 'client', client)
    status, public = phone_request(cfg, method='GET')
    assert status == 200
    for card, expected in zip(public['profiles'][-2:], ['unavailable', 'ready']):
        assert card['can_probe_saved'] and not card['can_edit']
        payload = {'revision': public['revision'], 'id': card['id']}
        assert phone_request(cfg, '/probe', payload={**payload, 'revision': 1})[0] == 409
        assert phone_request(cfg, '/probe', payload={**payload, 'api_key': 'other'})[0] == 403
        assert phone_request(cfg, '/save', payload={'revision': 2, 'profile': card})[0] == 403
        status, result = phone_request(cfg, '/probe', payload=payload)
        assert status == 200 and result['state'] == expected and 'synthetic' not in json.dumps(result)
    assert Settings(cfg).dispatch('POST', '/api/settings/probe', {'profile': saved['profiles'][-2]})['state'] == 'unavailable'
    assert seen == ['/health', '/v1/models', '/health']
    assert registry.read() == saved
    live['settings']['preview_mode'] = 'invalid'
    with pytest.raises(SettingsError):
        registry.save({'revision': 2, 'profile': live})


def test_phone_external_live_cannot_install_or_replace_managed_diarization(cfg):
    registry = Registry(cfg)
    profile = {'name': 'Prepared live speakers', 'stage': 'live', 'kind': 'external',
               'settings': {'url': 'wss://live.example/asr', 'diarization': {
                   'enabled': True, 'python': '/synthetic/private/bin/python', 'port': 19091}}}
    saved = registry.save({'revision': 0, 'profile': profile})
    profile['id'] = saved['profiles'][-1]['id']
    assert phone_request(cfg, '/save', payload={'revision': 1, 'profile': profile})[0] == 403
    profile['settings'] = {'url': 'wss://different.example/asr'}
    assert phone_request(cfg, '/save', payload={'revision': 1, 'profile': profile})[0] == 403
    assert registry.read() == saved


def test_phone_request_guards_and_url_validation(cfg):
    profile = {'name': 'Remote', 'stage': 'stt', 'kind': 'openai-compatible',
               'settings': {'provider_url': 'http://public.example/v1', 'model': 'synthetic'}}
    assert phone_request(cfg, '/save', payload={'revision': 0, 'profile': profile})[0] == 400
    profile['settings']['provider_url'] = 'https://stt.example/v1'
    assert http_request(cfg, '/api/processing/save', payload={'revision': 0, 'profile': profile})[0] == 403
    private_fields = summary()
    private_fields['settings']['python'] = '/synthetic/private/bin/python'
    assert phone_request(cfg, '/save', payload={'revision': 0, 'profile': private_fields})[0] == 403
    assert phone_request(cfg, '/activate', payload={'revision': 0, 'stage': 'unknown', 'id': None})[0] == 400
    assert not Registry(cfg).exists


def test_phone_processing_hides_local_speaker_cache():
    from dev_harness.local_provider_api import Processing
    profile = {'stage': 'diarization', 'kind': 'pyannote', 'settings': {
        'speaker_model': 'pyannote/speaker-diarization-community-1', 'speaker_cache': '/private/example'}}
    state = {'profiles': [profile], 'effective': {'diarization': profile}}
    public = Processing.public(state)
    assert 'speaker_cache' not in public['profiles'][0]['settings']
    assert 'speaker_cache' not in public['effective']['diarization']['settings']


def test_phone_edits_text_profiles_and_can_restore_inherited_translation(cfg, monkeypatch):
    from dev_harness import local_provider_http

    checks = []

    def metadata(client, url):
        checks.append((url, client.headers.get('Authorization')))
        return httpx.Response(200, json={'data': [{'id': 'synthetic-model'}, {'id': 'next-model'}]},
                              request=httpx.Request('GET', url))

    monkeypatch.setattr(local_provider_http, 'metadata_get', metadata)
    endpoint = 'http://127.0.0.1:10373/v1'
    card = summary(base=endpoint)
    card['settings']['reasoning'] = 'off'
    card['settings']['model_source'] = 'profile'
    status, catalog = phone_request(cfg, '/models', payload={'profile': card, 'api_key': 'synthetic-summary-key'})
    assert status == 200 and catalog['models'] == ['next-model', 'synthetic-model']
    assert not Registry(cfg).exists
    status, saved = phone_request(cfg, '/save', payload={
        'revision': 0, 'profile': card, 'api_key': 'synthetic-summary-key',
    })
    assert status == 200 and saved['text_model_profiles_version'] == 1
    assert saved['effective']['summary'] is None and saved['effective']['translation'] is None
    prepared = saved['profiles'][-1]
    assert prepared['can_edit'] and prepared['has_key'] and prepared['settings']['reasoning'] == 'off'
    assert prepared['settings']['model_source'] == 'profile'
    assert 'synthetic-summary-key' not in json.dumps(saved)
    parsed = {**card, 'id': prepared['id']}
    assert phone_request(cfg, '/probe', payload={'profile': parsed})[0] == 200
    status, active = phone_request(cfg, '/activate', payload={
        'revision': 1, 'stage': 'summary', 'id': prepared['id'],
    })
    assert status == 200 and active['effective']['summary']['id'] == prepared['id']
    inherited = active['effective']['translation']
    assert inherited['id'] == prepared['id'] and inherited['inherited_from'] == 'summary'
    assert inherited['settings']['model'] == card['settings']['model']
    assert len(checks) == 3 and all(c == (endpoint + '/models', 'Bearer synthetic-summary-key') for c in checks)

    translated = {**summary('Translator', endpoint), 'stage': 'translation'}
    status, saved_translation = phone_request(cfg, '/save', payload={'revision': 2, 'profile': translated})
    assert status == 200 and saved_translation['effective']['translation'] == inherited
    explicit_id = saved_translation['profiles'][-1]['id']
    status, active_translation = phone_request(cfg, '/activate', payload={
        'revision': 3, 'stage': 'translation', 'id': explicit_id,
    })
    assert status == 200 and active_translation['effective']['translation']['id'] == explicit_id
    assert active_translation['effective']['summary'] == active['effective']['summary']
    assert checks[-1] == (endpoint + '/models', None)
    status, restored = phone_request(cfg, '/activate', payload={'revision': 4, 'stage': 'translation', 'id': None})
    assert status == 200 and restored['effective']['translation'] == inherited
    assert phone_request(cfg, f'/profiles/{explicit_id}', method='DELETE', payload={'revision': 5})[0] == 200
    assert Registry(cfg).snapshot('summary')['id'] == prepared['id']


def test_live_activation_indeterminate_is_distinct_from_ordinary_failure(cfg, monkeypatch):
    from dev_harness import local_stt_services
    def uncertain(*_args, **_kwargs):
        raise local_stt_services.ActivationIndeterminate('synthetic-private-diagnostic')
    monkeypatch.setattr(local_stt_services, 'activate', uncertain)
    status, saved = http_request(cfg, '/api/settings/save', payload={'revision': 0, 'profile': {
        'name': 'Synthetic Live', 'stage': 'live', 'kind': 'external',
        'settings': {'url': 'wss://live.example/asr'}}})
    assert status == 200
    status, result = http_request(cfg, '/api/settings/activate', payload={
        'revision': 1, 'stage': 'live', 'id': saved['profiles'][-1]['id']})
    assert status == 503 and result['outcome'] == 'indeterminate'
    assert 'synthetic-private-diagnostic' not in json.dumps(result)
    assert Registry(cfg).read() == saved


def test_legacy_summary_policy_survives_restart_and_explicit_selection_wins(cfg, monkeypatch):
    from dev_harness import local_live_translation, local_pipeline, local_provider_health, local_provider_http
    from dev_harness.local_provider_cli import editable
    from dev_harness.local_recording_chat import chat_provider

    registry = Registry(cfg)
    old = registry.save({'revision': 0, 'profile': summary(base='http://127.0.0.1:10373/v1'),
                         'api_key': 'synthetic-key'})
    profile_id = old['profiles'][-1]['id']
    registry.activate({'revision': 1, 'stage': 'summary', 'id': profile_id}, prepare=lambda _, publish: publish())
    assert registry.snapshot('summary')['settings']['model'] == 'synthetic-model'
    original = registry.path.read_bytes()

    monkeypatch.setenv('OMI_SUMMARY_MODEL_DEFAULT', 'provider')
    registry = Registry(cfg)
    assert 'model' not in registry.read()['effective']['summary']['settings']
    assert registry.path.read_bytes() == original
    assert editable(registry.read()['profiles'][-1])['settings']['model_source'] == 'provider'
    assert chat_provider(registry)['provider'] is None

    requests = []
    catalogue = [{'id': 'embedding', 'status': 'loaded', 'type': 'embedding'}, {'id': 'fallback'},
                 {'id': 'loaded-text', 'status': {'value': 'loaded'}}, {'id': 'explicit-model'}]

    def respond(request):
        assert request.headers['Authorization'] == 'Bearer synthetic-key'
        if request.url.path == '/v1/models':
            return httpx.Response(200, json={'data': catalogue})
        assert request.url.path == '/v1/chat/completions'
        body = json.loads(request.content)
        requests.append(body['model'])
        translation = body['messages'][0]['content'].startswith('Translate every string')
        content = ['Translated'] if translation else {'title': 'Handled', 'overview': 'Profile policy worked.'}
        return httpx.Response(200, json={'choices': [{'finish_reason': 'stop', 'message': {'content': json.dumps(content)}}]})

    def client(*, key='', timeout=10):
        return httpx.Client(transport=httpx.MockTransport(respond), timeout=timeout,
                            headers=local_provider_http.auth_headers(key))

    monkeypatch.setattr(local_provider_http, 'client', client)
    for expected in ('loaded-text', 'explicit-model'):
        if expected == 'explicit-model':
            status, saved = phone_request(cfg, '/save', payload={
                'revision': 2, 'profile': {**registry.read()['profiles'][-1], 'settings': {
                    'base_url': 'http://127.0.0.1:10373/v1', 'model': expected, 'model_source': 'profile'}},
            })
            assert status == 200 and saved['effective']['summary']['settings'].get('model') is None
            assert phone_request(cfg, '/activate', payload={'revision': 3, 'stage': 'summary', 'id': profile_id})[0] == 200
        else:
            report = local_provider_health.collect(cfg)
            local_provider_health.write(cfg, report)
            assert registry.summary_choices()[1][0]['settings']['model'] == expected
            report['stages']['summary']['configuration_revision'] += 1
            local_provider_health.write(cfg, report)
            assert chat_provider(registry)['provider'] is None
            local_provider_health.write(cfg, local_provider_health.collect(cfg))

        snapshot = registry.pipeline()['summary']
        key = registry.key(snapshot)
        assert chat_provider(registry)['provider']['model'] == expected
        generated = local_pipeline.summarize_text(
            {**snapshot, 'template': {'name': 'Saved template', 'prompt': 'Summarize.'}},
            key, 'Fixture.', cfg.repo_root, lambda *_: None, include_model=True)
        assert generated['title'] == 'Handled'
        assert generated['model'] == expected
        assert generated['template_name'] == 'Saved template'
        assert local_live_translation.request_translations(registry.snapshot('translation')['settings'], key, 'ru', ['Fixture.']) == ['Translated']
        assert requests[-2:] == [expected, expected]


def test_summary_reasoning_option_is_validated(cfg):
    from dev_harness.local_providers import validate_profile, SettingsError
    profile = summary()
    assert 'reasoning' not in validate_profile(profile)['settings']
    profile['settings']['reasoning'] = 'off'
    assert validate_profile(profile)['settings']['reasoning'] == 'off'
    profile['settings']['reasoning'] = 'sometimes'
    with pytest.raises(SettingsError):
        validate_profile(profile)


def translation(name='Synthetic translator', base='https://llm.example/v1'):
    return {'name': name, 'stage': 'translation', 'kind': 'openai-compatible',
            'settings': {'base_url': base, 'model': 'qwen3', 'reasoning': 'off'}}


def test_translation_stage_uses_summary_shape_and_stays_out_of_pipeline(cfg):
    from dev_harness.local_providers import validate_profile, SettingsError
    validated = validate_profile(translation())
    assert validated['settings'] == {'base_url': 'https://llm.example/v1', 'model': 'qwen3', 'reasoning': 'off'}
    with pytest.raises(SettingsError):
        validate_profile({**translation(), 'settings': {'base_url': 'https://llm.example/v1', 'model': 'x', 'language': 'en'}})
    registry = Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': translation(), 'api_key': 'translation-test-key'})
    profile = saved['profiles'][-1]
    registry.activate({'revision': 1, 'stage': 'translation', 'id': profile['id']},
                      prepare=lambda _, publish: publish())
    assert registry.snapshot('translation')['name'] == 'Synthetic translator'
    assert registry.key(registry.snapshot('translation')) == 'translation-test-key'
    assert 'translation' not in registry.pipeline()
    assert registry.read()['active']['translation'] == profile['id']


def test_memory_proposals_are_bound_to_confirmed_provider_and_only_send_evidence(cfg, monkeypatch):
    from dev_harness import local_recording_chat
    registry = Registry(cfg)
    state = registry.save({'revision': 0, 'profile': summary(), 'api_key': 'fixture-memory-key'})
    registry.activate({'revision': 1, 'stage': 'summary', 'id': state['profiles'][-1]['id']},
                      prepare=lambda _, publish: publish())
    status, data = phone_request(cfg, '/memory-proposals', method='GET')
    assert status == 200
    assert http_request(cfg, '/api/processing/memory-proposals', method='GET')[0] == 403
    calls = []
    def complete(_registry, profile, payload):
        assert registry.key(profile) == 'fixture-memory-key'
        calls.append(json.loads(payload['messages'][-1]['content']))
        return {'proposals': [{'content': 'Aurora uses SQLite.', 'source': 1, 'quote': 'Aurora uses SQLite'}]}
    monkeypatch.setattr(local_recording_chat, '_complete', complete)
    request = {'binding': '0' * 64, 'sources': ['Project Aurora uses SQLite.']}
    assert phone_request(cfg, '/memory-proposals', payload=request)[0] == 409
    assert calls == []
    request['binding'] = data['provider']['binding']
    assert phone_request(cfg, '/memory-proposals', payload=request)[0] == 200
    assert calls == [[{'source': 1, 'text': 'Project Aurora uses SQLite.'}]]
    assert phone_request(cfg, '/memory-proposals', payload={**request, 'sources': ['x' * 1201]})[0] == 400
    assert len(calls) == 1


def test_voice_bridge_checks_pairing_provider_binding_and_limits(cfg, monkeypatch):
    import hashlib
    import hmac
    import wave
    from dev_harness import local_voice_inference as voice

    key = b'x' * 32
    (cfg.layout.state_root / 'pairing.json').write_text(json.dumps({'key_sha256': key.hex()}))
    assert not voice.bridge_authorized(cfg, None)
    assert voice.bridge_authorized(cfg, hmac.digest(key, b'omi-local/voice-inference/v1', 'sha256').hex())
    wav = io.BytesIO()
    with wave.open(wav, 'wb') as f:
        f.setparams((1, 2, 16000, 0, 'NONE', ''))
        f.writeframes(bytes(32000))
    provider = {'id': 'id1', 'kind': 'mycelia', 'settings': {'base_url': 'http://127.0.0.1:8085'}}
    registry = SimpleNamespace(snapshot=lambda stage: provider, key=lambda p: '')
    calls = []
    report = {'embeddingSpaceId': 'f'*64,
              'segments': [{'speaker': 'A', 'embedding': [1.] + [0.] * 255, 'start': 0, 'end': 1,
                            'person_id': 'untrusted'}]}
    def fake_call(*args, **kwargs):
        calls.append(args[1])
        return report

    monkeypatch.setattr(voice.transport, 'post_json', fake_call)
    analyzed = voice.infer(registry, wav.getvalue(), None)
    route = hashlib.sha256(b'id1\nhttp://127.0.0.1:8085').hexdigest()
    assert analyzed['space'] == route + '.' + 'f'*64
    assert 'person_id' not in analyzed['turns'][0]
    with pytest.raises(SettingsError, match='different provider'):
        voice.infer(registry, wav.getvalue(), {'wrong'})
    assert len(calls) == 1
    report['segments'][0]['embedding'] = [float('nan')]*256
    with pytest.raises(SettingsError, match='incompatible'):
        voice.infer(registry, wav.getvalue(), {route})
