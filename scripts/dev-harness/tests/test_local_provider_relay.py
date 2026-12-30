import asyncio
import fcntl
from contextlib import suppress
import copy
import json
from pathlib import Path
import sys
from types import SimpleNamespace
import wave

import pytest
import httpx
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from dev_harness import local_provider_relay as relay
from dev_harness import local_stt_services as services


@pytest.fixture
def anyio_backend():
    return 'asyncio'


@pytest.fixture
def cfg(tmp_path):
    return SimpleNamespace(repo_root=tmp_path, backend_port=20000, backend_url='http://127.0.0.1:20000',
                           provider_mode='offline', local_transport='ngrok',
                           layout=SimpleNamespace(state_root=tmp_path))


def profile(url='wss://speech.example/asr', **settings):
    return {'id': 'synthetic-live', 'name': 'Synthetic', 'stage': 'live', 'kind': 'external',
            'settings': {'url': url, **settings}, 'credential_ref': 'synthetic-key-ref'}


class Registry:
    def __init__(self, snapshot, translation=None):
        self.value = snapshot
        self.translation = translation
        self.lookups = []

    def snapshot(self, stage):
        assert stage in {'live', 'translation'}
        return copy.deepcopy(self.value if stage == 'live' else self.translation)

    def key(self, snapshot):
        self.lookups.append(snapshot['credential_ref'])
        return 'synthetic-bearer' if snapshot['stage'] == 'live' else 'synthetic-translation-key'


class Provider:
    def __init__(self, *, broken=False):
        self.incoming = asyncio.Queue()
        self.sent = []
        self.broken = broken

    async def __aenter__(self):
        return self

    async def __aexit__(self, *_):
        pass

    async def recv(self):
        return json.dumps({'type': 'config', 'useAudioWorklet': not self.broken, 'diarization': True})

    async def send(self, pcm):
        self.sent.append(pcm)
        if pcm:
            self.incoming.put_nowait(json.dumps({'lines': [{'text': 'initial', 'start': 0, 'end': .1}],
                                                 'buffer_transcription': 'draft'}))
        else:
            self.incoming.put_nowait(json.dumps({'lines': [], 'buffer_transcription': 'corrected',
                                                 'diarization_status': 'degraded'}))
            self.incoming.put_nowait(json.dumps({'type': 'ready_to_stop'}))

    def __aiter__(self):
        return self

    async def __anext__(self):
        return await self.incoming.get()


@pytest.mark.parametrize('closes_first', [False, True])
def test_relay_preserves_live_session_limit(cfg, closes_first):
    from websockets.exceptions import ConnectionClosedError
    from websockets.frames import Close

    class BusyProvider(Provider):
        async def recv(self):
            if closes_first:
                raise ConnectionClosedError(Close(4409, 'private fixture detail'), None)
            return json.dumps({'type': 'error', 'error': 'live session busy'})

    provider = BusyProvider()
    app = relay.create_app(cfg, registry=Registry(profile()), connector=lambda endpoint, key: provider)
    with TestClient(app, client=('127.0.0.1', 1234)) as client, client.websocket_connect('/asr') as socket:
        with pytest.raises(WebSocketDisconnect) as caught:
            socket.receive_json()
        assert caught.value.code == 4409
        assert not caught.value.reason
        assert not provider.sent


def test_real_asgi_relay_pins_key_preserves_corrections_and_drains(cfg):
    registry = Registry(profile())
    connections = []
    def connect(endpoint, *, key):
        provider = Provider()
        connections.append((endpoint, key, provider))
        return provider
    async def health_probe(*a, **kw):
        return {'state': 'ready'}
    with TestClient(relay.create_app(cfg, registry=registry, connector=connect, health_probe=health_probe), client=('127.0.0.1', 1234)) as client:
        with client.websocket_connect('/asr') as socket:
            assert socket.receive_json()['useAudioWorklet'] is True
            health = client.get('/health').json()
            assert health['active_sessions'] == 1
            assert health['diarization'] == {'state': 'ready'}
            with pytest.raises(relay.RelayError, match='Stop recording'):
                with relay.session_gate(cfg, exclusive=True):
                    pass
            registry.value = profile('wss://next.example/asr')
            registry.value['credential_ref'] = 'changed-ref'
            socket.send_bytes(b'\x01\x00' * 100)
            assert socket.receive_json()['lines'][0]['text'] == 'initial'
            socket.send_bytes(b'')
            corrected = socket.receive_json()
            assert corrected == {'lines': [], 'buffer_transcription': 'corrected', 'diarization_status': 'degraded'}
            assert socket.receive_json() == {'type': 'ready_to_stop'}
        assert connections[0][:2] == ('wss://speech.example/asr', 'synthetic-bearer')
        assert registry.lookups == ['synthetic-key-ref', 'synthetic-key-ref']
        assert connections[0][2].sent == [b'\x01\x00' * 100, b'']
        with client.websocket_connect('/asr') as socket:
            socket.receive_json()
            socket.send_bytes(b'')
            socket.receive_json()
            socket.receive_json()
        assert connections[1][0] == 'wss://next.example/asr'
        assert registry.lookups == ['synthetic-key-ref', 'synthetic-key-ref', 'changed-ref']


