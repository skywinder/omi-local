import asyncio
import json
import fcntl
import threading
from types import SimpleNamespace
from unittest.mock import AsyncMock
import uuid

import httpx
import pytest

from routers.listen import local_status, registry
from utils.local_live_preview import LocalLivePreview, PreviewSegment, preview_url
from utils import local_transcription_status
from utils.offline_audio_capture import OfflineAudioCapture


@pytest.fixture
def anyio_backend():
    return 'asyncio'


def test_full_snapshots_replace_retract_and_isolate_sessions():
    segment = PreviewSegment()
    first = segment.update({'lines': [], 'buffer_transcription': 'первый черновик'}, 4)
    second = segment.update({'lines': [{'text': 'первый', 'speaker': 1}, {'speaker': -2}],
                             'buffer_transcription': 'исправленный текст'}, 8)
    assert first['segments'][0]['id'] == second['segments'][0]['id']
    assert second['segments'][0]['text'] == 'первый исправленный текст'
    assert second['revision'] == first['revision'] + 1
    assert second['segments'][0]['speaker'] is None
    assert second['segments'][0]['speaker_id'] == -1
    assert second['segments'][0]['is_draft'] is True
    removed = segment.update({'lines': [], 'buffer_transcription': ''}, 8)
    assert removed['segments'] == [] and segment.text == ''
    assert removed['withdrawn'] == {'text': second['segments'][0]['text'], 'end': 8}
    assert segment.update({'lines': [], 'buffer_transcription': ''}, 9) is None
    assert segment.withdrawn == removed['withdrawn']
    restored = segment.update({'lines': [{'text': 'уточнение', 'start': 0, 'end': 9}], 'buffer_transcription': ''}, 10)
    assert 'withdrawn' not in restored and segment.withdrawn is None
    segment.update({'lines': [], 'buffer_transcription': ''}, 11)
    segment.begin_conversation(11)
    assert segment.withdrawn is None
    assert segment.id != PreviewSegment().id


def test_confirmed_turn_survives_mixed_drafts_and_receives_their_final_words():
    segment = PreviewSegment()
    segment.configure({'diarization': True})
    first = {'text': 'Первая фраза.', 'speaker': 0, 'start': 0, 'end': 2}
    waiting = {'text': 'Снова', 'speaker': 0, 'start': 4, 'end': 5, 'is_draft': True}
    provisional = {'lines': [first, waiting, {'text': 'слышно'}], 'buffer_transcription': 'слова'}
    fixed, draft = segment.update(provisional, 6)['segments']
    assert fixed['text'] == first['text'] and fixed['speaker'] == 'SPEAKER_00'
    assert not fixed['is_draft'] and draft['is_draft'] and draft['text'] == 'Снова слышно слова'
    joined = {**first, 'text': 'Первая фраза. Снова слышны слова.', 'end': 6}
    final, = segment.update({'lines': [joined], 'buffer_transcription': ''}, 7)['segments']
    assert final['id'] == fixed['id'] and final['text'] == joined['text'] and not final['is_draft']


def test_short_preview_promotes_each_utterance_and_updates_speaker_in_place():
    segment = PreviewSegment()
    segment.configure({'diarization': True})
    line = {'text': 'Снова', 'speaker': None, 'start': 0.6, 'end': 1.2}
    repeated = {**line, 'start': 2.2, 'end': 2.8}
    snapshot = {
        'lines': [], 'buffer_transcription': 'Снова', 'omi_preview_span': [0.6, 1.2],
    }
    draft, = segment.update(snapshot, 2)['segments']
    assert (draft['start'], draft['end'], draft['is_draft']) == (0.6, 1.2, True)
    next_snapshot = {**snapshot, 'lines': [line], 'omi_preview_span': [2.2, 2.8]}
    fixed, draft = segment.update(next_snapshot, 3)['segments']
    assert fixed['speaker'] is None and not fixed['is_draft']
    assert draft['is_draft'] and draft['start'] == repeated['start']
    promoted = {**snapshot, 'lines': [{**line, 'speaker': 0}, {**repeated, 'speaker': 1}],
                'buffer_transcription': '', 'omi_preview_span': []}
    update = segment.update(promoted, 4)
    first, second = update['segments']
    assert [first['speaker_id'], second['speaker_id']] == [0, 1]
    assert [first['text'], second['text']] == ['Снова', 'Снова']
    assert first['id'] == fixed['id']
    assert not first['is_draft'] and not second['is_draft']
    assert 'withdrawn' not in update
    withdrawn = {**promoted, 'buffer_transcription': 'гипотеза', 'omi_preview_span': [4, 4.5]}
    assert len(segment.update(withdrawn, 5)['segments']) == 3
    assert 'withdrawn' not in segment.update(promoted, 5)


def test_authoritative_timed_speakers_keep_corrections_removals_and_real_translations():
    segment = PreviewSegment()
    segment.configure({'diarization': True, 'stt_provider': 'synthetic-stt'})
    line = {'text': 'Первая фраза.', 'speaker': 3, 'start': '0:00:00.25', 'end': '0:00:01.50',
            'translations': [{'lang': 'en', 'text': 'First phrase.'}]}
    later = {'text': 'Да.', 'speaker': 5, 'start': 2.25, 'end': 3.5}
    first = segment.update({'lines': [line, {'speaker': -2}, later],
                            'buffer_diarization': 'ожидает спикера', 'buffer_transcription': 'черновик'}, 5)
    assert first['type'] == 'local_transcript_snapshot'
    assert first['preview_id'] == segment.id
    assert [(s['start'], s['end'], s['speaker_id']) for s in first['segments']] == [
        (0.25, 1.5, 3), (2.25, 3.5, 5), (3.5, 5, -1)]
    assert first['segments'][0]['translations'] == [{'lang': 'en', 'text': 'First phrase.'}]
    assert all(s['stt_provider'] == 'synthetic-stt' for s in first['segments'])
    assert first['segments'][-1]['text'] == 'ожидает спикера черновик'
    assert first['segments'][-1]['speaker'] is None
    assert first['segments'][-1]['is_draft']
    # A speaker-only correction is meaningful even when the text is unchanged.
    corrected = segment.update({'lines': [{**line, 'speaker': 5}], 'buffer_transcription': ''}, 5)
    assert corrected['revision'] == 2
    assert len(corrected['segments']) == 1
    assert corrected['segments'][0]['id'] == first['segments'][0]['id']
    assert corrected['segments'][0]['speaker'] == 'SPEAKER_05'
    assert not corrected['segments'][0]['is_draft']
    assert segment.update({'lines': [{**line, 'speaker': 5}], 'buffer_transcription': ''}, 6) is None


def test_translation_revision_is_forwarded_even_when_speech_is_unchanged():
    segment = PreviewSegment()
    snapshot = {'lines': [{'text': 'Original.', 'start': 0, 'end': 1}], 'buffer_transcription': ''}
    first = segment.update({**snapshot, 'translation_revision': 1}, 2)
    second = segment.update({**snapshot, 'translation_revision': 3}, 2)
    assert first['translation_revision'] == 1 and second['translation_revision'] == 3
    assert first['segments'] == second['segments'] and second['revision'] == first['revision'] + 1
    assert segment.update({**snapshot, 'translation_revision': 3}, 2) is None
    unversioned = segment.update({**snapshot, 'translation_revision': True}, 2)
    assert 'translation_revision' not in unversioned


