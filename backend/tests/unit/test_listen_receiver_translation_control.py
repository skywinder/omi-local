"""Live-translation control frames reach the session host without touching audio or transcripts."""

import builtins
import importlib.util
import json
import uuid
from pathlib import Path
from types import SimpleNamespace

import pytest

from utils import local_audio_delivery, local_conversation_groups, local_live_preview, offline_audio_capture
from utils.stt import speaker_identity


@pytest.fixture
def anyio_backend():
    return 'asyncio'


class _UnusedDependency:
    def __init__(self, *args, **kwargs):
        pytest.fail('Translation control reached an unrelated cloud/audio dependency')


@pytest.fixture
def listen_modules():
    """Load unchanged production classes without the unrelated cloud pipelines.

    The import override belongs only to these two module namespaces, never to
    builtins or sys.modules. Other tests keep their real modules and bindings.
    The exercised normalization and speaker epoch helpers remain real too.
    """
    real_helpers = {
        'utils.local_audio_delivery': local_audio_delivery,
        'utils.local_conversation_groups': local_conversation_groups,
        'utils.local_live_preview': local_live_preview,
        'utils.offline_audio_capture': offline_audio_capture,
        'utils.stt.speaker_identity': speaker_identity,
    }

    def isolated_import(name, globals=None, locals=None, fromlist=(), level=0):
        if name in real_helpers:
            return real_helpers[name]
        if name in {'lc3', 'opuslib'}:
            raise ModuleNotFoundError(name)
        if level or name.startswith(('database.', 'models.', 'utils.', 'config.')):
            if fromlist:
                return SimpleNamespace(**{symbol: _UnusedDependency for symbol in fromlist})
            # `import database.users as users_db` returns the top-level package.
            result = _UnusedDependency
            for part in reversed(name.split('.')[1:]):
                result = SimpleNamespace(**{part: result})
            return result
        return builtins.__import__(name, globals, locals, fromlist, level)

    def load(name):
        path = Path(__file__).resolve().parents[2] / 'routers' / 'listen' / f'{name}.py'
        spec = importlib.util.spec_from_file_location(f'routers.listen._translation_test_{name}', path)
        module = importlib.util.module_from_spec(spec)
        module.__dict__['__builtins__'] = {**vars(builtins), '__import__': isolated_import}
        spec.loader.exec_module(module)
        return module

    return load('receiver'), load('runtime')


class _FramesWebSocket:
    def __init__(self, frames):
        self.frames = iter(frames)

    async def receive(self):
        return next(self.frames)


@pytest.mark.anyio
async def test_translation_frame_is_dispatched_to_host_and_never_enqueued(listen_modules):
    receiver, _ = listen_modules
    received_segments = []
    languages = []
    websocket = _FramesWebSocket([
        {'text': json.dumps({'type': 'translation', 'language': 'en'})},
        {'text': json.dumps({'type': 'translation', 'language': 'es', 'other_language': 'ru', 'revision': 7})},
        {'text': json.dumps({'type': 'translation'})},
        {'type': 'websocket.disconnect', 'code': 1000},
    ])
    host = SimpleNamespace(
        request=SimpleNamespace(websocket=websocket, codec='pcm16'),
        state=SimpleNamespace(active=True, close_code=1001, last_audio_received_time=None, last_activity_time=None,
                              first_audio_byte_timestamp=None, last_usage_record_timestamp=None,
                              audio_ring_buffer=None),
        limits=SimpleNamespace(ws_receive_timeout=1.0),
        is_multi_channel=False,
        use_custom_stt=True,
        audio_bytes_send=None,
        transcripts=SimpleNamespace(enqueue=received_segments.extend),
        set_live_translation=lambda language, other, revision: languages.append((language, other, revision)),
    )
    await receiver.ListenReceiver(host, [], {}).receive_data()
    assert languages == [('en', None, None), ('es', 'ru', 7), (None, None, None)]
    assert received_segments == []
    assert host.state.close_code == 1000
    assert host.state.first_audio_byte_timestamp is None


@pytest.mark.anyio
@pytest.mark.parametrize('outbox', [False, True])
async def test_finish_command_only_ends_outbox_preview_after_drain(listen_modules, outbox):
    receiver, _ = listen_modules
    drained = []

    async def drain():
        assert host.state.active
        drained.append(True)

    host = SimpleNamespace(
        state=SimpleNamespace(active=True, close_code=1001),
        outbox_preview_only=outbox,
        local_preview=SimpleNamespace(drain_to_client=drain),
        request=SimpleNamespace(codec='pcm16'),
    )
    await receiver.ListenReceiver(host, [], {})._handle_text('{"type":"local_preview_finish"}')
    assert bool(drained) == outbox
    assert host.state.active != outbox
    assert host.state.close_code == (1000 if outbox else 1001)