@pytest.mark.parametrize('enable_after_text', [False, True])
@pytest.mark.parametrize('other_language', [None, 'ru'])
def test_translation_control_frame_stays_local_and_annotates_snapshots(cfg, monkeypatch, enable_after_text,
                                                                     other_language):
    from dev_harness import local_live_translation as translation
    requests = []
    def fake_request(settings, key, language, texts, *, other_language=None):
        requests.append((settings['model'], key, language, list(texts), other_language))
        if other_language:
            return [{'source_lang': language, 'lang': other_language, 'text': f'{other_language}:{text}'}
                    for text in texts]
        return [f'{language}:{text}' for text in texts]
    monkeypatch.setattr(translation, 'request_translations', fake_request)
    card = {'id': 'synthetic-translation', 'name': 'LLM', 'stage': 'translation', 'kind': 'openai-compatible',
            'settings': {'base_url': 'https://llm.example/v1', 'model': 'qwen3'}, 'credential_ref': 'translation-ref'}
    registry = Registry(profile(), card)
    providers = []
    control = {'type': 'translation', 'language': 'en', 'revision': 1}
    if other_language:
        control['other_language'] = other_language
    def connect(endpoint, *, key):
        provider = Provider()
        providers.append(provider)
        return provider
    with TestClient(relay.create_app(cfg, registry=registry, connector=connect), client=('127.0.0.1', 1234)) as client:
        with client.websocket_connect('/asr') as socket:
            socket.receive_json()
            if not enable_after_text:
                socket.send_text(json.dumps(control))
            socket.send_bytes(b'\x01\x00' * 100)
            first = socket.receive_json()
            if enable_after_text:
                assert first['lines'] == [{'text': 'initial', 'start': 0, 'end': .1}]
                socket.send_text(json.dumps(control))
                first = socket.receive_json()  # No further audio/snapshot required.
            assert first['lines'][0]['text'] == 'initial' and first['lines'][0]['translations'] == []
            assert first['translation_revision'] == 1
            assert socket.receive_json() == {'type': 'translation_status', 'status': 'ready', 'revision': 1}
            translated = socket.receive_json()
            destination = other_language or 'en'
            assert translated['lines'][0]['translations'] == [{'lang': destination, 'text': f'{destination}:initial'}]
            assert translated['buffer_transcription'] == 'draft'
            socket.send_text(json.dumps({'type': 'translation', 'language': '', 'revision': 2}))
            changed = socket.receive_json()
            assert changed['lines'] == [{'text': 'initial', 'start': 0, 'end': .1}]
            assert changed['translation_revision'] == 2
            socket.send_bytes(b'')
            assert socket.receive_json()['buffer_transcription'] == 'corrected'
            assert socket.receive_json() == {'type': 'ready_to_stop'}
    assert providers[0].sent == [b'\x01\x00' * 100, b'']
    assert requests == [('qwen3', 'synthetic-translation-key', 'en', ['initial'], other_language)]
    assert registry.lookups == ['synthetic-key-ref', 'translation-ref']


def test_translation_request_without_card_reports_unconfigured(cfg):
    registry = Registry(profile())
    with TestClient(relay.create_app(cfg, registry=registry, connector=lambda *a, **k: Provider()),
                    client=('127.0.0.1', 1234)) as client:
        with client.websocket_connect('/asr') as socket:
            socket.receive_json()
            socket.send_text(json.dumps({'type': 'translation', 'language': 'en'}))
            socket.send_bytes(b'\x01\x00' * 100)
            messages = [socket.receive_json(), socket.receive_json()]
            assert {'type': 'translation_status', 'status': 'unconfigured'} in messages
            assert any(message.get('lines') == [{'text': 'initial', 'start': 0, 'end': .1}] for message in messages)
            socket.send_bytes(b'')
            socket.receive_json()
            assert socket.receive_json() == {'type': 'ready_to_stop'}
    assert registry.lookups == ['synthetic-key-ref']


def test_unknown_text_frame_still_fails_session(cfg):
    with TestClient(relay.create_app(cfg, registry=Registry(profile()), connector=lambda *a, **k: Provider()),
                    client=('127.0.0.1', 1234)) as client:
        with client.websocket_connect('/asr') as socket:
            socket.receive_json()
            socket.send_text('{"type": "other"}')
            # The provider is still drained before the session reports failure.
            messages = []
            with suppress(WebSocketDisconnect):
                while len(messages) < 4:
                    messages.append(socket.receive_json())
            assert {'type': 'error', 'code': 'live_provider_failed'} in messages


def test_disabled_handshake_never_resolves_key_or_opens_upstream(cfg):
    registry = Registry(None)
    with TestClient(relay.create_app(cfg, registry=registry, connector=lambda *_a, **_k: pytest.fail('no provider')),
                    client=('127.0.0.1', 1234)) as client:
        assert client.get('/health').json()['enabled'] is False
        with client.websocket_connect('/asr') as socket:
            assert socket.receive_json() == {'type': 'config', 'useAudioWorklet': True,
                                              'enabled': False, 'diarization': False}
    assert registry.lookups == []


def test_gate_prevents_handshake_during_switch(cfg):
    with TestClient(relay.create_app(cfg, registry=Registry(profile()), connector=lambda *_a, **_k: pytest.fail('gated')),
                    client=('127.0.0.1', 1234)) as client:
        with relay.session_gate(cfg, exclusive=True):
            with client.websocket_connect('/asr') as socket:
                assert socket.receive_json() == {'type': 'error', 'code': 'live_provider_failed'}


@pytest.mark.parametrize('headers', [{'Origin': 'https://evil.example'}, {'X-Forwarded-For': '127.0.0.1'}])
def test_browser_or_forwarded_socket_is_rejected(cfg, headers):
    from starlette.websockets import WebSocketDisconnect
    with TestClient(relay.create_app(cfg, registry=Registry(None)), client=('127.0.0.1', 1234)) as client:
        with pytest.raises(WebSocketDisconnect):
            with client.websocket_connect('/asr', headers=headers):
                pass


@pytest.mark.anyio
async def test_disconnect_still_drains_provider_without_delivering(cfg):
    provider = Provider()
    downstream = SimpleNamespace(receive=lambda: asyncio.sleep(0, result={'type': 'websocket.disconnect'}),
                                 send_text=lambda raw: asyncio.sleep(0))
    await relay.relay_session(downstream, profile(), cfg, connector=lambda *a, **k: provider)
    assert provider.sent == [b'']


