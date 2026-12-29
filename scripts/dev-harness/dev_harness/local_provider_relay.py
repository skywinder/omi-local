"""Loopback WLK transport boundary; selected credentials never enter the offline backend."""
import asyncio
from contextlib import contextmanager, suppress
import copy
import fcntl
import json
import os

import httpx
from pathlib import Path
from urllib.parse import urlsplit
from websockets.exceptions import ConnectionClosed

from .local_provider_http import auth_headers, validate_url
from .local_live_translation import LiveTranslator
from . import local_speech_guard


MAX_MESSAGE_BYTES = 16 * 1024 * 1024
DRAIN_SECONDS = 60


class RelayError(ValueError):
    """Content-free provider errors."""


class LiveSessionLimit(RelayError):
    """The upstream Live worker refused admission."""


def port(cfg):
    value = cfg.backend_port + 4
    if not 1024 <= value <= 65535:
        raise RelayError('Live relay port is outside the supported range')
    return value


def url(cfg):
    return f'ws://127.0.0.1:{port(cfg)}/asr'


@contextmanager
def session_gate(cfg, *, exclusive=False):
    """Pin complete sessions, including final upstream drain, across process boundaries."""
    path = cfg.layout.state_root / 'live-provider-session.lock'
    descriptor = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        try:
            fcntl.flock(descriptor, (fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH) | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RelayError('Stop recording and wait for live STT to finish before changing providers') from None
        yield
    finally:
        os.close(descriptor)


def upstream(snapshot, cfg, *, raw=False):
    settings = snapshot['settings']
    endpoint = validate_url(settings['url'], websocket=True)
    if urlsplit(endpoint).hostname in {'127.0.0.1', 'localhost', '::1'} and urlsplit(endpoint).port == port(cfg):
        raise RelayError('Live provider cannot point to its relay')
    diarization = settings.get('diarization') or {}
    if not raw and diarization.get('enabled'):
        return f"ws://127.0.0.1:{diarization['port']}/asr", False
    return endpoint, True


def connect(url, *, key=''):
    # The legacy connector has no environment-proxy support. Redirects must
    # never move audio or Authorization to an endpoint the operator did not choose.
    from websockets.legacy.client import Connect

    class ExplicitEndpointConnect(Connect):
        def handle_redirect(self, uri):
            raise RelayError('Live provider redirects are unsupported')

    return ExplicitEndpointConnect(url, extra_headers=auth_headers(key), open_timeout=5,
                                   close_timeout=2, max_size=MAX_MESSAGE_BYTES, max_queue=8)


def validate_config(raw):
    try:
        value = json.loads(raw)
    except (ValueError, TypeError):
        raise RelayError('Server does not implement the WLK PCM16 preview protocol') from None
    if isinstance(value, dict):
        if value.get('type') == 'error' and value.get('error') == 'live session busy':
            raise LiveSessionLimit()
        if value.get('type') == 'config' and value.get('useAudioWorklet') is True and value.get('enabled') is not False:
            return value
    raise RelayError('Server does not implement the WLK PCM16 preview protocol')


async def probe(snapshot, cfg, *, key='', connector=connect):
    endpoint, _ = upstream(snapshot, cfg, raw=True)
    try:
        async with connector(endpoint, key=key) as socket:
            validate_config(await asyncio.wait_for(socket.recv(), 5))
            # Complete a zero-audio session; readiness must not leave a worker busy.
            await socket.send(b'')
            async with asyncio.timeout(DRAIN_SECONDS):
                async for raw in socket:
                    message = json.loads(raw)
                    if message.get('type') == 'ready_to_stop':
                        return {'ready': True, 'protocol': 'wlk-pcm16'}
                    if message.get('type') == 'error' or message.get('status') == 'error':
                        break
            raise RelayError('Live provider did not acknowledge end of input')
    except Exception:
        raise RelayError('Live provider is unavailable or its streaming protocol is unsupported') from None


def control_frame(raw):
    """Backend-only text frames; never forwarded to the provider."""
    try:
        value = json.loads(raw)
    except (ValueError, TypeError):
        raise RelayError('Live input must be bounded PCM16 binary frames') from None
    if not isinstance(value, dict) or value.get('type') != 'translation':
        raise RelayError('Live input must be bounded PCM16 binary frames')
    return value.get('language'), value.get('other_language'), value.get('revision')


async def relay_session(downstream, snapshot, cfg, *, key='', raw_upstream=False, connector=connect,
                        translation=None, translation_key='', controls=None):
    """Forward authoritative snapshots (plus relay-side translations) and retain upstream until explicit EOF."""
    endpoint, authenticated = upstream(snapshot, cfg, raw=raw_upstream)
    sent_eof = asyncio.Event()
    tasks = []
    tuning = None
    disconnected = False
    eof_ack = False
    latest = None
    mode = local_speech_guard.configured_mode('live')
    # The raw endpoint supplies upstream audio to the independent diarization
    # relay. Its final /asr snapshots go through the guard once.
    guard = None if raw_upstream or mode == local_speech_guard.OFF else local_speech_guard.LiveSpeechGuard(mode)
    evidence_lock = asyncio.Lock()

    async def analyze(pcm, *, final=False):
        if guard is not None:
            async with evidence_lock:
                work = asyncio.create_task(asyncio.to_thread(guard.evidence.feed, pcm, final=final))
                try:
                    await asyncio.shield(work)
                except asyncio.CancelledError:
                    # Thread cancellation cannot interrupt the shared state update.
                    await work
                    raise

    def preview(message, *, final=False):
        if snapshot['settings'].get('preview_mode', 'draft') != 'stable' or final:
            return message
        if not isinstance(message.get('lines'), list):
            return message
        return {**message,
                'lines': [line for line in message['lines']
                          if not isinstance(line, dict) or (not line.get('is_draft')
                              and line.get('start') is not None and line.get('end') is not None)],
                'buffer_transcription': '', 'buffer_diarization': ''}

    async def send(raw):
        nonlocal disconnected
        if not disconnected:
            try:
                await downstream.send_text(raw)
            except Exception:
                disconnected = True

    async def send_tuning_status(status):
        try:
            await asyncio.wait_for(send(json.dumps(status)), 1)
        except TimeoutError:
            pass

    translator = LiveTranslator(translation, translation_key, send=send)
    try:
        async with connector(endpoint, key=key if authenticated else '') as provider:
            try:
                config = validate_config(await asyncio.wait_for(provider.recv(), 5))
            except ConnectionClosed as error:
                if error.rcvd is not None and error.rcvd.code == 4409:
                    raise LiveSessionLimit() from None
                raise
            tuning = controls.attach(snapshot, config) if controls else None
            await send(json.dumps(config))

            async def feed():
                nonlocal disconnected
                try:
                    if tuning:
                        await tuning.ready.wait()
                    while True:
                        # The capture socket owns session lifetime. A CV1 may
                        # stop sending packets during a long quiet interval.
                        event = await downstream.receive()
                        if event['type'] == 'websocket.disconnect':
                            disconnected = True
                            break
                        if isinstance(event.get('text'), str):
                            translator.set_language(*control_frame(event['text']))
                            continue
                        pcm = event.get('bytes')
                        if not isinstance(pcm, bytes) or len(pcm) % 2 or len(pcm) > MAX_MESSAGE_BYTES:
                            raise RelayError('Live input must be bounded PCM16 binary frames')
                        if not pcm:
                            break
                        await analyze(pcm)
                        await provider.send(pcm)
                finally:
                    await analyze(b'', final=True)
                    sent_eof.set()
                    await provider.send(b'')

            async def receive():
                nonlocal eof_ack, latest
                async for message in provider:
                    decoded = json.loads(message)
                    if not isinstance(decoded, dict):
                        raise RelayError('Invalid live provider message')
                    if tuning and tuning.acknowledge(decoded):
                        continue
                    if decoded.get('type') == 'ready_to_stop':
                        if not sent_eof.is_set():
                            raise RelayError('Live provider ended before input completed')
                        # EOF drains the last hypothesis even in stable display mode.
                        if latest is not None and snapshot['settings'].get('preview_mode') == 'stable':
                            await send(json.dumps(translator.annotate(preview(latest, final=True))))
                        eof_ack = True
                        await send(message)
                        return
                    if decoded.get('type') == 'error' or decoded.get('status') == 'error':
                        raise RelayError('Live provider stream failed')
                    # Corrections, retractions, pending buffers, diarization state
                    # and final snapshots all keep their original WLK shape; only
                    # committed lines gain relay-side translations.
                    # Remember text while translation is off so enabling it can
                    # translate the visible snapshot without waiting for speech.
                    if isinstance(decoded.get('lines'), list):
                        if guard is not None:
                            async with evidence_lock:
                                decoded = guard.filter(decoded)
                        latest = decoded
                    await send(json.dumps(translator.annotate(preview(decoded))))
                raise RelayError('Live provider closed without end acknowledgement')

            feeder = asyncio.create_task(feed(), name='provider-relay-feed')
            receiver = asyncio.create_task(receive(), name='provider-relay-receive')
            tasks = [feeder, receiver]
            if tuning:
                tasks.append(asyncio.create_task(tuning.run(provider, snapshot, send_tuning_status), name='live-tuning'))
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
            await asyncio.wait_for(asyncio.shield(receiver), DRAIN_SECONDS)
            if not eof_ack:
                raise RelayError('Live provider final drain failed')
    finally:
        if guard is not None:
            guard.log()
        if tuning:
            controls.detach(tuning)
        await translator.close()
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.wait(tasks, timeout=2)
        for task in tasks:
            if task.done():
                with suppress(Exception, asyncio.CancelledError):
                    task.result()


async def diarization_health(snapshot, cfg, *, key=''):
    endpoint, use_key = upstream(snapshot, cfg)
    parsed = urlsplit(endpoint)
    target = parsed._replace(scheme='https' if parsed.scheme == 'wss' else 'http', path='/health').geturl()
    try:
        async with asyncio.timeout(0.6):
            async with httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=0.5,
                                         headers=auth_headers(key if use_key else '')) as client:
                async with client.stream('GET', target) as response:
                    if response.status_code != 200:
                        return {'state': 'unavailable'}
                    body = bytearray()
                    async for chunk in response.aiter_bytes(chunk_size=4097):
                        body.extend(chunk)
                        if len(body) > 4096:
                            return {'state': 'unavailable'}
                    data = json.loads(body)
        if not isinstance(data, dict) or data.get('ready') is not True:
            return {'state': 'unavailable'}
        diarization = data.get('diarization')
        if type(data.get('active')) is not bool or type(data.get('busy', False)) is not bool:
            return {'state': 'disabled' if diarization is False else 'unknown'}
        capacity = data.get('session_capacity')
        concurrent = type(capacity) is int and capacity > 1 and 'busy' in data
        busy = data.get('busy', False) or (data['active'] and not concurrent)
        state = ('busy' if busy else 'ready') if diarization is True else (
            'disabled' if diarization is False else 'unknown')
        return {'state': state, **({'busy': busy, 'session_capacity': capacity} if concurrent else {})}
    except (TimeoutError, httpx.HTTPError, OSError, ValueError):
        return {'state': 'unavailable'}