@pytest.mark.parametrize('capability', [None, False, 'true'])
def test_provider_placeholder_is_unknown_without_explicit_diarization(capability):
    segment = PreviewSegment()
    segment.configure({'diarization': capability, 'stt_provider': 'whisperlivekit-local'})
    result = segment.update({'lines': [{'text': 'Текст.', 'speaker': 1, 'start': 0, 'end': 1}],
                             'buffer_transcription': ''}, 2)
    row = result['segments'][0]
    assert row['speaker'] is None and row['speaker_id'] == -1
    assert not row['is_draft'] and row['translations'] == []


@pytest.mark.parametrize('start,end', [(True, 1), ('0:60:00', 1), (float('nan'), 1), (-1, 1),
                                       (0, float('inf')), (2, 1), (0, 3)])
def test_invalid_timed_snapshot_does_not_replace_last_draft(start, end):
    segment = PreviewSegment()
    previous = segment.update({'lines': [], 'buffer_transcription': 'черновик'}, 2)
    with pytest.raises(ValueError):
        segment.update({'lines': [{'text': 'Текст.', 'speaker': 1, 'start': start, 'end': end}],
                        'buffer_transcription': ''}, 2)
    assert segment.segments == previous['segments']
    assert segment.revision == 1


def test_live_endpoint_is_opt_in_and_loopback_only(monkeypatch):
    monkeypatch.delenv('OMI_LOCAL_LIVE_PREVIEW_URL', raising=False)
    assert preview_url() is None
    for value in ['wss://example.com/asr', 'ws://localhost:8000/asr', 'ws://127.0.0.1:8000/asr?language=en']:
        monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', value)
        with pytest.raises(ValueError):
            preview_url()
    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')
    assert preview_url() == 'ws://127.0.0.1:18090/asr'


class Socket:
    def __init__(self, *, config=None, response=None):
        self.incoming = asyncio.Queue()
        self.sent = []
        self.config = config or {}
        self.response = response or {'lines': [], 'buffer_transcription': 'проверка'}

    async def __aenter__(self):
        return self

    async def __aexit__(self, *args):
        pass

    async def recv(self):
        return json.dumps({'type': 'config', 'useAudioWorklet': True, **self.config})

    async def send(self, data):
        self.sent.append(data)
        message = self.response if data else {'type': 'ready_to_stop'}
        self.incoming.put_nowait(json.dumps(message))

    def __aiter__(self):
        return self

    async def __anext__(self):
        return await self.incoming.get()


@pytest.mark.anyio
async def test_unconfigured_live_preview_is_disabled_during_capture(monkeypatch):
    monkeypatch.delenv('OMI_LOCAL_LIVE_PREVIEW_URL', raising=False)
    send = AsyncMock()
    connect = AsyncMock(side_effect=AssertionError('disabled preview must not connect'))
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', connect)
    preview = LocalLivePreview.from_environment(send)
    preview.feed(b'\0\0' * 160)
    await preview.task
    session = SimpleNamespace(
        state=SimpleNamespace(active=True, shutdown_event=asyncio.Event()),
        capture_sink=SimpleNamespace(frames_received=1, decoded_pcm_bytes=320, decode_errors=0),
        local_preview=preview,
    )
    monkeypatch.setattr(local_status.registry, '_sessions_for', lambda uid: [session])
    status = await local_status.snapshot('synthetic-user')
    assert status['capture']['state'] == 'received'
    assert status['live_transcript']['state'] == 'disabled'
    assert status['diarization'] == {'state': 'disabled', 'labeled_segments': 0}
    assert preview.disabled and not preview.failed
    send.assert_not_awaited()
    connect.assert_not_called()
    await preview.finish()
    assert preview.pending_bytes == 0


@pytest.mark.anyio
async def test_disabled_relay_handshake_is_not_preview_failure(monkeypatch):
    socket = Socket(config={'enabled': False})
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    preview = LocalLivePreview('ws://127.0.0.1:20004/asr', AsyncMock())
    preview.feed(b'\0\0' * 100)
    await preview.finish()
    assert preview.disabled and not preview.failed and socket.sent == []
    assert preview.pending_bytes == 0


@pytest.mark.parametrize('relay_enabled,expected', [(False, 3), (True, 12)])
@pytest.mark.anyio
async def test_only_relay_gets_remote_handshake_allowance(monkeypatch, relay_enabled, expected):
    if relay_enabled:
        monkeypatch.setenv('OMI_LOCAL_LIVE_PROVIDER_RELAY', '1')
    else:
        monkeypatch.delenv('OMI_LOCAL_LIVE_PROVIDER_RELAY', raising=False)
    socket = Socket(config={'enabled': False})
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    original = asyncio.wait_for
    observed = []
    async def wait_for(awaitable, timeout):
        observed.append(timeout)
        return await original(awaitable, timeout)
    monkeypatch.setattr(asyncio, 'wait_for', wait_for)
    preview = LocalLivePreview('ws://127.0.0.1:20004/asr', AsyncMock())
    await preview.finish()
    assert expected in observed and (12 if expected == 3 else 3) not in observed


@pytest.mark.anyio
async def test_pcm_preview_stop_drains_eof_and_next_session_is_empty(monkeypatch):
    socket = Socket()
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    send = AsyncMock()
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', send)
    pcm = b'\x01\x00' * 320
    preview.feed(pcm)
    for _ in range(20):
        await asyncio.sleep(0)
        if any(call.args[0].get('type') == 'local_transcript_snapshot' for call in send.call_args_list):
            break
    assert send.await_count == 2  # Readiness is distinct from the one text snapshot.
    assert send.call_args_list[0].args[0] == {
        'type': 'service_status', 'status': 'ready', 'provider': 'local_live_preview'}
    assert send.call_args.args[0]['type'] == 'local_transcript_snapshot'
    assert send.call_args.args[0]['segments'][0]['text'] == 'проверка'
    assert send.call_args.args[0]['segments'][0]['speaker'] is None
    await preview.finish()
    assert socket.sent == [pcm, b'']
    assert preview.eof_ack and not preview.failed
    assert preview.task.done() and preview.segment.text == '' and preview.segment.segments == []
    preview.feed(pcm)
    assert preview.pending_bytes == 0


@pytest.mark.anyio
@pytest.mark.parametrize('provider_ok', [True, False])
async def test_outbox_finish_delivers_late_speaker_correction_before_ack(monkeypatch, provider_ok):
    class TailSocket(Socket):
        async def send(self, data):
            if not data:
                self.incoming.put_nowait(json.dumps({
                    'lines': [{'start': 0, 'end': .5, 'text': 'first', 'speaker': 1},
                              {'start': .5, 'end': 1, 'text': 'second', 'speaker': 2}],
                    'buffer_transcription': '',
                }))
                if not provider_ok:
                    self.incoming.put_nowait(json.dumps({'type': 'error'}))
            await super().send(data)

    socket = TailSocket(config={'diarization': True}, response={
        'lines': [{'start': 0, 'end': .5, 'text': 'first', 'speaker': 1}],
        'buffer_transcription': 'draft',
    })
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    events = []
    counts = []

    async def send(message):
        events.append(message)
        if 'segments' in message:
            counts.append(preview.diarization_status['labeled_segments'])

    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', send, outbox_preview_only=True)
    pcm = bytes(32000)
    preview.feed(pcm)
    await preview.drain_to_client()
    await preview.finish()  # ordinary /listen teardown must not send a second EOF
    assert socket.sent == [pcm, b'']
    assert events[0]['supports_finish'] is True
    assert counts == [1, 2]
    assert events[1]['segments'][-1]['is_draft']
    assert [s['speaker'] for s in events[2]['segments']] == ['SPEAKER_01', 'SPEAKER_02']
    assert [e.get('status') for e in events[3:]] == ['finished' if provider_ok else 'stt_failed']