@pytest.mark.anyio
async def test_quiet_capture_socket_remains_open_until_audio_returns_or_eof(cfg, monkeypatch):
    wait_for = asyncio.wait_for
    provider = Provider()
    prompt = asyncio.Event()
    allow_audio = asyncio.Event()
    frames = asyncio.Queue()
    audio = b'\x01\x00' * 100
    frames.put_nowait({'type': 'websocket.receive', 'bytes': audio})
    frames.put_nowait({'type': 'websocket.receive', 'bytes': b''})

    async def receive():
        prompt.set()
        await allow_audio.wait()
        return await frames.get()

    async def advance_capture_timeout(future, timeout):
        # Exercise the old 60-second relay deadline without changing EOF drain.
        if getattr(future, 'cr_code', None) is receive.__code__ and timeout == 60:
            timeout = 0
        return await wait_for(future, timeout)

    monkeypatch.setattr(asyncio, 'wait_for', advance_capture_timeout)

    async def send(_raw):
        pass

    downstream = SimpleNamespace(receive=receive, send_text=send)
    session = asyncio.create_task(relay.relay_session(downstream, profile(), cfg, connector=lambda *a, **k: provider))
    try:
        await wait_for(prompt.wait(), 1)
        assert provider.sent == [] and not session.done()
        allow_audio.set()
        await wait_for(session, 1)
    finally:
        if not session.done():
            session.cancel()
            with suppress(asyncio.CancelledError):
                await session
    assert provider.sent == [audio, b'']


@pytest.mark.anyio
async def test_probe_checks_pcm_contract_and_zero_audio_eof(cfg):
    provider = Provider()
    assert (await relay.probe(profile(), cfg, connector=lambda *a, **k: provider))['ready']
    assert provider.sent == [b'']
    with pytest.raises(relay.RelayError, match='protocol'):
        await relay.probe(profile(), cfg, connector=lambda *a, **k: Provider(broken=True))


@pytest.mark.anyio
async def test_missing_eof_is_bounded_and_redirects_never_forward_credentials(cfg, monkeypatch):
    provider = Provider()
    async def send(pcm):
        provider.sent.append(pcm)
    provider.send = send
    monkeypatch.setattr(relay, 'DRAIN_SECONDS', .02)
    downstream = SimpleNamespace(receive=lambda: asyncio.sleep(0, result={'type': 'websocket.receive', 'bytes': b''}),
                                 send_text=lambda raw: asyncio.sleep(0))
    with pytest.raises(TimeoutError):
        await relay.relay_session(downstream, profile(), cfg, connector=lambda *a, **k: provider)
    assert provider.sent == [b'']
    pending = relay.connect('wss://speech.example/asr', key='synthetic-secret')
    with pytest.raises(relay.RelayError, match='redirect'):
        pending.handle_redirect('wss://other.example/asr')


def test_diarization_hop_has_no_cloud_key_and_raw_hop_does(cfg):
    selected = profile(diarization={'enabled': True, 'port': 18091})
    assert relay.upstream(selected, cfg) == ('ws://127.0.0.1:18091/asr', False)
    assert relay.upstream(selected, cfg, raw=True) == ('wss://speech.example/asr', True)
    with pytest.raises(ValueError, match='relay'):
        relay.upstream(profile(relay.url(cfg)), cfg)


def test_activation_rechecks_idle_and_publishes_under_exclusive_gate(cfg, monkeypatch):
    from dev_harness import cli
    from dev_harness.local_providers import Registry as RealRegistry
    events = []
    monkeypatch.setattr(services, '_capture_status', lambda cfg: events.append('idle') or {
        'live_transcript': {'configurable': True, 'state': 'unavailable'}})
    monkeypatch.setattr(services, '_legacy_drain_idle', lambda *a: None)
    monkeypatch.setattr(services, 'live_settings', lambda cfg: {})
    monkeypatch.setattr(services, 'start_configured', lambda *a, **k: events.append('prepare'))
    monkeypatch.setattr(services, 'start_provider_relay', lambda *a: events.append('relay'))
    async def probe(*a, **k):
        events.append('probe')
    monkeypatch.setattr(relay, 'probe', probe)
    monkeypatch.setattr(RealRegistry, 'key', lambda *a: 'synthetic')
    monkeypatch.setattr(cli, '_stop_single_service', lambda *a: pytest.fail('already attached'))
    def publish():
        with pytest.raises(relay.RelayError):
            with relay.session_gate(cfg):
                pass
        events.append('publish')
    services.activate(cfg, profile(), publish=publish)
    assert events == ['idle', 'relay', 'prepare', 'probe', 'idle', 'publish']


def test_new_stream_uses_current_provider_while_a_different_live_endpoint_is_probed(cfg, monkeypatch):
    from dev_harness.local_providers import Registry as RealRegistry

    monkeypatch.setattr(services, '_capture_status', lambda _: {'live_transcript': {'configurable': True}})
    monkeypatch.setattr(services, 'start_provider_relay', lambda _: None)
    monkeypatch.setattr(services, 'start_configured', lambda *a, **kw: None)
    monkeypatch.setattr(services, 'live_settings', lambda _: services.snapshot_settings(profile()))
    monkeypatch.setattr(RealRegistry, 'key', lambda *a: '')
    worker = Provider()
    connected = []

    def connect(endpoint, *, key):
        connected.append(endpoint)
        return worker

    app = relay.create_app(cfg, registry=Registry(profile()), connector=connect)
    with TestClient(app, client=('127.0.0.1', 1234)) as client:
        with (cfg.layout.state_root / 'provider-capture.lock').open('a') as capture:
            async def probe(*a, **kw):
                # Paired registration starts after the initial idle check.
                fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
                with client.websocket_connect('/asr') as stream:
                    assert stream.receive_json()['useAudioWorklet']
                    stream.send_bytes(b'\x01\x00' * 100)
                    assert stream.receive_json()['lines'][0]['text'] == 'initial'
                    stream.send_bytes(b'')
                    stream.receive_json()
                    assert stream.receive_json()['type'] == 'ready_to_stop'

            monkeypatch.setattr(relay, 'probe', probe)
            with pytest.raises(ValueError, match='Stop recording'):
                services.activate(cfg, profile('wss://new.example/asr'), publish=lambda: pytest.fail('active capture'))
    assert connected == ['wss://speech.example/asr']