def test_runtime_normalizes_language_and_updates_an_existing_preview(listen_modules):
    _, module = listen_modules
    calls = []
    runtime = module.ListenSessionRuntime.__new__(module.ListenSessionRuntime)
    runtime.live_translation_language = None
    runtime.live_translation_other_language = None
    runtime.local_preview = None
    runtime.set_live_translation(' DE ')
    assert runtime.live_translation_language == 'de'
    runtime.set_live_translation(' ES ', 'RU', 1)
    assert (runtime.live_translation_language, runtime.live_translation_other_language) == ('es', 'ru')
    assert runtime.live_translation_revision == 1
    runtime.local_preview = SimpleNamespace(
        set_translation=lambda language, other, revision: calls.append((language, other, revision)))
    runtime.set_live_translation('en-US')
    runtime.set_live_translation('fr', revision=True)
    runtime.set_live_translation('es', 'ru', 2)
    runtime.set_live_translation('es', 'es', 3)
    assert runtime.live_translation_language is None
    assert runtime.live_translation_other_language is None
    assert calls == [(None, None, None), ('fr', None, None), ('es', 'ru', 2), (None, None, 3)]


def test_watch_preview_delivers_pcm_without_writing_or_requesting_a_silence_cut(listen_modules):
    _, module = listen_modules
    runtime = module.ListenSessionRuntime.__new__(module.ListenSessionRuntime)
    runtime.offline_runtime = True
    runtime.session_id = str(uuid.uuid4())
    # Even a stale phone cutoff must not split a complete watch memo.
    headers = {
        'x-omi-local-audio-outbox': '1',
        'x-omi-local-recording-group': str(uuid.uuid4()),
        'x-omi-local-group-silence': '15',
    }
    runtime.request = SimpleNamespace(
        source='apple_watch', codec='pcm16', channels=1, sample_rate=16000,
        websocket=SimpleNamespace(headers=headers),
    )
    runtime._initialize_local_audio_capture()
    assert runtime.outbox_preview_only and runtime.capture_sink is None
    assert runtime.group_silence_boundary is None
    received = []
    runtime.local_preview = SimpleNamespace(feed=received.append)
    frames = [b'\x01\x00' * 2048, b'\x00\x00' * 160]
    for pcm in frames:
        runtime.capture_decoded_audio(encoded_bytes=len(pcm), pcm=pcm)
    assert received == frames
    assert runtime.outbox_preview_frames == 2
    assert runtime.outbox_preview_pcm_bytes == len(b''.join(frames))


def test_live_preview_runtime_preserves_original_pcm_capture(tmp_path, listen_modules):
    import wave

    _, module = listen_modules
    from utils.offline_audio_capture import OfflineAudioCapture

    capture = OfflineAudioCapture(session_id='00000000-0000-0000-0000-000000000001',
                                  input_codec='pcm16', source='phone', root=tmp_path)
    received = []
    runtime = module.ListenSessionRuntime.__new__(module.ListenSessionRuntime)
    runtime.capture_sink = capture
    runtime.local_preview = SimpleNamespace(feed=received.append)
    frames = [b'\x01\x00' * 320, b'\x02\x00' * 320]
    for pcm in frames:
        runtime.capture_decoded_audio(encoded_bytes=len(pcm), pcm=pcm)
    assert runtime.capture_sink is capture
    assert received == frames
    metadata = capture.finalize()
    with wave.open(str(capture.wav_path), 'rb') as wav:
        assert wav.readframes(wav.getnframes()) == b''.join(frames)
    assert metadata['frames_received'] == 2


@pytest.mark.parametrize('stop_capture', [False, True])
def test_paired_silence_stop_keeps_last_live_text(listen_modules, monkeypatch, stop_capture):
    _, module = listen_modules
    from models.message_event import MessageServiceStatusEvent
    from utils import local_conversation_groups as groups

    monkeypatch.setattr(groups, 'SpeechDetector', lambda: SimpleNamespace(voiced=any))
    monkeypatch.setattr(module, 'MessageServiceStatusEvent', MessageServiceStatusEvent)
    group = str(uuid.uuid4())
    runtime = module.ListenSessionRuntime.__new__(module.ListenSessionRuntime)
    runtime.capture_sink = None
    runtime.outbox_preview_only = True
    runtime.outbox_preview_frames = runtime.outbox_preview_pcm_bytes = 0
    runtime.group_silence_boundary = groups.LiveSilenceBoundary.from_headers({
        'x-omi-local-recording-group': group,
        'x-omi-local-group-silence': '15',
        'x-omi-local-group-stop': '1' if stop_capture else '0',
    })
    events, resets = [], []
    runtime.send_event = events.append
    runtime.spawn = lambda pending, **kwargs: pending.close()

    async def send_json(_):
        pass

    runtime.request = SimpleNamespace(websocket=SimpleNamespace(send_json=send_json))
    runtime.local_preview = SimpleNamespace(
        feed=lambda _: None,
        segment=SimpleNamespace(begin_conversation=resets.append, resume_after_silence=lambda _: None),
    )
    runtime.capture_decoded_audio(encoded_bytes=320, pcm=b'\x01\x00' * groups.FRAME)
    silence = bytes(2 * 15 * groups.RATE)
    runtime.capture_decoded_audio(encoded_bytes=len(silence), pcm=silence)
    assert [event.reason for event in events if event.status == 'flush_part'] == [group]
    assert resets == ([] if stop_capture else [15.01])
