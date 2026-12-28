import asyncio
from contextlib import ExitStack
import threading
from types import SimpleNamespace

from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from fastapi.testclient import TestClient
import pytest

from omi_live import SessionGate, TrackedNativeCalls
from omi_short_preview import live_health, short_hypothesis


def test_shared_worker_health_reports_loaded_diarization_and_draining_slots():
    config = SimpleNamespace(backend='openai-api', diarization=True)
    gate = SimpleNamespace(active_sessions=0, capacity=2)
    engine = SimpleNamespace(diarization_model=None)

    def health():
        return live_health(engine, config, gate, lambda _: {'version': 1})

    assert not health()['ready'] and not health()['diarization']
    engine.diarization_model = object()
    assert health() == {
        'status': 'ok', 'backend': 'openai-api', 'ready': True, 'diarization': True,
        'active': False, 'busy': False, 'session_capacity': 2, 'live_tuning': {'version': 1},
    }
    gate.active_sessions = 1
    assert health()['active'] and not health()['busy']
    gate.active_sessions = 2
    assert health()['busy']
    config.diarization = False
    assert health()['ready'] and not health()['diarization']


def test_short_hypothesis_respects_audio_span_and_preserves_spoken_repeat():
    def word(text, start, end):
        return SimpleNamespace(text=text, start=start, end=end)

    tokens = [
        word('first', 2.0, 2.3),
        word(' again', 3.0, 3.3),
        word(' again', 4.6, 4.9),
        word(' later', 5.0, 5.4),
    ]
    assert short_hypothesis(tokens, 0) == tokens[2:]
    assert short_hypothesis(tokens[1:], 3.3) == tokens[2:]
    assert short_hypothesis(tokens[1:], 4.9) == tokens[3:]
    assert short_hypothesis(tokens, 5.4) == []


@pytest.mark.parametrize('override, capacity', [(None, 2), ('1', 1), ('3', 3), ('4', 4)])
def test_admission_and_reuse(monkeypatch, override, capacity):
    if override is None:
        monkeypatch.delenv('WLK_MAX_SESSIONS', raising=False)
    else:
        monkeypatch.setenv('WLK_MAX_SESSIONS', override)
    gate = SessionGate()
    app = FastAPI()

    async def stream(socket):
        await socket.accept()
        try:
            while pcm := await socket.receive_bytes():
                await socket.send_bytes(pcm)
        except WebSocketDisconnect:
            return
        await socket.send_json({'type': 'ready_to_stop'})

    @app.websocket('/asr')
    async def route(socket: WebSocket):
        await gate.serve(socket, stream)

    def assert_busy(client):
        with client.websocket_connect('/asr') as extra:
            assert extra.receive_json() == {'type': 'error', 'error': 'live session busy'}
            with pytest.raises(WebSocketDisconnect) as stopped:
                extra.receive_json()
            assert stopped.value.code == 4409

    with TestClient(app) as client, ExitStack() as opened:
        sockets = [opened.enter_context(client.websocket_connect('/asr')) for _ in range(capacity - 1)]
        with client.websocket_connect('/asr') as last:
            for index, socket in enumerate([*sockets, last]):
                frame = index.to_bytes(2, 'little')
                socket.send_bytes(frame)
                assert socket.receive_bytes() == frame
            assert_busy(client)
            last.send_bytes(b'')
            assert last.receive_json() == {'type': 'ready_to_stop'}
        for socket in sockets:
            socket.send_bytes(b'continued')
            assert socket.receive_bytes() == b'continued'
        with client.websocket_connect('/asr') as reopened:
            reopened.send_bytes(b'new')
            assert reopened.receive_bytes() == b'new'


@pytest.mark.parametrize('override', ['0', '5', '2.5'])
def test_rejects_invalid_limit(monkeypatch, override):
    monkeypatch.setenv('WLK_MAX_SESSIONS', override)
    with pytest.raises(ValueError, match='integer from 1 to 4'):
        SessionGate()


def test_cancelled_stream_keeps_slot_until_native_inference_finishes(monkeypatch):
    monkeypatch.setenv('WLK_MAX_SESSIONS', '2')

    async def run():
        gate = SessionGate()
        started = threading.Event()
        release = threading.Event()
        first_calls = TrackedNativeCalls()
        second_calls = TrackedNativeCalls()
        draining = asyncio.Event()
        second_waiting = asyncio.Event()
        second_ran = threading.Event()

        def first_inference():
            started.set()
            assert release.wait(3)

        async def first(_socket):
            try:
                await first_calls.run(first_inference)
            finally:
                draining.set()
                await first_calls.drain()

        async def second(_socket):
            second_waiting.set()
            await second_calls.run(second_ran.set)

        first_task = asyncio.create_task(gate.serve(None, first))
        try:
            assert await asyncio.to_thread(started.wait, 2)
            first_task.cancel()
            await draining.wait()
            second_task = asyncio.create_task(gate.serve(None, second))
            await second_waiting.wait()
            assert gate.active == 2
            assert not first_task.done()
            assert not second_ran.is_set()
        finally:
            release.set()
        with pytest.raises(asyncio.CancelledError):
            await first_task
        await second_task
        assert second_ran.is_set()
        assert gate.active == 0

    asyncio.run(asyncio.wait_for(run(), timeout=4))