def test_failed_first_activation_keeps_existing_proxy_untouched(cfg, monkeypatch):
    from dev_harness.local_providers import Registry as RealRegistry
    previous = {'provider': 'external', 'url': 'ws://127.0.0.1:18090/asr',
                'diarization': {'enabled': True, 'port': 18091, 'python': '/synthetic/python'}}
    events = []
    monkeypatch.setattr(services, '_capture_status', lambda cfg: {'live_transcript': {}})
    monkeypatch.setattr(services, '_legacy_drain_idle', lambda *a: None)
    monkeypatch.setattr(services, 'live_settings', lambda cfg: previous)
    monkeypatch.setattr(services, 'start_provider_relay', lambda *a: events.append('relay'))
    def start(*args, **kwargs):
        assert 'relay' in events
        events.append(kwargs['live_override'])
    monkeypatch.setattr(services, 'start_configured', start)
    monkeypatch.setattr(RealRegistry, 'key', lambda *a: '')
    async def fail(*args, **kwargs):
        raise relay.RelayError('Unsupported protocol')
    monkeypatch.setattr(relay, 'probe', fail)
    with pytest.raises(relay.RelayError, match='Unsupported protocol'):
        services.activate(cfg, profile(), publish=lambda: pytest.fail('candidate failed'))
    assert events == ['relay', services.snapshot_settings(profile())]  # No replacement before the check.
    monkeypatch.setattr(services, 'start_provider_relay', lambda *a: (_ for _ in ()).throw(services.ServiceError('relay failed')))
    events.clear()
    with pytest.raises(services.ServiceError, match='relay failed'):
        services.activate(cfg, profile(), publish=lambda: pytest.fail('relay failed'))
    assert events == []  # Original direct proxy is untouched if the new hop failed.


def test_first_nonlive_save_preserves_live_and_bootstraps_relay_before_proxy(cfg, monkeypatch):
    from dev_harness import cli, config
    from dev_harness.local_providers import Registry as RealRegistry
    cfg.layout.services_dir = cfg.repo_root / 'services'
    python = cfg.repo_root / 'synthetic-python'
    python.write_text('synthetic')
    legacy = {'enabled': True, 'provider': 'external', 'url': 'ws://127.0.0.1:18090/asr',
              'diarization': {'enabled': True, 'port': 18091, 'python': str(python)}}
    path = cfg.layout.state_root / 'live-stt.json'
    path.write_text(json.dumps(legacy))
    original = path.read_bytes()
    registry = RealRegistry(cfg)
    saved = registry.save({'revision': 0, 'profile': {
        'name': 'Synthetic summary', 'stage': 'summary', 'kind': 'openai-compatible',
        'settings': {'base_url': 'https://llm.example/v1', 'model': 'synthetic'}}})
    assert saved['active']['live'] == 'current-live' and path.read_bytes() == original
    assert registry.snapshot('live')['settings']['diarization'] == legacy['diarization']
    starts = []
    monkeypatch.setattr(services, 'start_provider_relay', lambda cfg: starts.append(('relay', [])))
    monkeypatch.setattr(config, 'child_env_for', lambda cfg: {})
    monkeypatch.setattr(cli, '_service_record', lambda *a: None)
    monkeypatch.setattr(cli, '_start_process', lambda cfg, name, command, **kwargs: starts.append((name, command)))
    monkeypatch.setattr(services, 'health', lambda *a: (True, 'synthetic ready'))
    services.start_configured(cfg)
    assert [name for name, _ in starts] == ['relay', 'live-diarization']
    command = starts[1][1]
    assert command[command.index('--upstream') + 1] == 'ws://127.0.0.1:20004/upstream'


def test_activation_does_not_publish_when_capture_resumes(cfg, monkeypatch):
    events = []
    checks = iter([{'live_transcript': {'configurable': True}}, None])
    def status(cfg):
        result = next(checks)
        if result is None:
            raise services.ServiceError('Stop the current recording')
        return result
    monkeypatch.setattr(services, '_capture_status', status)
    monkeypatch.setattr(services, '_legacy_drain_idle', lambda *a: None)
    monkeypatch.setattr(services, 'live_settings', lambda cfg: {})
    monkeypatch.setattr(services, 'start_configured', lambda *a, **k: events.append(k['live_override']))
    monkeypatch.setattr(services, 'start_provider_relay', lambda *a: None)
    with pytest.raises(services.ServiceError, match='Stop the current recording'):
        services.activate(cfg, None, publish=lambda: pytest.fail('capture resumed'))
    assert not events  # Off cannot restart a worker in the newly admitted recording.


@pytest.mark.parametrize('diarization', [False, True])
def test_legacy_recheck_accepts_only_verified_owned_port_relocation(cfg, monkeypatch, diarization):
    from dev_harness import cli
    old_port = 18091 if diarization else 18090
    legacy = {'enabled': True, 'provider': 'whisperlivekit', 'url': 'ws://127.0.0.1:18090/asr'}
    if diarization:
        legacy['diarization'] = {'enabled': True, 'port': old_port, 'python': '/synthetic/python'}
    (cfg.layout.state_root / 'live-stt.json').write_text(json.dumps(legacy))
    record = {'pid': 11, 'port': old_port}
    monkeypatch.setattr(cli, '_service_record', lambda *a: record)
    calls = []
    def respond(request):
        calls.append(request)
        if len(calls) > 1:
            raise httpx.ConnectError('previous listener has closed')
        return httpx.Response(200, json={'ready': True, 'active': False})
    factory = httpx.Client
    monkeypatch.setattr(services.httpx, 'Client', lambda **kwargs: factory(transport=httpx.MockTransport(respond), **kwargs))
    witness = services._legacy_drain_idle(cfg, {})
    record = {'pid': 12, 'port': 19091}
    assert services._legacy_drain_idle(cfg, {}, witness) == witness
    assert len(calls) == 1
    # An unowned/unchanged old endpoint still needs a fresh drain check.
    record = {'pid': 11, 'port': old_port}
    with pytest.raises(services.ServiceError, match='previous live preview'):
        services._legacy_drain_idle(cfg, {}, witness)
    assert len(calls) == 2