class ControlAwareSocket(Socket):
    """Text control frames are consumed by the relay and never answered with audio snapshots."""

    async def send(self, data):
        if isinstance(data, str):
            self.sent.append(data)
            return
        await super().send(data)


@pytest.mark.parametrize('relay_enabled', [True, False])
@pytest.mark.parametrize('other_language', [None, 'ru'])
@pytest.mark.anyio
async def test_translation_language_reaches_only_the_relay_before_audio(monkeypatch, relay_enabled, other_language):
    if relay_enabled:
        monkeypatch.setenv('OMI_LOCAL_LIVE_PROVIDER_RELAY', '1')
    else:
        monkeypatch.delenv('OMI_LOCAL_LIVE_PROVIDER_RELAY', raising=False)
    socket = ControlAwareSocket()
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    preview = LocalLivePreview('ws://127.0.0.1:20004/asr', AsyncMock(), translation_language='en',
                               translation_other_language=other_language)
    pcm = b'\x01\x00' * 320
    preview.feed(pcm)
    for _ in range(20):
        await asyncio.sleep(0)
    preview.set_translation('DE', other_language, 2)
    preview.set_translation('not-a-code', revision=3)
    await preview.finish()
    frames = [json.loads(item) for item in socket.sent if isinstance(item, str)]
    if relay_enabled:
        pair = {'other_language': other_language} if other_language else {}
        assert json.loads(socket.sent[0]) == {'type': 'translation', 'language': 'en', **pair}
        assert frames == [{'type': 'translation', 'language': 'en', **pair},
                          {'type': 'translation', 'language': 'de', **pair, 'revision': 2},
                          {'type': 'translation', 'language': '', 'revision': 3}]
    else:
        assert frames == []
    assert [item for item in socket.sent if isinstance(item, bytes)] == [pcm, b'']
    assert preview.eof_ack and not preview.failed


@pytest.mark.anyio
async def test_translation_status_is_forwarded_with_fixed_provider_name(monkeypatch):
    monkeypatch.setenv('OMI_LOCAL_LIVE_PROVIDER_RELAY', '1')
    socket = ControlAwareSocket(response={'type': 'translation_status', 'status': 'unconfigured', 'revision': 7})
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    send = AsyncMock()
    preview = LocalLivePreview('ws://127.0.0.1:20004/asr', send, translation_language='en')
    preview.feed(b'\x01\x00' * 320)
    for _ in range(20):
        await asyncio.sleep(0)
    statuses = [call.args[0] for call in send.call_args_list if call.args[0].get('type') == 'service_status']
    assert {'type': 'service_status', 'status': 'unconfigured', 'provider': 'local_live_translation',
            'revision': 7} in statuses
    socket.incoming.put_nowait(json.dumps({'type': 'translation_status', 'status': 'weird value'}))
    for _ in range(10):
        await asyncio.sleep(0)
    assert not any(call.args[0].get('status') == 'weird value' for call in send.call_args_list)
    await preview.finish()
    assert not preview.failed


@pytest.mark.anyio
async def test_live_tuning_confirmation_is_forwarded_without_provider_payload(monkeypatch):
    event = {'type': 'live_tuning_status', 'status': 'applied', 'revision': 2,
             'max_speakers': 3, 'details': 'synthetic-private'}
    socket = Socket(response=event)
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    statuses = []
    reported = asyncio.Event()

    async def send(message):
        if message.get('provider') == 'local_live_tuning':
            statuses.append(message)
            reported.set()

    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', send)
    preview.feed(b'\0\0' * 16000)
    socket.incoming.put_nowait(json.dumps({**event, 'max_speakers': True}))
    try:
        await asyncio.wait_for(reported.wait(), 1)
    finally:
        await preview.finish()
    assert statuses == [{'type': 'service_status', 'provider': 'local_live_tuning', 'status': 'applied',
                         'revision': 2, 'max_speakers': 3}]


@pytest.mark.anyio
async def test_diarized_provider_handshake_reaches_phone_as_complete_snapshot(monkeypatch):
    socket = Socket(config={'diarization': True, 'stt_provider': 'synthetic-live'}, response={
        'lines': [{'text': 'Один.', 'speaker': 0, 'start': 0, 'end': .4},
                  {'text': 'Два.', 'speaker': 1, 'start': .5, 'end': .9}],
        'buffer_transcription': ''})
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    send = AsyncMock()
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', send)
    preview.feed(b'\0\0' * 16000)
    for _ in range(20):
        await asyncio.sleep(0)
        if send.await_count == 2:
            break
    assert send.await_count == 2
    snapshot = send.call_args.args[0]
    assert snapshot['type'] == 'local_transcript_snapshot' and snapshot['revision'] == 1
    assert [row['speaker'] for row in snapshot['segments']] == ['SPEAKER_00', 'SPEAKER_01']
    assert all(row['stt_provider'] == 'synthetic-live' and not row['is_draft'] for row in snapshot['segments'])
    assert preview.diarization_status == {'state': 'labeled', 'labeled_segments': 2}
    await preview.finish()
    assert preview.eof_ack and not preview.failed


@pytest.mark.anyio
async def test_diarization_degradation_retracts_labels_and_keeps_preview_alive(monkeypatch):
    socket = Socket(config={'diarization': True}, response={
        'lines': [{'text': 'Текст.', 'speaker': 1, 'start': 0, 'end': .9}], 'buffer_transcription': ''})
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    fallback = []
    monkeypatch.setattr('utils.local_live_preview.record_fallback', lambda **values: fallback.append(values))
    send = AsyncMock()
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', send)
    preview.feed(b'\0\0' * 16000)
    for _ in range(20):
        await asyncio.sleep(0)
        if send.await_count == 2:
            break
    assert send.call_args.args[0]['segments'][0]['speaker'] == 'SPEAKER_01'
    await socket.incoming.put(json.dumps({'type': 'diarization_status', 'status': 'degraded',
                                         'diarization': False, 'code': 'worker_failed'}))
    for _ in range(20):
        await asyncio.sleep(0)
        if send.await_count == 3:
            break
    assert send.call_args.args[0]['segments'][0]['speaker'] is None
    assert send.call_args.args[0]['segments'][0]['text'] == 'Текст.'
    assert len(fallback) == 1 and fallback[0]['from_mode'] == 'local_live_diarization'
    assert fallback[0]['to_mode'] == 'local_live_preview' and fallback[0]['outcome'] == 'degraded'
    assert not preview.failed and not preview.task.done()
    assert preview.diarization_status == {'state': 'degraded', 'labeled_segments': 0}
    # Repeated snapshot status does not spam telemetry or restore placeholders.
    await socket.incoming.put(json.dumps({**socket.response, 'diarization_status': 'degraded'}))
    await asyncio.sleep(0)
    assert len(fallback) == 1 and send.call_args.args[0]['segments'][0]['speaker'] is None
    await preview.finish()
    assert preview.eof_ack and not preview.failed