def create_app(cfg, *, registry=None, connector=connect, health_probe=diarization_health):
    from fastapi import FastAPI, Request, WebSocket
    from fastapi.responses import JSONResponse
    from .local_live_tuning import Controls
    from .local_providers import SettingsError
    if registry is None:
        from .local_providers import Registry
        registry = Registry(cfg)
    app = FastAPI()
    active = 0
    controls = Controls(cfg, registry)
    app.state.live_controls = controls

    @app.api_route('/tuning', methods=['GET', 'POST'])
    @app.post('/tuning/next-session')
    async def tuning_control(request: Request):
        if (request.client is None or request.client.host not in {'127.0.0.1', '::1'}
                or 'origin' in request.headers or any(name == 'forwarded' or name.startswith('x-forwarded-')
                                                      for name in request.headers)):
            return JSONResponse({'error': 'Loopback only'}, status_code=403)
        try:
            if request.method == 'GET':
                return await controls.read()
            body = await request.json()
            if not isinstance(body, dict):
                raise SettingsError('Expected a settings object.')
            if request.url.path == '/tuning/next-session':
                return await controls.update_next_session(body)
            return await controls.update(body)
        except SettingsError as error:
            return JSONResponse({'error': str(error), 'field': error.field}, status_code=error.status)
        except ValueError:
            return JSONResponse({'error': 'Invalid settings.'}, status_code=400)

    @app.get('/health')
    async def health():
        try:
            snapshot = await asyncio.to_thread(registry.snapshot, 'live')
            diarization = {'state': 'disabled'}
            if snapshot is not None:
                key = await asyncio.to_thread(registry.key, snapshot)
                diarization = await health_probe(snapshot, cfg, key=key)
            availability = {field: diarization[field] for field in ('busy', 'session_capacity') if field in diarization}
            return {'ready': True, 'active': bool(active), 'active_sessions': active,
                    'enabled': snapshot is not None, 'relay': True,
                    'diarization': {'state': diarization['state']}, **availability}
        except Exception:
            return JSONResponse({'ready': False, 'active': bool(active), 'relay': True}, status_code=503)

    async def serve(socket, *, raw=False):
        nonlocal active
        if (socket.client is None or socket.client.host not in {'127.0.0.1', '::1'}
                or 'origin' in socket.headers or any(name == 'forwarded' or name.startswith('x-forwarded-')
                                                    for name in socket.headers)):
            await socket.close(code=1008)
            return
        await socket.accept()
        close_code = 1000
        try:
            with session_gate(cfg):
                active += 1
                try:
                    snapshot = copy.deepcopy(await asyncio.to_thread(registry.snapshot, 'live'))
                    if snapshot is None:
                        await socket.send_json({'type': 'config', 'useAudioWorklet': True,
                                                'enabled': False, 'diarization': False})
                        await socket.close(code=1000)
                        return
                    key = await asyncio.to_thread(registry.key, snapshot)
                    translation = copy.deepcopy(await asyncio.to_thread(registry.snapshot, 'translation'))
                    translation_key = await asyncio.to_thread(registry.key, translation) if translation else ''
                    await relay_session(socket, snapshot, cfg, key=key, raw_upstream=raw, connector=connector,
                                        translation=translation, translation_key=translation_key, controls=controls)
                finally:
                    active -= 1
        except LiveSessionLimit:
            close_code = 4409
        except Exception:
            with suppress(Exception):
                await socket.send_json({'type': 'error', 'code': 'live_provider_failed'})
        finally:
            with suppress(Exception):
                await socket.close(code=close_code)

    @app.websocket('/asr')
    async def asr(socket: WebSocket):
        await serve(socket)

    @app.websocket('/upstream')
    async def raw_asr(socket: WebSocket):
        await serve(socket, raw=True)

    return app


def main():
    import uvicorn
    from . import config, safety
    os.umask(0o077)
    cfg = config.load_config(Path.cwd(), create_layout=False)
    safety.read_and_validate_sentinel(cfg.layout.state_root, repo_root=cfg.repo_root, instance=cfg.instance)
    uvicorn.run(create_app(cfg), host='127.0.0.1', port=port(cfg), access_log=False, log_level='warning')


if __name__ == '__main__':
    main()