def test_first_off_can_attach_to_loopback_before_a_registry_exists(monkeypatch, tmp_path):
    from dev_harness import cli, config

    cfg = config.load_config(tmp_path, {
        'PROVIDER_MODE': 'offline', 'OMI_LOCAL_TRANSPORT': 'ngrok',
        'OMI_DEV_BIND_HOST': '127.0.0.1', 'OMI_LOCAL_INSTANCE': 'ngrok',
        'OMI_HARNESS_PORT_OFFSET': '12000',
    }, create_layout=True)
    (cfg.layout.state_root / 'live-stt.json').write_text('{"enabled": false}')
    launches = []

    def capture(_cfg, name, _command, *, env, **kwargs):
        launches.append((name, env.get('OMI_LOCAL_LIVE_PREVIEW_URL'), env.get('OMI_LOCAL_LIVE_PROVIDER_RELAY')))

    monkeypatch.setattr(cli, '_start_process', capture)
    cli._start_app_services(cfg)
    cli._start_app_services(cfg, attach_live_relay=True)
    assert launches == [('backend', '', None), ('backend', relay.url(cfg), '1')]
    assert not services.registry_exists(cfg)


def test_failed_backend_attachment_never_publishes_a_provisional_selection(cfg, monkeypatch):
    from dev_harness import cli
    events = []
    monkeypatch.setattr(services, '_capture_status', lambda cfg: {'live_transcript': {}})
    monkeypatch.setattr(services, '_legacy_drain_idle', lambda *a: None)
    monkeypatch.setattr(services, 'live_settings', lambda cfg: {})
    monkeypatch.setattr(services, 'start_configured', lambda *a, **k: None)
    monkeypatch.setattr(services, 'start_provider_relay', lambda *a: None)
    monkeypatch.setattr(cli, '_service_record', lambda *a: {'pid': 123})
    monkeypatch.setattr(cli, '_stop_single_service', lambda *a: None)
    def fail_start(_cfg, *, attach_live_relay):
        assert attach_live_relay
        with pytest.raises(relay.RelayError):
            with relay.session_gate(cfg):
                pass
        events.append('start')
        raise RuntimeError('private details')

    monkeypatch.setattr(cli, '_start_app_services', fail_start)
    with pytest.raises(services.ActivationIndeterminate, match='indeterminate') as error:
        services.activate(cfg, None, publish=lambda: events.append('publish'), rollback=lambda: events.append('rollback'))
    assert events == ['start'] and 'private' not in str(error.value)


@pytest.mark.parametrize('failed_rollback', [False, True])
def test_in_place_proxy_switch_restores_worker_and_selection_under_both_gates(cfg, monkeypatch, failed_rollback):
    from dev_harness.local_providers import Registry as RealRegistry

    previous = profile(diarization={'enabled': True, 'port': 18091, 'python': '/synthetic/python'})
    candidate = profile('wss://other.example/asr', diarization={**previous['settings']['diarization'], 'port': 18092})
    monkeypatch.setattr(services, 'live_settings', lambda _: services.snapshot_settings(previous))
    monkeypatch.setattr(services, '_capture_status', lambda _: {'live_transcript': {'configurable': True}})
    monkeypatch.setattr(RealRegistry, 'key', lambda *a: '')
    events = []
    with (cfg.layout.state_root / 'provider-capture.lock').open('a') as capture:
        def guarded(event):
            with pytest.raises(BlockingIOError):
                fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
            with pytest.raises(relay.RelayError):
                with relay.session_gate(cfg):
                    pass
            events.append(event)

        async def probe(*args, **kwargs):
            with relay.session_gate(cfg):
                events.append('probe')

        def publish():
            guarded('publish')
            raise OSError('write failed')

        def rollback():
            guarded('rollback')
            if failed_rollback:
                raise OSError('private restore failure')

        def start(*args, **kwargs):
            if kwargs.get('start_proxy', True):
                guarded(kwargs['live_override']['url'])

        monkeypatch.setattr(relay, 'probe', probe)
        monkeypatch.setattr(services, 'start_configured', start)
        error = services.ActivationIndeterminate if failed_rollback else OSError
        with pytest.raises(error, match='indeterminate' if failed_rollback else 'write failed') as result:
            services.activate(cfg, candidate, publish=publish, rollback=rollback)
        assert 'private' not in str(result.value)
        assert events == ['probe', candidate['settings']['url'], 'publish', 'rollback', previous['settings']['url']]
        fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)


@pytest.fixture
def managed(cfg, monkeypatch):
    """Use real startup commands, replacing only the process and network boundaries."""
    from dev_harness import cli, config, safety

    cfg.layout.services_dir = cfg.repo_root / 'services'
    cfg.layout.process_manifest = cfg.repo_root / 'processes.json'
    python = cfg.repo_root / 'python'
    python.touch()
    target = {'stage': 'live', 'kind': 'whisperlivekit', 'name': 'Managed',
              'settings': {'url': 'ws://127.0.0.1:18090/asr', 'python': str(python),
                           'model_dir': str(cfg.repo_root)}}
    records, events = {}, []

    def start(_cfg, name, command, *, port, **kwargs):
        if any(service != name and record['port'] == port for service, record in records.items()):
            raise RuntimeError('port is already in use by another worker')
        events.append(('start', name, port))
        records[name] = {'service': name, 'port': port, 'pid': len(events) + 100, 'command': command}

    def stop(_cfg, record):
        events.append(('stop', record['service'], record['port']))
        assert records.pop(record['service']) == record

    monkeypatch.setattr(config, 'child_env_for', lambda _: {})
    monkeypatch.setattr(cli, '_service_record', lambda _, name: records.get(name))
    monkeypatch.setattr(cli, '_start_process', start)
    monkeypatch.setattr(cli, '_stop_single_service', stop)
    monkeypatch.setattr(safety, 'validate_owned_pid', lambda pid, *, service, **kw: records[service])
    monkeypatch.setattr(services, 'health', lambda *a: (True, 'ready'))
    monkeypatch.setattr(services, '_capture_status', lambda _: {'live_transcript': {'configurable': True}})
    return SimpleNamespace(target=target, records=records, events=events)