@pytest.mark.anyio
@pytest.mark.parametrize('mode,reason', [
    ('invalid', 'invalid_configuration'),
    ('refused', 'unavailable'), ('busy', 'busy'), ('protocol', 'protocol_error'),
    ('session-limit-close', 'session_limit'), ('session-limit-frame', 'session_limit'),
])
async def test_unavailable_preview_reports_fixed_status_without_stopping_capture(monkeypatch, mode, reason):
    from websockets.exceptions import ConnectionClosedError
    from websockets.frames import Close

    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')
    if mode == 'invalid':
        monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'wss://private.example/asr')

    class BrokenSocket(Socket):
        async def recv(self):
            if mode == 'busy':
                raise ConnectionClosedError(Close(1013, 'live_preview_busy'), None)
            if mode == 'session-limit-close':
                raise ConnectionClosedError(Close(4409, 'private close detail'), None)
            if mode == 'session-limit-frame':
                return json.dumps({'type': 'error', 'error': 'live session busy'})
            return 'invalid protocol with private content'

    def connect(*args, **kwargs):
        if mode == 'refused':
            raise ConnectionRefusedError('private socket details')
        return BrokenSocket()

    monkeypatch.setattr('utils.local_live_preview.websockets.connect', connect)
    send = AsyncMock()
    preview = LocalLivePreview.from_environment(send)
    preview.feed(b'\x01\x00')
    await preview.task
    await preview.failure_status_task
    assert send.call_args_list == [(({
        'type': 'service_status', 'status': 'stt_failed', 'provider': 'local_live_preview',
        'outcome': 'unavailable', 'reason': reason, 'retryable': False,
    },), {})]
    preview.feed(b'\x02\x00')
    await preview.finish()
    assert preview.pending_bytes == 0


@pytest.mark.anyio
@pytest.mark.parametrize('close_reason,status_reason', [
    ('live_preview_busy', 'busy'),
    ('final_transcription_busy', 'busy'),
    ('live_preview_recovering', 'recovering'),
    ('live_preview_unavailable', 'unavailable'),
    ('private adapter diagnostic', 'unavailable'),
])
async def test_adapter_1013_reason_uses_only_fixed_availability_values(monkeypatch, close_reason, status_reason):
    from websockets.exceptions import ConnectionClosedError
    from websockets.frames import Close

    class UnavailableSocket(Socket):
        async def recv(self):
            raise ConnectionClosedError(Close(1013, close_reason), None)

    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *args, **kwargs: UnavailableSocket())
    send = AsyncMock()
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', send)
    await preview.task
    await preview.failure_status_task
    send.assert_awaited_once_with({
        'type': 'service_status', 'status': 'stt_failed', 'provider': 'local_live_preview',
        'outcome': 'unavailable', 'reason': status_reason, 'retryable': False,
    })
    await preview.finish()


@pytest.mark.anyio
async def test_preview_capacity_failure_reports_once_even_before_adapter_task_starts(monkeypatch):
    send = AsyncMock()
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', send)
    preview.MAX_PENDING_BYTES = 1
    preview.feed(b'\x01\x00')
    preview.feed(b'\x01\x00')
    await preview.failure_status_task
    await preview.finish()
    send.assert_awaited_once()
    assert send.call_args.args[0]['reason'] == 'buffer_full'


def test_final_readiness_requires_enabled_config_and_actual_worker_lock(monkeypatch, tmp_path):
    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(tmp_path))
    assert local_transcription_status.final_status()['status'] == 'unavailable'
    config = tmp_path / 'stt-watch.json'
    config.write_text('{"enabled": false}')
    assert local_transcription_status.final_status()['status'] == 'disabled'
    config.write_text('{"enabled": true}')
    lock = tmp_path / 'services/local-transcripts/.watch.lock'
    lock.parent.mkdir(parents=True)
    lock.touch()
    assert local_transcription_status.final_status()['reason'] == 'worker_stopped'
    with lock.open('r') as worker:
        fcntl.flock(worker, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert local_transcription_status.final_status() == {'status': 'ready', 'reason': None}
    assert local_transcription_status.final_status()['status'] == 'unavailable'


@pytest.mark.parametrize('health,status', [
    ({'ready': True, 'active': False}, 'ready'),
    ({'ready': True, 'active': True}, 'busy'),
    ({'ready': False}, 'unavailable'),
    ({'ready': 'true'}, 'unavailable'),
    ([], 'unavailable'),
])
def test_live_readiness_observes_model_health_without_following_redirects(monkeypatch, health, status):
    from io import BytesIO

    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')
    class Response(BytesIO):
        status = 200
    class Opener:
        def open(self, url, timeout):
            assert url == 'http://127.0.0.1:18090/health' and timeout == 1
            return Response(json.dumps(health).encode())
    def build(*handlers):
        assert handlers[0].proxies == {}
        assert handlers[1].redirect_request(None, None, 302, None, None, 'https://private.example') is None
        return Opener()
    monkeypatch.setattr(local_transcription_status.urllib.request, 'build_opener', build)
    assert local_transcription_status.live_status()['status'] == status


@pytest.mark.parametrize('transport', ['ngrok', 'tailscale'])
def test_profile_status_is_opt_in_and_rejects_external_live_probe(monkeypatch, transport):
    monkeypatch.setenv('OMI_ENV_STAGE', 'offline')
    monkeypatch.delenv('OMI_LOCAL_TRANSPORT', raising=False)
    assert local_transcription_status.local_transcription_status() is None
    monkeypatch.setenv('OMI_LOCAL_TRANSPORT', transport)
    monkeypatch.delenv('OMI_HARNESS_STATE_ROOT', raising=False)
    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'wss://private.example/asr')
    def forbidden(*args, **kwargs):
        raise AssertionError('Invalid endpoint must never reach HTTP')
    monkeypatch.setattr(local_transcription_status.urllib.request, 'build_opener', forbidden)
    result = local_transcription_status.local_transcription_status()
    assert result['live']['status'] == 'unavailable'
    assert result['final']['status'] == 'unavailable'
    assert 'private' not in json.dumps(result)


@pytest.mark.anyio
async def test_connection_failure_does_not_escape_to_wav_capture(monkeypatch):
    def refused(*args, **kwargs):
        raise ConnectionRefusedError()
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', refused)
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', AsyncMock())
    preview.feed(b'\x01\x00')
    await preview.finish()
    assert preview.failed and preview.task.done()
    assert preview.pending_bytes == 0


class StatusSession:
    def __init__(self, uid, sink=None, preview=None):
        self.request = SimpleNamespace(uid=uid)
        self.state = SimpleNamespace(active=True, shutdown_event=asyncio.Event())
        self.capture_sink = sink
        self.local_preview = preview


@pytest.mark.anyio
async def test_paired_listen_pins_capture_with_live_off_until_the_last_session_finishes(monkeypatch, tmp_path):
    monkeypatch.setenv('OMI_LOCAL_TRANSPORT', 'tailscale')
    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(tmp_path))
    monkeypatch.delenv('OMI_LOCAL_LIVE_PREVIEW_URL', raising=False)
    first, second = StatusSession('owner'), StatusSession('owner')
    first.offline_runtime = second.offline_runtime = True
    with (tmp_path / 'provider-capture.lock').open('a') as writer:
        async with registry.registered(first) as admitted:
            assert admitted
            first.outbox_preview_frames = 1
            status = await local_status.snapshot(first.request.uid)
            assert status['capture']['state'] == 'received'
            assert status['live_transcript']['state'] == 'disabled'
            async with registry.registered(second) as concurrent:
                assert concurrent
                assert len(registry._sessions_for(first.request.uid)) == 2
            # Message delivery ends before the sink has finished finalizing.
            registry.unregister(first)
            with pytest.raises(BlockingIOError):
                fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert not registry._sessions_for(first.request.uid)
        fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)