@pytest.mark.parametrize('failure', [None, 'startup', 'commit', 'return'])
def test_proxy_can_take_previous_worker_port_and_return_it_on_failure(cfg, managed, monkeypatch, failure):
    from dev_harness import cli, local_providers

    original = services.snapshot_settings(managed.target)
    services.start_configured(cfg, live_override=original, start_relay=False)
    (cfg.layout.state_root / 'live-stt.json').write_text(json.dumps(original))
    worker = managed.records['live-stt']
    managed.target['settings'].update(url='ws://127.0.0.1:18095/asr', diarization={
        'enabled': True, 'port': worker['port'], 'python': original['python']})
    registry = local_providers.Registry(cfg)
    saved = registry.save({'revision': 0, 'profile': managed.target})
    body = {'revision': 1, 'stage': 'live', 'id': saved['profiles'][-1]['id']}
    start = cli._start_process

    def checked_start(*args, **kwargs):
        start(*args, **kwargs)
        with pytest.raises(relay.RelayError):
            with relay.session_gate(cfg):
                pass
        with (cfg.layout.state_root / 'provider-capture.lock').open('a') as capture:
            with pytest.raises(BlockingIOError):
                fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
        if failure == 'startup' and args[1] == 'live-diarization':
            raise services.ServiceError('startup failed')

    async def probe(*args, **kwargs):
        assert managed.records['live-stt']['port'] == (18090 if returning else 18095)
        assert 'live-diarization' not in managed.records

    def fail_commit(*args):
        if not returning:
            assert managed.records['live-diarization']['port'] == 18090
        raise OSError('commit failed')

    returning = False
    monkeypatch.setattr(relay, 'probe', probe)
    monkeypatch.setattr(cli, '_start_process', checked_start)
    if failure == 'commit':
        monkeypatch.setattr(local_providers, 'atomic_json', fail_commit)
    if failure in {'startup', 'commit'}:
        with pytest.raises((services.ServiceError, OSError), match=failure + ' failed'):
            registry.activate(body)
        assert registry.read() == saved
        assert managed.records['live-stt']['command'] == worker['command']
        assert 'live-diarization' not in managed.records
    else:
        switched = registry.activate(body)
        assert managed.records['live-stt']['port'] == 18095
        assert managed.records['live-diarization']['port'] == 18090
        assert registry.snapshot('live')['id'] == body['id']
        returning = True
        restore = {'revision': 2, 'stage': 'live', 'id': saved['active']['live']}
        if failure == 'return':
            monkeypatch.setattr(local_providers, 'atomic_json', fail_commit)
            with pytest.raises(OSError, match='commit failed'):
                registry.activate(restore)
            assert registry.read() == switched
            assert managed.records['live-stt']['port'] == 18095
            assert managed.records['live-diarization']['port'] == 18090
        else:
            registry.activate(restore)
            assert managed.records['live-stt']['command'] == worker['command']
            assert 'live-diarization' not in managed.records


@pytest.mark.parametrize('host', ['127.0.0.1', 'localhost', 'other.example'])
def test_external_profile_cannot_route_its_relay_back_to_its_speaker_proxy(cfg, managed, monkeypatch, host):
    from dev_harness.local_providers import Registry as RealRegistry

    proxy = {'enabled': True, 'port': 18091, 'python': managed.target['settings']['python']}
    previous = services.snapshot_settings(profile('ws://127.0.0.1:18094/asr', diarization=proxy))
    (cfg.layout.state_root / 'live-stt.json').write_text(json.dumps(previous))
    local = host != 'other.example'
    endpoint = ('ws' if local else 'wss') + '://' + host + ':18091/asr'
    registry = RealRegistry(cfg)
    saved = registry.save({'revision': 0, 'profile': profile(endpoint)})
    services.start_configured(cfg, start_relay=False)
    assert 'ws://127.0.0.1:20004/upstream' in managed.records['live-diarization']['command']
    probes = []

    async def probe(*args, **kwargs):
        probes.append(True)  # Until publication, the proxy could reach the old recognizer.

    monkeypatch.setattr(relay, 'probe', probe)
    change = {'stage': 'live', 'id': saved['profiles'][-1]['id'], 'revision': 1}
    if local:
        with pytest.raises(services.ServiceError, match='proxy'):
            registry.activate(change)
        assert not probes and registry.read() == saved
    else:
        registry.activate(change)
        assert probes == [True] and registry.snapshot('live')['settings']['url'] == endpoint


@pytest.mark.parametrize('legacy_proxy', [False, True])
def test_independent_worker_with_shared_proxy_leaves_recording_and_relay_open(cfg, managed, monkeypatch, legacy_proxy):
    from dev_harness import cli
    from dev_harness.local_providers import Registry as RealRegistry, SettingsError

    speakers = {'enabled': True, 'port': 18091, 'python': managed.target['settings']['python']}
    previous = services.snapshot_settings(profile('ws://127.0.0.1:18094/asr', diarization=speakers))
    (cfg.layout.state_root / 'live-stt.json').write_text(json.dumps(previous))
    registry = RealRegistry(cfg)
    if legacy_proxy:
        services.start_configured(cfg, start_relay=False)
    managed.target['settings']['diarization'] = speakers
    saved = registry.save({'revision': 0, 'profile': managed.target})
    if not legacy_proxy:
        services.start_configured(cfg, start_relay=False)
    assert list(managed.records) == ['live-diarization']
    original = managed.records['live-diarization']
    start = cli._start_process
    with (cfg.layout.state_root / 'provider-capture.lock').open('a') as capture:
        def start_candidate(*args, **kwargs):
            fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
            with relay.session_gate(cfg):
                start(*args, **kwargs)

        async def probe(*args, **kwargs):
            with relay.session_gate(cfg):
                assert services.live_settings(cfg) == previous
                managed.events.append('probe')

        monkeypatch.setattr(cli, '_start_process', start_candidate)
        monkeypatch.setattr(relay, 'probe', probe)
        with pytest.raises(SettingsError, match='Stop recording') as conflict:
            registry.activate({'stage': 'live', 'id': saved['profiles'][-1]['id'], 'revision': 1})
        assert conflict.value.status == 409
    assert managed.events[-1] == 'probe'
    assert managed.records['live-diarization'] == original
    assert registry.read() == saved
    monkeypatch.setattr(cli, '_start_process', start)
    registry.activate({'stage': 'live', 'id': saved['profiles'][-1]['id'], 'revision': 1})
    proxy = managed.records['live-diarization']
    assert (proxy != original) == legacy_proxy
    assert 'ws://127.0.0.1:20004/upstream' in proxy['command']