@pytest.mark.anyio
async def test_listen_waits_out_publication_before_registration_and_releases_on_cancel(monkeypatch, tmp_path):
    monkeypatch.setenv('OMI_LOCAL_TRANSPORT', 'ngrok')
    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(tmp_path))
    session = StatusSession('owner')
    session.offline_runtime = True
    attempted, registered = asyncio.Event(), asyncio.Event()
    run_blocking = registry.run_blocking

    async def observe_attempt(*args):
        try:
            return await run_blocking(*args)
        except BlockingIOError:
            attempted.set()
            raise

    async def listen():
        async with registry.registered(session) as admitted:
            assert admitted
            registered.set()
            await asyncio.Event().wait()

    monkeypatch.setattr(registry, 'run_blocking', observe_attempt)
    with (tmp_path / 'provider-capture.lock').open('a') as writer:
        fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)
        task = asyncio.create_task(listen())
        try:
            await asyncio.wait_for(attempted.wait(), timeout=5)
            assert not registry._sessions_for(session.request.uid)
            fcntl.flock(writer, fcntl.LOCK_UN)
            await asyncio.wait_for(registered.wait(), timeout=5)
            assert registry._sessions_for(session.request.uid) == [session]
        finally:
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
        assert not registry._sessions_for(session.request.uid)
        fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)


@pytest.mark.anyio
async def test_cancel_during_wav_finalize_keeps_paired_capture_pinned(monkeypatch, tmp_path):
    monkeypatch.setenv('OMI_LOCAL_TRANSPORT', 'tailscale')
    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(tmp_path))
    started = asyncio.Event()
    finish = threading.Event()
    loop = asyncio.get_running_loop()

    def finalize():
        loop.call_soon_threadsafe(started.set)
        assert finish.wait(timeout=10)

    session = StatusSession('owner', sink=SimpleNamespace(finalize=finalize))
    session.offline_runtime = True

    async def listen():
        async with registry.registered(session) as admitted:
            assert admitted
            registry.unregister(session)
            await registry.finalize_audio_capture(session.capture_sink)

    with (tmp_path / 'provider-capture.lock').open('a') as writer:
        task = asyncio.create_task(listen())
        try:
            await asyncio.wait_for(started.wait(), timeout=5)
            assert not registry._sessions_for(session.request.uid)
            for _ in range(2):
                task.cancel()
                delivered = asyncio.Event()
                loop.call_soon(delivered.set)
                await delivered.wait()
                with pytest.raises(BlockingIOError):
                    fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            finish.set()
            with pytest.raises(asyncio.CancelledError):
                await task
        fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)


@pytest.mark.anyio
async def test_only_paired_offline_listen_requires_a_safe_capture_gate(monkeypatch, tmp_path):
    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(tmp_path))
    (tmp_path / 'provider-capture.lock').symlink_to(tmp_path / 'other')
    session = StatusSession('owner')
    for offline, transport, expected in [(True, 'tailscale', False), (True, 'lan', True), (False, 'lan', True)]:
        monkeypatch.setenv('OMI_LOCAL_TRANSPORT', transport)
        session.offline_runtime = offline
        async with registry.registered(session) as admitted:
            assert admitted is expected
            assert bool(registry._sessions_for(session.request.uid)) is expected
        assert not registry._sessions_for(session.request.uid)
    assert not (tmp_path / 'other').exists()


@pytest.mark.anyio
async def test_local_status_disabled_makes_no_worker_request(monkeypatch):
    monkeypatch.delenv('OMI_LOCAL_LIVE_PREVIEW_URL', raising=False)
    probe = AsyncMock(side_effect=AssertionError('disabled must not probe'))
    monkeypatch.setattr(local_status, '_worker_status', probe)
    assert await local_status.snapshot('synthetic-status-owner') == {
        'backend': 'ready',
        'capture': {'state': 'idle', 'audio_seconds': 0, 'frames_received': 0},
        'live_transcript': {'state': 'disabled', 'updates': 0},
        'diarization': {'state': 'disabled', 'labeled_segments': 0},
    }
    probe.assert_not_called()


@pytest.mark.parametrize('status,body,expected', [
    (200, {'ready': True, 'active': False}, 'ready'),
    (200, {'ready': True, 'active': True}, 'busy'),
    (200, {'ready': True, 'active': False, 'busy': True}, 'busy'),
    (200, {'ready': True, 'active': False, 'busy': False}, 'ready'),
    (200, {'ready': True, 'active': True, 'busy': False}, 'busy'),
    (200, {'ready': True, 'active': False, 'busy': 'false'}, 'unavailable'),
    (200, {'ready': False, 'active': False}, 'unavailable'),
    (200, {'ready': True, 'active': 'false'}, 'unavailable'),
    (200, ['not', 'health'], 'unavailable'),
    (302, {'ready': True, 'active': False}, 'unavailable'),
    (503, {}, 'unavailable'),
    (200, {'oversized': 'x' * 5000}, 'unavailable'),
    (None, None, 'unavailable'),
])
@pytest.mark.anyio
async def test_local_status_probes_only_bounded_loopback_health(monkeypatch, status, body, expected):
    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')
    calls = []

    def respond(request):
        calls.append(request)
        assert str(request.url) == 'http://127.0.0.1:18090/health'
        assert 'authorization' not in request.headers
        if status is None:
            raise httpx.ConnectError('synthetic unavailable')
        return httpx.Response(status, json=body, headers={'location': 'https://example.com/private'})

    async with httpx.AsyncClient(transport=httpx.MockTransport(respond), trust_env=False) as client:
        monkeypatch.setattr(local_status, 'get_local_preview_client', lambda: client)
        result = await local_status.snapshot('synthetic-status-owner')
    assert result['live_transcript'] == {'state': expected, 'updates': 0}
    assert len(calls) == 1


@pytest.mark.anyio
async def test_local_status_invalid_worker_config_is_unavailable_without_network(monkeypatch):
    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://example.com/asr')
    probe = AsyncMock(side_effect=AssertionError('invalid config must not probe'))
    monkeypatch.setattr(local_status, '_worker_status', probe)
    assert (await local_status.snapshot('synthetic-status-owner'))['live_transcript']['state'] == 'unavailable'
    probe.assert_not_called()