@pytest.mark.parametrize('outcome', ['recording', 'probe_failure', 'unverifiable', 'restore_failure', 'success'])
def test_external_address_served_by_managed_worker_is_protected_across_port_change(
        cfg, managed, monkeypatch, outcome):
    from dev_harness import cli, local_provider_health as health, local_providers as providers
    from dev_harness.local_providers import Registry as RealRegistry, SettingsError

    worker = services.snapshot_settings(managed.target)
    services.start_configured(cfg, live_override=worker, start_relay=False)
    original = managed.records['live-stt']
    alias = services.snapshot_settings(profile(worker['url'].replace('127.0.0.1', 'localhost')))
    (cfg.layout.state_root / 'live-stt.json').write_text(json.dumps(alias))
    registry = RealRegistry(cfg)
    managed.target['settings']['url'] = 'ws://127.0.0.1:18095/asr'
    saved = registry.save({'revision': 0, 'profile': managed.target})
    body = {'stage': 'live', 'id': saved['profiles'][-1]['id'], 'revision': 1}
    stop = cli._stop_single_service
    with (cfg.layout.state_root / 'provider-capture.lock').open('a') as capture:
        def protected_stop(*args):
            with pytest.raises(BlockingIOError):
                fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
            with pytest.raises(relay.RelayError):
                with relay.session_gate(cfg):
                    pass
            stop(*args)

        async def probe(*args, **kw):
            assert managed.records['live-stt']['port'] == 18095
            if outcome == 'probe_failure':
                raise relay.RelayError('bad protocol')

        monkeypatch.setattr(cli, '_stop_single_service', protected_stop)
        monkeypatch.setattr(relay, 'probe', probe)
        if outcome == 'recording':
            fcntl.flock(capture, fcntl.LOCK_SH | fcntl.LOCK_NB)
            with pytest.raises(SettingsError, match='Stop recording'):
                registry.activate(body)
            assert managed.records['live-stt'] == original
        elif outcome == 'probe_failure':
            with pytest.raises(relay.RelayError, match='bad protocol'):
                registry.activate(body)
            assert managed.records['live-stt']['command'] == original['command']
            assert managed.records['live-stt']['port'] == original['port']
        elif outcome == 'unverifiable':
            original['command'].append('--unsupported')
            with pytest.raises(services.ServiceError, match='Cannot verify'):
                registry.activate(body)
            assert managed.events == [('start', 'live-stt', 18090)]
        elif outcome == 'restore_failure':
            health.atomic_json(health.path(cfg), {'stages': {'live': {'status': 'ready'}}})
            atomic = health.atomic_json
            writes = []

            def fail_commit(path, state):
                writes.append('commit')
                raise OSError('private registry error')

            def fail_restore(path, report):
                if 'live' in report['stages']:
                    writes.append('restore')
                    raise OSError('private report error')
                atomic(path, report)

            monkeypatch.setattr(providers, 'atomic_json', fail_commit)
            monkeypatch.setattr(health, 'atomic_json', fail_restore)
            with pytest.raises(services.ActivationIndeterminate) as result:
                registry.activate(body)
            assert 'private' not in str(result.value)
            assert writes == ['commit', 'restore']
            assert managed.records['live-stt']['command'] == original['command']
        else:
            registry.activate(body)
            assert managed.records['live-stt']['port'] == 18095
            assert registry.snapshot('live')['id'] == body['id']
            return
    assert registry.read() == saved


def test_managed_rename_skips_streaming_probe_but_credential_change_still_checks(cfg, managed, monkeypatch):
    from dev_harness.local_providers import Registry as RealRegistry

    worker = services.snapshot_settings(managed.target)
    services.start_configured(cfg, live_override=worker, start_relay=False)
    (cfg.layout.state_root / 'live-stt.json').write_text(json.dumps(worker))
    registry = RealRegistry(cfg)
    card = registry.snapshot('live')
    card['name'] = 'New display name'
    probes = []

    async def probe(*args, key):
        probes.append(bool(key))

    monkeypatch.setattr(relay, 'probe', probe)
    registry.save({'revision': 0, 'profile': card})
    registry.activate({'revision': 1, 'stage': 'live', 'id': card['id']})
    assert registry.snapshot('live')['name'] == card['name']
    assert managed.events == [('start', 'live-stt', 18090)]
    assert not probes
    registry.save({'revision': 2, 'profile': card, 'api_key': 'synthetic-test-key'})
    registry.activate({'revision': 3, 'stage': 'live', 'id': card['id']})
    assert probes == [True]
    assert managed.events == [('start', 'live-stt', 18090)]


@pytest.mark.anyio
@pytest.mark.parametrize('body,status,expected', [
    ({'ready': True, 'active': False, 'diarization': True}, 200, 'ready'),
    ({'ready': True, 'active': True, 'diarization': True}, 200, 'busy'),
    ({'ready': True, 'active': True, 'busy': False, 'diarization': True}, 200, 'busy'),
    ({'ready': True, 'active': True, 'busy': False, 'session_capacity': 2, 'diarization': True}, 200, 'ready'),
    ({'ready': True, 'active': True, 'busy': True, 'session_capacity': 2, 'diarization': True}, 200, 'busy'),
    ({'ready': True, 'active': False, 'busy': True, 'diarization': True}, 200, 'busy'),
    ({'ready': True, 'active': False, 'busy': True, 'diarization': False}, 200, 'disabled'),
    ({'ready': True, 'active': False, 'busy': 'false', 'diarization': True}, 200, 'unknown'),
    ({'ready': True, 'active': False, 'diarization': False}, 200, 'disabled'),
    ({'ready': True, 'active': False}, 200, 'unknown'),
    ({'ready': False, 'diarization': True}, 200, 'unavailable'),
    ({'ready': True}, 302, 'unavailable'),
    ({'padding': 'x' * 5000}, 200, 'unavailable'),
])
async def test_selected_diarization_health_is_bounded_and_does_not_redirect(cfg, monkeypatch, body, status, expected):
    factory = httpx.AsyncClient
    def respond(request):
        assert str(request.url) == 'https://speech.example/health'
        assert request.headers['authorization'] == 'Bearer synthetic-key'
        return httpx.Response(status, json=body, headers={'Location': 'https://unselected.example'})
    def client(**kwargs):
        assert kwargs['trust_env'] is False and kwargs['follow_redirects'] is False
        return factory(transport=httpx.MockTransport(respond), **kwargs)
    monkeypatch.setattr(relay.httpx, 'AsyncClient', client)
    result = {'state': expected}
    if 'session_capacity' in body:
        result.update(session_capacity=body['session_capacity'], busy=body['busy'])
    assert await relay.diarization_health(profile(), cfg, key='synthetic-key') == result


@pytest.mark.parametrize('busy', [False, True])
def test_relay_health_reports_remote_capacity_independently_of_local_sessions(cfg, busy):
    async def health_probe(*args, **kwargs):
        return {'state': 'disabled', 'session_capacity': 2, 'busy': busy}

    app = relay.create_app(cfg, registry=Registry(profile()), health_probe=health_probe)
    with TestClient(app) as client:
        assert client.get('/health').json() == {
            'ready': True, 'enabled': True, 'relay': True, 'active': False, 'active_sessions': 0,
            'busy': busy, 'session_capacity': 2, 'diarization': {'state': 'disabled'},
        }


@pytest.mark.anyio
async def test_local_diarization_health_does_not_receive_remote_credentials(cfg, monkeypatch):
    factory = httpx.AsyncClient
    def respond(request):
        assert str(request.url) == 'http://127.0.0.1:18091/health'
        assert 'authorization' not in request.headers
        raise httpx.ConnectError('synthetic private error')
    monkeypatch.setattr(relay.httpx, 'AsyncClient', lambda **kw: factory(transport=httpx.MockTransport(respond), **kw))
    selected = profile(diarization={'enabled': True, 'port': 18091})
    assert await relay.diarization_health(selected, cfg, key='synthetic-key') == {'state': 'unavailable'}


@pytest.mark.parametrize('mode', ['shadow', 'enforce'])
def test_live_guard_filters_before_translation_and_retains_pcm_and_eof(cfg, monkeypatch, mode):
    from dev_harness import local_live_translation as translation

    accepted = {'text': 'Продолжение следует', 'start': '00:00:00.150', 'end': '00:00:01.100'}
    hallucinated = {'text': 'Перевёл Дмитрий Торжок', 'start': 7.0, 'end': 8.0}
    fixture = Path(__file__).parents[1] / 'fixtures' / 'speech-check.wav'
    with wave.open(str(fixture), 'rb') as wav:
        speech = wav.readframes(wav.getnframes())
    pause = bytes(14 * 16000 * 2 + 46)
    translations = []

    class MixedProvider(Provider):
        async def send(self, pcm):
            self.sent.append(pcm)
            if pcm == speech:
                message = {'lines': [accepted], 'buffer_transcription': 'Да'}
            elif pcm == pause:
                message = {'lines': [accepted, hallucinated], 'buffer_transcription': 'Да Субтитры'}
            else:
                message = {'lines': [accepted], 'buffer_transcription': ''}
            self.incoming.put_nowait(json.dumps(message))
            if not pcm:
                self.incoming.put_nowait(json.dumps({'type': 'ready_to_stop'}))

    def translate(_settings, _key, _language, texts, **_):
        translations.extend(texts)
        return ['translated' for _ in texts]

    provider = MixedProvider()
    card = {'id': 'synthetic-translation', 'name': 'LLM', 'stage': 'translation', 'kind': 'openai-compatible',
            'settings': {'base_url': 'https://llm.example/v1', 'model': 'synthetic'},
            'credential_ref': 'translation-ref'}
    monkeypatch.setenv('OMI_LOCAL_LIVE_SPEECH_GUARD', mode)
    monkeypatch.setattr(translation, 'request_translations', translate)
    app = relay.create_app(cfg, registry=Registry(profile(), card), connector=lambda *_a, **_kw: provider)
    with TestClient(app, client=('127.0.0.1', 1234)) as client, client.websocket_connect('/asr') as socket:
        socket.receive_json()
        socket.send_json({'type': 'translation', 'language': 'en', 'revision': 1})
        socket.send_bytes(speech)
        assert socket.receive_json()['buffer_transcription'] == 'Да'
        assert socket.receive_json()['status'] == 'ready'
        assert socket.receive_json()['lines'][0]['translations']
        socket.send_bytes(pause)
        snapshot = socket.receive_json()
        assert [row['text'] for row in snapshot['lines']] == (
            [accepted['text']] if mode == 'enforce' else [accepted['text'], hallucinated['text']])
        assert snapshot['buffer_transcription'] == ('Да' if mode == 'enforce' else 'Да Субтитры')
        if mode == 'shadow':
            assert socket.receive_json()['lines'][-1]['translations']
        socket.send_bytes(b'')
        assert socket.receive_json()['buffer_transcription'] == ''
        assert socket.receive_json() == {'type': 'ready_to_stop'}
    assert provider.sent == [speech, pause, b'']
    assert translations == ([accepted['text']] if mode == 'enforce' else [accepted['text'], hallucinated['text']])