@pytest.mark.anyio
async def test_local_status_uses_active_owner_capture_counters(monkeypatch, tmp_path):
    monkeypatch.delenv('OMI_LOCAL_LIVE_PREVIEW_URL', raising=False)
    sink = OfflineAudioCapture(session_id=str(uuid.uuid4()), input_codec='pcm16', source='phone', root=tmp_path)
    other_sink = OfflineAudioCapture(session_id=str(uuid.uuid4()), input_codec='pcm16', source='phone', root=tmp_path)
    owner = StatusSession('synthetic-status-owner', sink)
    other = StatusSession('synthetic-other-owner', other_sink)
    registry.register(owner)
    registry.register(other)
    try:
        other_sink.record_decoded_frame(encoded_bytes=64000, pcm=b'\0\0' * 32000)
        assert (await local_status.snapshot(owner.request.uid))['capture']['state'] == 'waiting_audio'
        sink.record_decoded_frame(encoded_bytes=32000, pcm=b'\0\0' * 16000)
        assert (await local_status.snapshot(owner.request.uid))['capture'] == {
            'state': 'received', 'audio_seconds': 1.0, 'frames_received': 1,
        }
        sink.record_decode_error(encoded_bytes=1)
        assert (await local_status.snapshot(owner.request.uid))['capture'] == {
            'state': 'decode_error', 'audio_seconds': 1.0, 'frames_received': 2,
        }
        owner.state.active = False
        assert (await local_status.snapshot(owner.request.uid))['capture'] == {
            'state': 'idle', 'audio_seconds': 0, 'frames_received': 0,
        }
    finally:
        registry.unregister(owner)
        registry.unregister(other)
        sink.finalize()
        other_sink.finalize()


@pytest.mark.anyio
async def test_local_status_failed_preview_overrides_ready_worker(monkeypatch):
    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')

    def refused(*args, **kwargs):
        raise ConnectionRefusedError()

    monkeypatch.setattr('utils.local_live_preview.websockets.connect', refused)
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', AsyncMock())
    await preview.finish()
    probe = AsyncMock(return_value={'state': 'ready', 'diarization': {'state': 'unknown', 'labeled_segments': 0}})
    monkeypatch.setattr(local_status, '_worker_status', probe)
    owner = StatusSession('synthetic-status-owner', preview=preview)
    registry.register(owner)
    try:
        assert (await local_status.snapshot(owner.request.uid))['live_transcript'] == {'state': 'failed', 'updates': 0}
        probe.assert_not_called()
    finally:
        registry.unregister(owner)


@pytest.mark.anyio
async def test_local_status_reports_actual_preview_updates_and_forgets_closed_session(monkeypatch):
    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')
    socket = Socket()
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *args, **kwargs: socket)
    sent = AsyncMock()
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', sent)
    owner = StatusSession('synthetic-status-owner', preview=preview)
    registry.register(owner)
    probe = AsyncMock(return_value={'state': 'ready', 'diarization': {'state': 'unknown', 'labeled_segments': 0}})
    monkeypatch.setattr(local_status, '_worker_status', probe)
    try:
        preview.feed(b'\0\0' * 320)
        for _ in range(1000):
            await asyncio.sleep(0.001)
            if sent.await_count >= 2:
                break
        assert sent.await_count == 2
        assert (await local_status.snapshot(owner.request.uid))['live_transcript'] == {
            'state': 'streaming', 'updates': 1,
        }
        probe.assert_not_called()
        owner.state.shutdown_event.set()
        assert (await local_status.snapshot(owner.request.uid))['live_transcript'] == {'state': 'ready', 'updates': 0}
        probe.assert_awaited_once()
    finally:
        registry.unregister(owner)
        await preview.finish()


@pytest.mark.anyio
async def test_library_draft_is_owner_scoped_and_disappears_after_stop(monkeypatch, tmp_path):
    monkeypatch.delenv('OMI_LOCAL_LIVE_PREVIEW_URL', raising=False)
    owners = []
    for uid, text in [('synthetic-owner', 'первый черновик'), ('synthetic-other', 'чужая речь')]:
        sink = OfflineAudioCapture(session_id=str(uuid.uuid4()), input_codec='pcm16', source='phone', root=tmp_path)
        sink.record_decoded_frame(encoded_bytes=640, pcm=b'\0\0' * 320)
        segment = PreviewSegment()
        segment.update({'lines': [], 'buffer_transcription': text}, .02)
        preview = SimpleNamespace(segment=segment, updates=1, failed=False)
        owner = StatusSession(uid, sink, preview)
        owners.append(owner)
        registry.register(owner)
    try:
        data = await local_status.preview_snapshot('synthetic-owner')
        assert len(data['sessions']) == 1
        draft = data['sessions'][0]
        assert draft['source'] == 'phone' and draft['codec'] == 'pcm16'
        assert draft['text'] == 'первый черновик' and draft['frames_received'] == 1
        assert draft['segments'][0]['text'] == draft['text'] and draft['revision'] == 1
        assert owners[0].capture_sink.session_id not in json.dumps(data)
        assert 'чужая речь' not in json.dumps(data, ensure_ascii=False)
        status = await local_status.snapshot('synthetic-owner')
        assert 'sessions' not in status and 'text' not in status['live_transcript']
        owners[0].local_preview.segment.update({'lines': [], 'buffer_transcription': 'исправлено'}, .02)
        assert (await local_status.preview_snapshot('synthetic-owner'))['sessions'][0]['text'] == 'исправлено'
        segment = owners[0].local_preview.segment
        segment.update({'lines': [{'start': 0, 'end': .01, 'text': 'а' * 100_000}],
                        'buffer_transcription': 'новая речь'}, .02)
        window = (await local_status.preview_snapshot('synthetic-owner'))['sessions'][0]
        fixed, draft = window['segments']
        assert window['text_truncated'] and len(window['text']) == 100_000
        assert fixed['start'] is None and not fixed['is_draft']
        assert draft['text'] == 'новая речь' and draft['is_draft']
        assert fixed['text'] + ' ' + draft['text'] == window['text']
        assert len(segment.segments[0]['text']) == 100_000
        owners[0].state.shutdown_event.set()
        assert (await local_status.preview_snapshot('synthetic-owner'))['sessions'] == []
    finally:
        for owner in owners:
            registry.unregister(owner)
            owner.capture_sink.finalize()


@pytest.mark.anyio
@pytest.mark.parametrize('source,codec', [('phone', 'pcm16'), ('omi', 'opus'), ('omi', 'opus_fs320'), ('apple_watch', 'pcm16')])
async def test_outbox_owned_library_draft_uses_preview_without_server_wav(monkeypatch, source, codec):
    from utils.local_audio_delivery import initialize_local_capture

    monkeypatch.delenv('OMI_LOCAL_LIVE_PREVIEW_URL', raising=False)

    def owner(uid, text):
        segment = PreviewSegment()
        segment.update({'lines': [], 'buffer_transcription': text}, 1.25)
        session = StatusSession(uid, preview=SimpleNamespace(segment=segment, updates=1, failed=False))
        session.request.source = source
        # Receiver normalization must not erase the original CV1 codec in UI metadata.
        session.request.codec = 'opus' if codec == 'opus_fs320' else codec
        session.original_codec = codec
        session.outbox_preview_only, session.capture_sink = initialize_local_capture(
            offline=True, headers={'x-omi-local-audio-outbox': '1'},
            session_id='synthetic-recording-canary', source=source, codec=codec, sample_rate=16000, channels=1,
        )
        session.outbox_preview_frames = 5
        session.outbox_preview_pcm_bytes = 40000
        assert session.outbox_preview_only is True and session.capture_sink is None
        return session

    current = owner('synthetic-owner', 'текущий черновик')
    other = owner('synthetic-other', 'чужой черновик')
    inactive = owner('synthetic-owner', 'неактивный черновик')
    inactive.state.active = False
    closed = owner('synthetic-owner', 'закрытый черновик')
    closed.state.shutdown_event.set()
    unvalidated = owner('synthetic-owner', 'неподтверждённый черновик')
    unvalidated.outbox_preview_only = False
    sessions = [current, other, inactive, closed, unvalidated]
    for session in sessions:
        registry.register(session)
    try:
        data = await local_status.preview_snapshot('synthetic-owner')
        assert len(data['sessions']) == 1
        draft = data['sessions'][0]
        fields = ('source', 'codec', 'audio_seconds', 'frames_received', 'decode_errors')
        assert {key: draft[key] for key in fields} == {
            'source': source, 'codec': codec, 'audio_seconds': 1.25, 'frames_received': 5, 'decode_errors': 0,
        }
        assert draft['text'] == 'текущий черновик' and draft['segments'][0]['text'] == draft['text']
        assert draft['preview_id'] == current.local_preview.segment.id and draft['revision'] == 1
        encoded = json.dumps(data, ensure_ascii=False)
        assert all(value not in encoded for value in (
            'synthetic-owner', 'synthetic-other', 'synthetic-recording-canary', 'чужой черновик',
            'неактивный черновик', 'закрытый черновик', 'неподтверждённый черновик',
        ))
        current.local_preview.segment.update({'lines': [], 'buffer_transcription': 'исправлено'}, 1.25)
        corrected = (await local_status.preview_snapshot('synthetic-owner'))['sessions'][0]
        assert corrected['text'] == 'исправлено' and corrected['revision'] == 2
        current.local_preview.segment.update({'lines': [], 'buffer_transcription': ''}, 1.25)
        retracted = (await local_status.preview_snapshot('synthetic-owner'))['sessions'][0]
        assert retracted['text'] == '' and retracted['segments'] == [] and retracted['revision'] == 3
        assert retracted['withdrawn']['text'] == 'исправлено'
        current.state.shutdown_event.set()
        assert (await local_status.preview_snapshot('synthetic-owner'))['sessions'] == []
    finally:
        for session in sessions:
            registry.unregister(session)


@pytest.mark.anyio
@pytest.mark.parametrize('capability,expected', [(True, 'pending'), (False, 'disabled'), (None, 'unknown')])
async def test_diarization_requires_explicit_capability_and_real_labels(monkeypatch, capability, expected):
    socket = Socket(config={'diarization': capability}, response={
        'lines': [{'text': 'Synthetic speech', 'speaker': -1, 'start': 0, 'end': .1}], 'buffer_transcription': ''})
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    sent = AsyncMock()
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', sent)
    preview.feed(b'\0\0' * 16000)
    for _ in range(30):
        await asyncio.sleep(0)
        if preview.updates:
            break
    assert preview.updates
    assert preview.diarization_status == {'state': expected, 'labeled_segments': 0}
    owner = StatusSession('synthetic-owner', preview=preview)
    registry.register(owner)
    try:
        assert (await local_status.snapshot(owner.request.uid))['diarization'] == preview.diarization_status
        assert (await local_status.snapshot('different-owner'))['diarization']['labeled_segments'] == 0
        preview._fail('other')
        assert preview.diarization_status['state'] == ('disabled' if capability is False else 'failed')
    finally:
        registry.unregister(owner)
        await preview.finish()


@pytest.mark.anyio
@pytest.mark.parametrize('extra,expected', [
    ({}, 'unknown'), ({'diarization': False}, 'disabled'), ({'diarization': True}, 'ready'),
    ({'diarization': True, 'active': True}, 'busy'),
    ({'diarization': True, 'active': True, 'busy': False, 'session_capacity': 2}, 'ready'),
    ({'diarization': True, 'active': True, 'busy': True, 'session_capacity': 2}, 'busy'),
    ({'diarization': True, 'active': True, 'session_capacity': 2}, 'busy'),
    ({'diarization': True, 'busy': True}, 'busy'),
    ({'diarization': False, 'busy': True}, 'disabled'),
    ({'diarization': {'state': 'ready'}, 'relay': True}, 'ready'),
    ({'diarization': {'state': 'ready'}, 'relay': True, 'active': True, 'busy': False, 'session_capacity': 2}, 'ready'),
    ({'diarization': {'state': 'busy'}, 'relay': True, 'active': False, 'busy': True, 'session_capacity': 2}, 'busy'),
    ({'diarization': {'state': 'labeled'}, 'relay': True}, 'unknown'),
])
async def test_idle_diarization_health_never_claims_inference(monkeypatch, extra, expected):
    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')
    client = httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(
        200, json={'ready': True, 'active': False, **extra})))
    monkeypatch.setattr(local_status, 'get_local_preview_client', lambda: client)
    try:
        data = await local_status.snapshot('synthetic-health-owner')
        assert data['diarization'] == {'state': expected, 'labeled_segments': 0}
        if 'session_capacity' in extra and 'busy' in extra:
            assert data['live_transcript']['state'] == ('busy' if extra['busy'] else 'ready')
    finally:
        await client.aclose()


def test_opted_in_silence_reset_discards_stale_provider_updates_until_speech_resumes():
    segment = PreviewSegment()
    previous = {'text': 'old phrase', 'start': 0, 'end': 1}
    previous_snapshot = {'lines': [previous], 'buffer_transcription': 'old draft'}
    segment.update(previous_snapshot, 2)
    reset = segment.begin_conversation(17)
    assert not reset['segments'] and reset['preview_id'] == segment.id and reset['revision'] == 2
    assert segment.update(previous_snapshot, 19) is None
    segment.resume_after_silence(20)
    new = {'text': 'second phrase', 'start': 20.25, 'end': 21}
    result = segment.update({'lines': [previous, new], 'buffer_transcription': 'old draft fresh'}, 21.5)
    assert [(s['text'], s['start'], s['end']) for s in result['segments']] == [
        ('second phrase', .25, 1), ('fresh', 1, 1.5)]


def _live_voice_models(monkeypatch, analyze):
    """Real matching/projection with synthetic profiles and a controllable model."""
    import sys
    from utils import local_voice_engine

    profiles = {
        'self': {'space': 'fixture', 'name': 'You', 'vectors': [[1., 0.]]},
        'guest': {'space': 'fixture', 'name': 'Guest', 'vectors': [[0., 1.]]},
    }
    store = SimpleNamespace(token='one', profiles=profiles)
    monkeypatch.setitem(sys.modules, 'database.local_voice_profiles', SimpleNamespace(
        snapshot=lambda uid: (store.token, dict(store.profiles)), generation=lambda uid: store.token))
    monkeypatch.setattr(local_voice_engine, 'analyze_clip', analyze)
    return store


async def _next_voice_snapshot(sent, predicate):
    async def receive():
        while True:
            event = await sent.get()
            if event['type'] == 'local_transcript_snapshot' and predicate(event):
                return event
    return await asyncio.wait_for(receive(), 3)


@pytest.mark.anyio
@pytest.mark.parametrize('relay', [False, True])
async def test_live_voice_matches_pcm_independently_and_retracts_contended_labels(monkeypatch, relay):
    import io
    import threading
    import wave
    from utils import local_live_voice

    release = threading.Event()
    durations = []

    def analyze(wav, *, spaces):
        assert spaces == {'fixture'}
        with wave.open(io.BytesIO(wav)) as clip:
            assert (clip.getframerate(), clip.getnchannels(), clip.getsampwidth()) == (16000, 1, 2)
            duration = clip.getnframes() / clip.getframerate()
        durations.append(duration)
        assert release.wait(3)
        turns = [{'start': 0, 'end': 6, 'speaker': 's0', 'embedding': [1., 0.]}]
        if duration >= 12:
            turns.append({'start': 6, 'end': 12, 'speaker': 's1', 'embedding': [0., 1.]})
        if duration >= 18:
            turns.append({'start': 12, 'end': 18, 'speaker': 's2', 'embedding': [0.99, 0.01]})
        return 'fixture', turns

    store = _live_voice_models(monkeypatch, analyze)
    monkeypatch.setenv('OMI_LOCAL_LIVE_PROVIDER_RELAY', str(int(relay)))
    monkeypatch.setenv('OMI_LOCAL_LIVE_PREVIEW_URL', 'ws://127.0.0.1:18090/asr')
    lines = [{'text': 'First turn', 'start': 0, 'end': 6, 'speaker': 0}]
    socket = Socket(config={'diarization': False}, response={'lines': lines, 'buffer_transcription': 'draft'})
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    sent = asyncio.Queue()
    preview = LocalLivePreview.from_environment(sent.put, voice_uid='fixture-owner')
    pcm = b'\x01\x00' * (6 * 16000)
    try:
        preview.feed(pcm)
        initial = await _next_voice_snapshot(sent, lambda s: s['segments'])
        assert not initial['segments'][0]['is_user']  # ASR delivered while the model is blocked.
        release.set()
        identified = await _next_voice_snapshot(sent, lambda s: s['segments'][0]['is_user'])
        owner, draft = identified['segments']
        assert owner['speaker'] is None and owner['speaker_label_source'] == 'auto'
        assert draft['is_draft'] and not draft['is_user'] and 'person_id' not in draft
        lines.append({'text': 'Second turn', 'start': 6, 'end': 12})
        preview.feed(pcm)
        both = await _next_voice_snapshot(sent, lambda s: any(r.get('person_id') == 'guest' for r in s['segments']))
        assert both['segments'][1]['person_name'] == 'Guest'
        lines.append({'text': 'Third turn', 'start': 12, 'end': 18})
        preview.feed(pcm)
        contested = await _next_voice_snapshot(sent, lambda s: len(s['segments']) == 4 and not s['segments'][0]['is_user'])
        assert contested['segments'][0]['id'] == owner['id']
        assert contested['segments'][1]['person_id'] == 'guest'
        assert not contested['segments'][2]['is_user'] and contested['revision'] > both['revision']
        assert durations == [6, 12, 18]

        # A committed deletion retracts even during silence, without another ASR update.
        store.token = 'two'
        store.profiles.clear()
        local_live_voice.invalidate('fixture-owner')
        cleared = await _next_voice_snapshot(sent, lambda s: all('person_id' not in r for r in s['segments']))
        assert not any(r['is_user'] for r in cleared['segments'])
    finally:
        release.set()
        await preview.finish()


@pytest.mark.anyio
async def test_silence_boundary_fences_pending_voice_and_rebases_absolute_audio(monkeypatch):
    import threading
    from utils import local_live_voice

    requested = asyncio.Queue()
    loop = asyncio.get_running_loop()
    release = threading.Event()
    durations = []

    def analyze(wav, *, spaces):
        import io
        import wave
        with wave.open(io.BytesIO(wav)) as clip:
            frames = clip.readframes(clip.getnframes())
        durations.append(len(frames) / 32000)
        loop.call_soon_threadsafe(requested.put_nowait, frames[:2])
        assert release.wait(3)
        return 'fixture', [{'start': 0, 'end': 6, 'speaker': 's', 'embedding': [1., 0.]}]

    store = _live_voice_models(monkeypatch, analyze)
    socket = Socket(response={'lines': [{'text': 'Old', 'start': 0, 'end': 6}], 'buffer_transcription': ''})
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: socket)
    sent = asyncio.Queue()
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', sent.put, voice_uid='fixture-owner')
    try:
        preview.feed(b'\x01\x00' * (6 * 16000))
        assert await asyncio.wait_for(requested.get(), 3) == b'\x01\x00'
        preview.segment.begin_conversation(6)
        preview.feed(b'\x00\x00' * (2 * 16000))
        preview.segment.resume_after_silence(8)
        socket.response['lines'].extend([{'text': 'Straddles the cut', 'start': 5, 'end': 10},
                                         {'text': 'New', 'start': 10, 'end': 14}])
        preview.feed(b'\x02\x00' * (6 * 16000))
        release.set()
        assert await asyncio.wait_for(requested.get(), 3) == b'\x02\x00'
        matched = await _next_voice_snapshot(sent, lambda s: any(r['is_user'] for r in s['segments']))
        straddling, row = matched['segments']
        assert straddling['text'] == 'Straddles the cut' and straddling['start'] == 0
        assert not straddling['is_user'] and 'speaker_label_source' not in straddling
        assert row['text'] == 'New' and (row['start'], row['end']) == (2, 6)
        assert durations == [6, 6]

        # Queue one more job, then delete the profile while it still owns the PCM.
        release.clear()
        preview.feed(b'\x03\x00' * (6 * 16000))
        await asyncio.wait_for(requested.get(), 3)
        store.profiles.clear()
        store.token = 'deleted'
        local_live_voice.invalidate('fixture-owner')
        cleared = await _next_voice_snapshot(sent, lambda s: s['revision'] > matched['revision'] and not s['segments'][-1]['is_user'])
        release.set()
        await preview.finish()
        assert preview.segment.segments == [] and cleared['segments'][-1]['text'] == 'New'
    finally:
        release.set()
        if not preview.task.done():
            await preview.finish()


@pytest.mark.anyio
async def test_slow_live_voice_skips_backlog_and_never_reuses_previous_socket_audio(monkeypatch):
    import io
    import threading
    import wave

    release = threading.Event()
    loop = asyncio.get_running_loop()
    scans = asyncio.Queue()

    def analyze(wav, *, spaces):
        with wave.open(io.BytesIO(wav)) as clip:
            frames = clip.readframes(clip.getnframes())
        loop.call_soon_threadsafe(scans.put_nowait, (len(frames) / 32000, frames[0], frames[-2]))
        assert release.wait(3)
        return 'fixture', [{'start': 0, 'end': len(frames) / 32000, 'speaker': 's', 'embedding': [1., 0.]}]

    _live_voice_models(monkeypatch, analyze)
    monkeypatch.setattr('utils.local_live_preview.websockets.connect', lambda *a, **kw: Socket())
    preview = LocalLivePreview('ws://127.0.0.1:18090/asr', AsyncMock(), voice_uid='fixture-owner')
    reconnect = None
    try:
        frame = lambda n: bytes([n, 0]) * (6 * 16000)
        preview.feed(frame(1))
        assert await asyncio.wait_for(scans.get(), 3) == (6, 1, 1)
        for n in range(2, 8):
            preview.feed(frame(n))
        # While the first job was occupied the backend buffered only the last window.
        assert len(preview.segment.voice.pcm) == 24 * 32000
        release.set()
        assert await asyncio.wait_for(scans.get(), 3) == (24, 4, 7)
        await preview.finish()
        reconnect = LocalLivePreview('ws://127.0.0.1:18090/asr', AsyncMock(), voice_uid='fixture-owner')
        reconnect.feed(frame(8))
        assert await asyncio.wait_for(scans.get(), 3) == (6, 8, 8)
        assert not preview.segment.voice.pcm and not preview.segment.voice.windows
    finally:
        release.set()
        if not preview.task.done():
            await preview.finish()
        if reconnect:
            await reconnect.finish()
