import hashlib
import io
import json
import os
import re
import shutil
import sys
import wave
from html.parser import HTMLParser
from pathlib import Path
from types import SimpleNamespace

import httpx
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from dev_harness.local_library import Library, handler


@pytest.fixture
def library(tmp_path):
    folder = tmp_path / 'storage/listen-captures/synthetic-session'
    folder.mkdir(parents=True)
    audio = folder / 'audio.wav'
    with wave.open(str(audio), 'wb') as wav:
        wav.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
        wav.writeframes(b'\0\0' * 48000)
    (folder / 'metadata.json').write_text(json.dumps({
        'status': 'completed', 'started_at': '2026-09-08T08:00:00+00:00',
        'source': 'omi', 'decode_errors': 0, 'uid': 'synthetic-private-owner',
    }))
    result = tmp_path / 'local-transcripts/result'
    result.mkdir(parents=True)
    (result / 'manifest.json').write_text(json.dumps({'audio_sha256': hashlib.sha256(audio.read_bytes()).hexdigest()}))
    (result / 'audio.json').write_text(json.dumps({'segments': [
        {'start': 1, 'end': 2.5, 'text': 'Синтетическая фраза.', 'speaker': 'SPEAKER_00'},
    ]}))
    return Library(tmp_path)


def request(library, path, *, headers=None, method='GET', delete=None, runtime=None, assets=None, http_handler=None,
            payload=''):
    """Exercise the real HTTP handler with in-memory transport; no live server."""
    raw = f'{method} {path} HTTP/1.0\r\n'
    raw += ''.join(f'{k}: {v}\r\n' for k, v in {'Host': '127.0.0.1:20001', **(headers or {})}.items())

    class Socket:
        output = io.BytesIO()

        def makefile(self, *_args):
            return io.BytesIO((raw + '\r\n' + payload).encode())

        def sendall(self, data):
            self.output.write(data)

        def settimeout(self, _seconds):
            pass

    sock = Socket()
    assets = assets or Path(__file__).resolve().parents[3] / 'web-local'
    server_handler = http_handler or handler(library, assets, delete, runtime)
    server_handler(sock, ('127.0.0.1', 1234), SimpleNamespace(server_port=20001))
    head, body = sock.output.getvalue().split(b'\r\n\r\n', 1)
    lines = head.decode().split('\r\n')
    return int(lines[0].split()[1]), dict(line.split(': ', 1) for line in lines[1:]), body


def test_web_summary_uses_the_imported_recording_and_same_origin(library):
    import uuid

    key = 'a' * 64
    old = library.transcripts / 'result'
    folder = old.rename(library.transcripts / key)
    (folder / 'import.json').write_text('{"import":"passed"}')
    seen = []

    def web(identity, body):
        seen.append((identity, body))
        return {'job': None} if body is None else {'state': 'queued'}

    assets = Path(__file__).resolve().parents[3] / 'web-local'
    route = handler(library, assets, summary_jobs=SimpleNamespace(web=web))
    row, = library.scan()
    assert row['summary_editable'] and 'summary_recording' not in row
    path = f"/api/recordings/{row['id']}/summary"
    assert request(library, path, http_handler=route)[0] == 200
    origin = {'Origin': 'http://127.0.0.1:20001', 'Content-Type': 'application/json', 'Content-Length': '2'}
    assert request(library, path, http_handler=route, method='POST', headers=origin, payload='{}')[0] == 403
    assert request(library, path, http_handler=route, method='POST', payload='{}',
                   headers={**origin, 'X-Omiloc-Request': 'summary'})[0] == 200
    expected = str(uuid.uuid5(uuid.NAMESPACE_URL, 'omi-local-stt:' + key))
    assert seen == [(expected, None), (expected, {})]


def test_imported_web_card_keeps_last_legacy_publication_during_another_attempt(library):
    folder = (library.transcripts / 'result').rename(library.transcripts / ('a' * 64))
    audio = folder / 'audio.json'
    source = json.loads(audio.read_text())
    source['structured'] = {'title': 'Original', 'overview': 'First run'}
    audio.write_text(json.dumps(source))
    (folder / 'import.json').write_text('{"import":"passed"}')
    history = folder / 'summary-job.json'
    saved = {'title': 'Published', 'overview': 'Corrected overview'}
    history.write_text(json.dumps({'state': 'processing', 'candidate': {'structured': {'title': 'Unpublished'}},
                                   'published': {'structured': {**saved, 'extra': 'private-field'},
                                                 'provenance': {'model': 'fixture', 'prompt': 'private-field'}}}))
    row, = json.loads(request(library, '/api/recordings')[2])['recordings']
    assert row['summary'] == saved
    detail = json.loads(request(library, '/api/recordings/' + row['id'])[2])
    assert detail['summary'] == saved
    assert detail['processing']['summary'] == {'status': 'ready', 'model': 'fixture'}
    assert 'private-field' not in str(detail) and detail['segments']
    for damaged in ['{', '{"state":"processing","candidate":{"structured":{"title":"Draft","overview":"Draft"}}}']:
        history.write_text(damaged)
        row, = library.scan()
        assert row['status'] == 'ready' and row['summary'] == source['structured']


def test_catalogue_detail_and_audio_seek_are_exact_and_read_only(library):
    before = {p: p.read_bytes() for p in library.captures.parent.parent.rglob('*') if p.is_file()}
    status, headers, body = request(library, '/api/recordings')
    assert status == 200 and headers['Cache-Control'] == 'no-store'
    data = json.loads(body)['recordings']
    assert len(data) == 1 and data[0]['status'] == 'ready'
    assert b'synthetic-session' not in body and b'synthetic-private-owner' not in body
    path = '/api/recordings/' + data[0]['id']
    assert json.loads(request(library, path)[2])['segments'][0]['start'] == 1
    audio = library.get(data[0]['id'])['audio'].read_bytes()
    for value, start, end in [('bytes=32044-64043', 32044, 64043), ('bytes=-16', len(audio)-16, len(audio)-1), ('bytes=0-', 0, len(audio)-1)]:
        status, headers, body = request(library, path + '/audio', headers={'Range': value})
        assert status == 206
        assert headers['Content-Range'] == f'bytes {start}-{end}/{len(audio)}'
        assert body == audio[start:end+1]
    assert request(library, path + '/audio', method='HEAD')[2] == b''
    assert request(library, path + '/audio', headers={'Range': 'bytes=999999-'})[0] == 416
    assert before == {p: p.read_bytes() for p in before}


def test_waiting_upload_is_listed_without_media_until_the_group_is_finished(library):
    groups = library.captures.parent / 'grouped-recordings'
    folder = groups / 'private-group'
    folder.mkdir(parents=True)
    row = {'source': 'phone', 'started_at': '2026-09-08T07:05:00-02:00', 'duration_seconds': 4,
           'origin': {'phone_platform': 'android', 'phone_model': 'Fixture'}}
    progress = folder / 'progress.json'
    progress.write_text(json.dumps({'waiting_for_parts': True, 'waiting_row': row}))
    status, _, body = request(library, '/api/recordings')
    assert status == 200 and b'private-group' not in body
    waiting, saved = json.loads(body)['recordings']
    assert waiting['status'] == 'waiting_for_parts' and waiting['has_audio'] is False
    assert waiting['phone'] == 'Android · Fixture' and waiting['duration'] == 4
    assert library.scan()[0]['id'] == waiting['id']
    for path in ('', '/audio'):
        assert request(library, '/api/recordings/' + waiting['id'] + path)[0] == 404
    # A stale waiting_row is ignored once the producer clears the flag.
    progress.write_text(json.dumps({'waiting_for_parts': False, 'waiting_row': row}))
    assert library.scan() == [saved]


@pytest.mark.parametrize('override', [{'duration_seconds': -1}, {'started_at': 'invalid'}, {'source': []}])
def test_bad_waiting_manifest_keeps_completed_recordings_available(library, override):
    folder = library.captures.parent / 'grouped-recordings' / 'bad-fixture'
    folder.mkdir(parents=True)
    row = {'source': 'omi', 'started_at': '2026-09-08T08:00:00Z', 'duration_seconds': 2, **override}
    (folder / 'progress.json').write_text(json.dumps({'waiting_for_parts': True, 'waiting_row': row}))
    saved, = library.scan()
    assert saved['status'] == 'ready'


def test_note_actions_resolve_an_opaque_token_and_leave_playback_available(library):
    from dev_harness.local_library_notes import NoteConflict

    key = 'e' * 64
    folder = (library.transcripts / 'result').rename(library.transcripts / key)
    (folder / 'import.json').write_text('{"import":"passed"}')
    metadata = {'category': 'work', 'emoji': '💼', 'archived': False, 'starred': True}
    calls = []
    available = True

    def exchange(keys, *, change=None, detail=False):
        calls.append((keys, change))
        if available == 'forbidden':
            httpx.Response(403, request=httpx.Request('POST', 'http://localhost')).raise_for_status()
        if not available:
            raise OSError('Unavailable')
        if 'category' in (change or {}):
            raise NoteConflict()
        metadata.update(change or {})
        card = {'title': 'Renamed on phone'}
        if detail:
            card.update(overview='Fresh published overview', model='Current model')
        return {key: {**metadata, **({'card': card} if change is None else {})}}

    assets = Path(__file__).resolve().parents[3] / 'web-local'
    transcript = SimpleNamespace(read=lambda *_args: ([{'start': 1, 'end': 2, 'text': 'Edited on phone',
                                                          'speaker_name': 'Fixture'}], False))
    route = handler(library, assets, notes=SimpleNamespace(exchange=exchange, transcript=transcript))
    rows = request(library, '/api/recordings', http_handler=route)
    assert key.encode() not in rows[2]
    row, = json.loads(rows[2])['recordings']
    assert row['note'] == metadata and row['summary']['title'] == 'Renamed on phone'
    detail = f"/api/recordings/{row['id']}"
    shown = json.loads(request(library, detail, http_handler=route)[2])
    assert shown['transcript_source'] == 'paired' and shown['segments'][0]['speaker_name'] == 'Fixture'
    assert shown['preview'] == 'Edited on phone'
    assert shown['summary_current'] and shown['summary'] == {'title': 'Renamed on phone', 'overview': 'Fresh published overview'}
    assert shown['processing']['summary'] == {'status': 'ready', 'model': 'Current model'}
    payload = '{"archived":true}'
    headers = {'Origin': 'http://127.0.0.1:20001', 'Content-Type': 'application/json', 'Content-Length': str(len(payload))}
    assert request(library, detail + '/notes', method='PATCH', headers=headers, payload=payload, http_handler=route)[0] == 403
    headers['X-Omiloc-Request'] = 'notes'
    changed = request(library, detail + '/notes', method='PATCH', headers=headers, payload=payload, http_handler=route)
    assert json.loads(changed[2])['note']['archived'] is True
    assert calls[-1] == ([key], {'archived': True})
    payload = '{"category":{"expected":"education","value":"work"}}'
    assert request(library, detail + '/notes', method='PATCH', headers={**headers, 'Content-Length': str(len(payload))},
                   payload=payload, http_handler=route)[0] == 409
    available = False
    status, _, body = request(library, detail, http_handler=route)
    assert status == 200 and json.loads(body)['notes_unavailable']
    assert json.loads(body)['transcript_source'] == 'original'
    assert request(library, detail + '/audio', http_handler=route)[0] == 200

    available = True
    def unreadable(*_args):
        raise ValueError('Source digest mismatch')

    transcript.read = unreadable
    damaged = json.loads(request(library, detail, http_handler=route)[2])
    assert damaged['transcript_source'] == 'unavailable' and not damaged['segments'] and not damaged['preview']
    assert request(library, detail + '/audio', headers={'Range': 'bytes=0-43'}, http_handler=route)[0] == 206
    available = 'forbidden'
    denied = json.loads(request(library, detail, http_handler=route)[2])
    assert denied['notes_unavailable'] and denied['transcript_source'] == 'unavailable' and not denied['segments']


@pytest.mark.parametrize(('source', 'origin', 'expected_source', 'expected_phone'), [
    ('phone', {'phone_platform': 'android', 'phone_model': 'Test Pixel'}, 'Phone microphone', 'Android · Test Pixel'),
    ('phone', {}, 'Phone microphone', ''),
    ('apple_watch', {'phone_platform': 'ios'}, 'Apple Watch', 'iPhone'),
    ('omi', {'phone_platform': 'ios', 'phone_model': 'iPhone Test', 'wearable_name': 'Upstairs'}, 'Omi · Upstairs', 'iPhone Test'),
])
def test_catalogue_and_detail_include_recording_origin(library, source, origin, expected_source, expected_phone):
    metadata_path = library.captures / 'synthetic-session' / 'metadata.json'
    metadata = json.loads(metadata_path.read_text())
    metadata_path.write_text(json.dumps({**metadata, 'source': source, 'origin': origin}))
    record, = json.loads(request(library, '/api/recordings')[2])['recordings']
    detail = json.loads(request(library, f'/api/recordings/{record["id"]}')[2])
    for item in (record, detail):
        assert item['source'] == expected_source
        assert item['phone'] == expected_phone


def test_pipeline_projection_keeps_partial_transcript_and_safe_summary(library):
    folder = library.transcripts / 'result'
    raw = folder / 'audio.json'
    transcript = json.loads(raw.read_text())
    raw.rename(folder / 'asr.json')
    (folder / 'processing.json').write_text(json.dumps({
        'stt': {'status': 'ready', 'provider_name': 'Synthetic STT'},
        'summary': {'status': 'failed', 'provider_name': 'Synthetic LLM', 'api_key': 'must-not-escape'},
    }))
    record = library.scan()[0]
    detail = library.public(library.get(record['id']), detail=True)
    assert detail['status'] == 'failed' and detail['segments'][0]['text'] == transcript['segments'][0]['text']
    assert detail['summary'] is None and 'must-not-escape' not in json.dumps(detail)
    raw.write_text(json.dumps({**transcript, 'structured': {'title': 'Synthetic title', 'overview': 'Synthetic summary'}}))
    (folder / 'processing.json').write_text(json.dumps({'stt': {'status': 'ready'}, 'summary': {'status': 'ready'}}))
    record = library.scan()[0]
    assert record['status'] == 'ready' and record['summary']['title'] == 'Synthetic title'


@pytest.mark.parametrize('headers', [
    {'Host': 'attacker.example:20001'}, {'Host': '127.0.0.1:20000'},
    {'Origin': 'https://attacker.example'}, {'Sec-Fetch-Site': 'cross-site'},
    {'X-Forwarded-For': '127.0.0.1'}, {'Forwarded': 'host=example.ngrok.app'},
])
def test_remote_browser_and_proxy_requests_cannot_read_library(library, headers):
    assert request(library, '/api/recordings', headers=headers)[0] == 403


@pytest.fixture
def web_assets(tmp_path):
    return Path(shutil.copytree(Path(__file__).resolve().parents[3] / 'web-local', tmp_path / 'web-local'))


def page_asset_revision(body):
    class PageMetadata(HTMLParser):
        revision = None

        def handle_starttag(self, tag, attrs):
            attributes = dict(attrs)
            if tag == 'meta' and attributes.get('name') == 'omiloc-assets':
                self.revision = json.loads(attributes['content'])

    document = PageMetadata()
    document.feed(body.decode())
    return document.revision


def test_asset_revision_matches_served_page_and_updates_without_server_restart(library, web_assets):
    server_handler = handler(library, web_assets)

    def get(path, **kwargs):
        return request(library, path, assets=web_assets, http_handler=server_handler, **kwargs)

    status, headers, body = get('/api/assets', headers={
        'Origin': 'http://127.0.0.1:20001', 'Sec-Fetch-Site': 'same-origin',
    })
    initial = json.loads(body)
    assert status == 200 and headers['Cache-Control'] == 'no-store'
    assert set(initial) == {'styles', 'page'}
    assert all(re.fullmatch(r'[0-9a-f]{64}', value) for value in initial.values())

    status, headers, body = get('/')
    assert status == 200 and page_asset_revision(body) == initial
    assert b'__OMILOC_ASSETS__' not in body
    assert headers['Cache-Control'] == 'no-store'
    assert int(headers['Content-Length']) == len(body)
    assert get('/', method='HEAD')[2] == b''

    app = web_assets / 'app.js'
    stamp = app.stat()
    os.utime(app, ns=(stamp.st_atime_ns, stamp.st_mtime_ns + 1_000_000_000))
    assert json.loads(get('/api/assets')[2]) == initial

    style = web_assets / 'style.css'
    style.write_bytes(style.read_bytes() + b'\n/* Synthetic live style edit. */\n')
    styled = json.loads(get('/api/assets')[2])
    assert styled['styles'] != initial['styles'] and styled['page'] == initial['page']
    assert get('/style.css?revision=' + styled['styles'])[2] == style.read_bytes()
    for name in ('index.html', 'app.js', 'i18n.mjs', 'icons.mjs', 'player.mjs', 'live.mjs', 'reload.mjs'):
        previous = json.loads(get('/api/assets')[2])
        asset = web_assets / name
        comment = b'\n<!-- Synthetic content edit. -->\n' if name == 'index.html' else b'\n/* Synthetic content edit. */\n'
        asset.write_bytes(asset.read_bytes() + comment)
        changed = json.loads(get('/api/assets')[2])
        assert changed['page'] != previous['page'], name
        assert changed['styles'] == styled['styles'], name

    for name, mime in (
        ('reload.mjs', 'text/javascript'),
        ('i18n.mjs', 'text/javascript'),
        ('icons.mjs', 'text/javascript'),
        ('assets/chevron.svg', 'image/svg+xml'),
        ('assets/inter-latin-wght-normal.woff2', 'font/woff2'),
        ('assets/inter-cyrillic-wght-normal.woff2', 'font/woff2'),
    ):
        status, headers, body = get('/' + name)
        assert status == 200 and headers['Cache-Control'] == 'no-store'
        assert headers['Content-Type'].startswith(mime)
        assert body == (web_assets / name).read_bytes()


def test_numbered_web_build_is_visible_and_changes_page_revision(library, web_assets, monkeypatch):
    versions = []
    for number in ('1001', '1002'):
        monkeypatch.setenv('OMI_BUILD_NUMBER', number)
        http_handler = handler(library, web_assets)
        status, _, body = request(library, '/', assets=web_assets, http_handler=http_handler)
        assert status == 200 and f'Build {number}'.encode() in body
        metadata = json.loads(request(library, '/api/assets', assets=web_assets, http_handler=http_handler)[2])
        assert metadata == page_asset_revision(body)
        versions.append(metadata)
    assert versions[0]['page'] != versions[1]['page']
    assert versions[0]['styles'] == versions[1]['styles']


def test_page_revision_tracks_the_served_html_when_a_save_overlaps_request(library, web_assets, monkeypatch):
    initial = json.loads(request(library, '/api/assets', assets=web_assets)[2])
    original_read = Path.read_bytes
    index = web_assets / 'index.html'
    saved = False

    def read_then_save(path):
        nonlocal saved
        body = original_read(path)
        if path == index and not saved:
            saved = True
            index.write_bytes(body + b'\n<!-- Synthetic overlapping save. -->\n')
        return body

    monkeypatch.setattr(Path, 'read_bytes', read_then_save)
    status, _, body = request(library, '/', assets=web_assets)
    assert status == 200 and saved
    assert b'Synthetic overlapping save' not in body
    assert page_asset_revision(body) == initial
    assert json.loads(request(library, '/api/assets', assets=web_assets)[2])['page'] != initial['page']


def test_asset_revision_ignores_private_files_and_recovers_from_missing_asset(library, web_assets):
    server_handler = handler(library, web_assets)

    def get(path):
        return request(library, path, assets=web_assets, http_handler=server_handler)

    original = get('/api/assets')[2]
    for name in ('.env', 'private-recording.wav', 'reload.test.mjs'):
        (web_assets / name).write_text('synthetic-private-content')
    (library.transcripts / 'synthetic-private-log.txt').write_text('synthetic-private-content')
    assert get('/api/assets')[2] == original
    for name in ('.env', 'private-recording.wav', 'reload.test.mjs'):
        assert get('/' + name)[0] == 404
    assert b'synthetic-private-content' not in original
    assert str(web_assets).encode() not in original

    module = web_assets / 'reload.mjs'
    content = module.read_bytes()
    module.unlink()
    status, headers, body = get('/api/assets')
    assert status >= 400 and headers['Cache-Control'] == 'no-store'
    assert b'synthetic-private-content' not in body and str(web_assets).encode() not in body
    module.write_bytes(content)
    assert get('/api/assets')[2] == original


@pytest.mark.parametrize('headers', [
    {'Host': 'attacker.example:20001'}, {'Host': '127.0.0.1:20000'},
    {'Origin': 'https://attacker.example'}, {'Sec-Fetch-Site': 'cross-site'},
    {'X-Forwarded-For': '127.0.0.1'}, {'Forwarded': 'host=example.ngrok.app'},
])
def test_asset_revision_rejects_other_origins_and_proxies(library, web_assets, headers):
    status, _, body = request(library, '/api/assets', assets=web_assets, headers=headers)
    assert status == 403 and 'styles' not in json.loads(body)


def test_partial_symlink_missing_and_bad_transcript(library, tmp_path):
    folder = next(library.captures.iterdir())
    part = folder / 'audio.pcm.part'
    part.touch()
    assert library.scan() == []

    part.unlink()
    raw = library.transcripts / 'result/audio.json'
    raw.write_text('{broken')
    assert library.scan()[0]['status'] == 'failed'
    raw.unlink()
    assert library.scan()[0]['status'] == 'unavailable'
    assert request(library, '/api/recordings/../../pairing.json')[0] == 404
    audio = folder / 'audio.wav'
    outside = tmp_path / 'outside.wav'
    audio.rename(outside)
    audio.symlink_to(outside)
    assert library.scan() == []


def test_identical_audio_preserves_shared_transcript_until_last_copy(library, monkeypatch):
    import shutil
    from dev_harness import local_library_delete as deletion
    monkeypatch.setattr(deletion.safety, 'read_and_validate_sentinel', lambda *a, **k: None)
    services = library.captures.parent.parent
    cfg = SimpleNamespace(layout=SimpleNamespace(services_dir=services, state_root=services), repo_root=services, instance='fixture')
    audio = next(library.captures.glob('*/audio.wav'))
    duplicate = library.captures / 'synthetic-copy'
    shutil.copytree(audio.parent, duplicate)
    manifest = library.transcripts / 'result/manifest.json'
    manifest.write_text(json.dumps({**json.loads(manifest.read_text()), 'result_key': 'b' * 64}))
    calls = []
    result = deletion.delete_recording(cfg, audio, delete_database=lambda *a: calls.append(a))
    assert result['shared_transcript_preserved'] and not calls and manifest.exists()
    assert library.scan()[0]['status'] == 'ready'
    deletion.delete_recording(cfg, duplicate / 'audio.wav', delete_database=lambda *a: calls.append(a))
    assert len(calls) == 1 and not manifest.exists()


def test_rescan_forgets_the_id_and_digest_of_an_incomplete_capture(library):
    saved, = library.scan()
    assert library.scan() == [saved]
    audio = library.get(saved['id'])['audio']
    part = audio.with_name('audio.pcm.part')
    part.touch()
    assert library.scan() == []

    # Even if the file stamp is reused, the old transcript must not reappear.
    stamp = audio.stat()
    with audio.open('r+b') as stream:
        stream.seek(44)
        stream.write(b'\1\0')
    os.utime(audio, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    part.unlink()
    restored, = library.scan()
    assert restored['id'] != saved['id']
    assert restored['status'] == 'unavailable'
    assert request(library, '/api/recordings/' + saved['id'])[0] == 404


def test_catalogue_reuses_unchanged_files_but_observes_replacements_and_recovery(library, monkeypatch):
    from dev_harness import local_library

    reads = []
    original = local_library.read_json

    def track(path):
        value = original(path)
        reads.append(path.name)
        return value

    monkeypatch.setattr(local_library, 'read_json', track)
    saved, = library.scan()
    assert sorted(reads) == ['audio.json', 'manifest.json', 'metadata.json']
    reads.clear()
    assert library.scan() == [saved]
    assert not reads

    raw = library.transcripts / 'result/audio.json'
    stamp = raw.stat()
    replacement = raw.with_suffix('.new')
    edited = json.loads(raw.read_text())
    edited['segments'][0]['start'] = 0
    replacement.write_text(json.dumps(edited))
    assert replacement.stat().st_size == stamp.st_size
    os.utime(replacement, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    replacement.replace(raw)
    assert library.scan() == [saved]
    assert library.get(saved['id'])['segments'][0]['start'] == 0
    assert reads == ['audio.json']

    raw.write_text('{')
    assert library.scan()[0]['status'] == 'failed'
    raw.write_text(json.dumps({'segments': [{'start': 0, 'end': 2, 'text': 'Repaired'}]}))
    assert library.scan()[0]['preview'] == 'Repaired'
    manifest = raw.with_name('manifest.json')
    manifest.write_text(json.dumps({'audio_sha256': 'f' * 64}))
    assert library.scan()[0]['status'] == 'unavailable'
    metadata = next(library.captures.glob('*/metadata.json'))
    metadata.write_text('{"status":"recording"}')
    assert library.scan() == []


def test_catalogue_cache_counts_reused_files_and_skips_unstable_reads(tmp_path, monkeypatch):
    from dev_harness import local_library

    first, second = tmp_path / 'first.json', tmp_path / 'second.json'
    first.write_text('{"n":1}')
    second.write_text('{"n":2}')
    cache = local_library._CatalogueFiles({})
    cache.read(first)
    scan = local_library._CatalogueFiles(cache.current, budget=first.stat().st_size)
    assert scan.read(first) == scan.read(first) == {'n': 1}
    assert scan.read(second) == {'n': 2}
    assert list(scan.current) == [first]

    original = local_library.read_json

    def replace_during_read(path):
        value = original(path)
        path.write_text('{"n":100}')
        return value

    monkeypatch.setattr(local_library, 'read_json', replace_during_read)
    scan = local_library._CatalogueFiles({})
    assert scan.read(second) == {'n': 2}
    assert not scan.current
    assert scan.read(second) == {'n': 100}


def test_wave_content_change_does_not_reuse_old_transcript(library):
    record = library.scan()[0]
    audio = library.get(record['id'])['audio']
    with audio.open('r+b') as stream:
        stream.seek(44)
        stream.write(b'\1\0')
    assert library.scan()[0]['status'] == 'unavailable'


def test_delete_requires_explicit_same_origin_request(library):
    record = library.scan()[0]
    path = '/api/recordings/' + record['id']
    deleted = []
    delete = lambda audio: deleted.append(audio) or {'status': 'deleted'}
    assert request(library, path, method='DELETE', delete=delete)[0] == 403
    assert not deleted
    headers = {'Origin': 'http://127.0.0.1:20001', 'X-Omiloc-Request': 'delete'}
    assert request(library, path, method='DELETE', headers=headers, delete=delete)[0] == 200
    assert deleted == [library.get(record['id'])['audio']]


def test_open_folders_uses_only_known_directories(library, monkeypatch):
    from dev_harness import local_library
    calls = []
    monkeypatch.setattr(local_library.sys, 'platform', 'darwin')
    monkeypatch.setattr(local_library.subprocess, 'run', lambda args, **kwargs: calls.append((args, kwargs)))
    headers = {'Origin': 'http://127.0.0.1:20001', 'X-Omiloc-Request': 'open-folder'}
    for name, folder in [('audio', library.captures), ('transcripts', library.transcripts)]:
        status, _, body = request(library, f'/api/folders/{name}/open', method='POST', headers=headers)
        assert status == 200 and json.loads(body) == {'status': 'opened'}
        assert calls[-1][0] == ['/usr/bin/open', '-a', 'Finder', str(folder.resolve())]
        assert calls[-1][1]['check'] and calls[-1][1]['timeout'] == 5
        assert str(folder).encode() not in body
    for name in ['../../private', 'unknown', 'audio/open?path=/tmp']:
        assert request(library, f'/api/folders/{name}/open', method='POST', headers=headers)[0] == 404
    assert request(library, '/api/folders/audio/open')[0] == 404
    assert len(calls) == 2


@pytest.mark.parametrize('override', [
    {'Origin': ''}, {'Origin': 'https://example.com'}, {'Host': 'example.com'},
    {'X-Omiloc-Request': ''}, {'Sec-Fetch-Site': 'cross-site'},
    {'Forwarded': 'host=example.com'}, {'X-Forwarded-Host': '127.0.0.1'},
])
def test_open_folder_rejects_nonlocal_requests(library, monkeypatch, override):
    calls = []
    monkeypatch.setattr(library, 'open_folder', calls.append)
    headers = {'Origin': 'http://127.0.0.1:20001', 'X-Omiloc-Request': 'open-folder', **override}
    assert request(library, '/api/folders/audio/open', method='POST', headers=headers)[0] == 403
    assert calls == []


def test_open_folder_failure_and_timeout_are_reported_without_paths(library, monkeypatch):
    from dev_harness import local_library
    headers = {'Origin': 'http://127.0.0.1:20001', 'X-Omiloc-Request': 'open-folder'}
    monkeypatch.setattr(local_library.sys, 'platform', 'darwin')
    for error, expected in [(OSError('private-path'), 503),
                            (local_library.subprocess.CalledProcessError(1, 'private-path'), 503),
                            (local_library.subprocess.TimeoutExpired('private-path', 5), 504)]:
        def fail(*args, **kwargs):
            raise error
        monkeypatch.setattr(local_library.subprocess, 'run', fail)
        status, _, body = request(library, '/api/folders/audio/open', method='POST', headers=headers)
        assert status == expected and b'private-path' not in body
    calls = []
    monkeypatch.setattr(local_library.subprocess, 'run', lambda *a, **k: calls.append(a))
    library.captures = library.captures.parent / 'missing'
    assert request(library, '/api/folders/audio/open', method='POST', headers=headers)[0] == 503
    assert calls == []


def test_delete_preserves_files_on_db_failure_and_busy_inference(library, monkeypatch):
    import fcntl
    from dev_harness import local_library_delete as deletion
    monkeypatch.setattr(deletion.safety, 'read_and_validate_sentinel', lambda *a, **k: None)
    services = library.captures.parent.parent
    cfg = SimpleNamespace(layout=SimpleNamespace(services_dir=services, state_root=services), repo_root=services, instance='fixture')
    audio = library.get(library.scan()[0]['id'])['audio']
    manifest = library.transcripts / 'result/manifest.json'
    data = json.loads(manifest.read_text())
    data['result_key'] = 'b' * 64
    manifest.write_text(json.dumps(data))
    def unavailable(*_args):
        raise deletion.DeleteError('database unavailable')
    with pytest.raises(deletion.DeleteError, match='database unavailable'):
        deletion.delete_recording(cfg, audio, delete_database=unavailable)
    assert audio.exists() and manifest.exists()
    with (library.transcripts / '.lock').open('w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with pytest.raises(deletion.DeleteError, match='Transcription'):
            deletion.delete_recording(cfg, audio, delete_database=unavailable)
    calls = []
    deletion.delete_recording(cfg, audio, delete_database=lambda *args: calls.append(args))
    assert len(calls) == 1 and calls[0][2] == ['b' * 64]
    assert not audio.exists() and not manifest.exists()
    assert library.scan() == []


@pytest.mark.parametrize('cached', [False, True])
def test_no_speech_result_keeps_audio_available(library, cached):
    raw = library.transcripts / 'result/audio.json'
    if cached:
        raw.write_text(json.dumps({'outcome': 'no_speech', 'segments': []}))
    else:
        raw.unlink()
        key = hashlib.sha256(next(library.captures.iterdir()).name.encode()).hexdigest()
        (library.transcripts / 'watch-queue.json').write_text(json.dumps({key: {'state': 'no_speech'}}))
    data = json.loads(request(library, '/api/recordings')[2])['recordings']
    assert data[0]['status'] == ('no_speech' if cached else 'unavailable')
    path = '/api/recordings/' + data[0]['id']
    assert json.loads(request(library, path)[2])['segments'] == []
    assert request(library, path + '/audio', headers={'Range': 'bytes=0-43'})[0] == 206


def test_changed_wav_does_not_reuse_no_speech_queue_status(library):
    raw = library.transcripts / 'result/audio.json'
    raw.write_text(json.dumps({'outcome': 'no_speech', 'segments': []}))
    folder = next(library.captures.iterdir())
    key = hashlib.sha256(folder.name.encode()).hexdigest()
    (library.transcripts / 'watch-queue.json').write_text(json.dumps({key: {'state': 'no_speech'}}))
    assert library.scan()[0]['status'] == 'no_speech'
    with (folder / 'audio.wav').open('r+b') as audio:
        audio.seek(44)
        audio.write(b'\1\0')
    assert library.scan()[0]['status'] == 'unavailable'


def test_runtime_read_is_same_origin_and_does_not_return_credentials(library, monkeypatch):
    import httpx
    from dev_harness import local_library_runtime as live
    from dev_harness.local_library_runtime import Runtime
    cfg = SimpleNamespace(repo_root=library.captures.parent.parent, backend_port=20000,
                          layout=SimpleNamespace(state_root=library.captures.parent.parent))
    runtime = Runtime(cfg)
    monkeypatch.setattr(live.local_env, 'read_env', lambda _: {'OMI_LOCAL_APP_KEY': 'synthetic-private-key'})
    def serve(req):
        assert req.headers['authorization'] == 'Bearer synthetic-private-key'
        assert str(req.url) == 'http://127.0.0.1:20000/v1/local/preview'
        return httpx.Response(200, json={'backend': 'ready', 'capture': {'state': 'received', 'frames_received': 1},
            'live_transcript': {'state': 'streaming', 'updates': 1},
            'diarization': {'state': 'labeled', 'labeled_segments': 2},
            'sessions': [{'preview_id': 'ephemeral-draft', 'source': 'phone', 'text': 'Синтетический черновик',
                          'segments': [{'text': 'Синтетический черновик'}]}]})
    factory = httpx.Client
    def client(**kwargs):
        assert kwargs['trust_env'] is False and kwargs['follow_redirects'] is False
        return factory(transport=httpx.MockTransport(serve), **kwargs)
    monkeypatch.setattr(live.httpx, 'Client', client)
    monkeypatch.setattr(runtime, '_final', lambda: {'state': 'ready', 'provider': 'Argmax',
        'jobs': dict.fromkeys(('pending', 'processing', 'completed', 'failed', 'no_speech'), 0)})
    status, headers, body = request(library, '/api/runtime', runtime=runtime)
    assert status == 200 and headers['Cache-Control'] == 'no-store'
    data = json.loads(body)
    assert data['sessions'][0]['text'] == 'Синтетический черновик'
    assert data['diarization'] == {'state': 'labeled', 'labeled_segments': 2}
    assert b'synthetic-private-key' not in body
    assert 'Синтетический черновик' not in json.dumps(data['events'], ensure_ascii=False)
    assert data['sessions'][0]['segments'][0]['text'] == 'Синтетический черновик'
    assert runtime.previous['sessions'] == [{'preview_id': 'ephemeral-draft', 'source': 'phone'}]
    for headers in [{'Host': 'attacker.example'}, {'Origin': 'https://attacker.example'},
                    {'X-Forwarded-For': '127.0.0.1'}, {'Sec-Fetch-Site': 'cross-site'}]:
        assert request(library, '/api/runtime', headers=headers, runtime=runtime)[0] == 403
    def disconnected():
        raise httpx.ConnectError('synthetic-private-error')
    monkeypatch.setattr(runtime, '_preview', disconnected)
    runtime.checked_at = 0
    status, _, body = request(library, '/api/runtime', runtime=runtime)
    assert status == 200 and json.loads(body)['backend'] == 'unavailable'
    assert json.loads(body)['sessions'] == []
    assert b'synthetic-private-error' not in body


def test_runtime_final_timeout_preserves_healthy_live_draft(library, monkeypatch):
    import httpx
    from dev_harness import local_library_runtime as live
    cfg = SimpleNamespace(repo_root=library.captures.parent.parent, backend_port=20000,
                          layout=SimpleNamespace(state_root=library.transcripts.parent / 'state'))
    runtime = live.Runtime(cfg)
    settings = {
        'stt-engine.json': {'engine': 'openai-compatible', 'provider_url': 'http://127.0.0.1:10301/v1',
                            'model': 'synthetic-model'},
        'stt-watch.json': {'enabled': True},
        'argmax-stt.json': {'enabled': True, 'port': 10301},
        'live-stt.json': {'provider': 'whisperlivekit'},
    }
    monkeypatch.setattr(runtime, '_settings', lambda name: settings[name])
    monkeypatch.setattr(live.local_env, 'read_env', lambda _: {'OMI_LOCAL_APP_KEY': 'synthetic-private-key'})
    monkeypatch.setattr(live.local_stt_watch, 'read_queue', lambda _: {})
    monkeypatch.setattr(live.local_stt_watch, 'worker_ready', lambda _: True)
    requested = []

    def serve(req):
        requested.append(req.url.path)
        if req.url.path == '/v1/models':
            # A slow final provider must fit inside the live monitor's request budget.
            assert req.extensions['timeout']['read'] == 1
            raise httpx.ReadTimeout('synthetic-private-final-error', request=req)
        assert req.url.path == '/v1/local/preview'
        assert req.extensions['timeout']['read'] == 2
        return httpx.Response(200, json={'backend': 'ready', 'capture': {'state': 'received', 'frames_received': 1},
            'live_transcript': {'state': 'streaming', 'updates': 1},
            'diarization': {'state': 'labeled', 'labeled_segments': 2},
            'sessions': [{'preview_id': 'ephemeral-draft', 'source': 'phone', 'text': 'Синтетический черновик'}]})

    factory = httpx.Client
    monkeypatch.setattr(live.httpx, 'Client', lambda **kwargs:
        factory(transport=httpx.MockTransport(serve), **kwargs))
    status, _, body = request(library, '/api/runtime', runtime=runtime)
    data = json.loads(body)
    assert status == 200 and data['backend'] == 'ready'
    assert data['live_transcript']['state'] == 'streaming'
    assert data['sessions'][0]['text'] == 'Синтетический черновик'
    assert data['diarization'] == {'state': 'labeled', 'labeled_segments': 2}
    assert data['final_stt']['state'] == 'unavailable'
    assert data['final_stt']['provider'] == 'Argmax · WhisperKit'
    assert b'synthetic-private-final-error' not in body
    assert requested == ['/v1/local/preview', '/v1/models']


def test_runtime_journal_observes_final_completion_without_transcript(library):
    from copy import deepcopy
    from dev_harness.local_library_runtime import Runtime
    runtime = Runtime(None)
    current = {'backend': 'ready', 'sessions': [{'source': 'omi', 'preview_id': 'draft', 'text': 'Синтетическая речь'}],
               'capture': {'state': 'received'}, 'live_transcript': {'state': 'streaming', 'updates': 1},
               'final_stt': {'state': 'ready', 'jobs': dict.fromkeys(('pending', 'processing', 'completed', 'failed', 'no_speech'), 0)}}
    runtime._observe(deepcopy(current))
    current['sessions'] = []
    current['final_stt']['jobs']['processing'] = 1
    runtime._observe(deepcopy(current))
    current['final_stt']['jobs'].update(processing=0, completed=1)
    runtime._observe(deepcopy(current))
    messages = [event['message'] for event in runtime.events]
    assert 'Final transcription started.' in messages
    assert 'Final transcript saved to the library.' in messages
    assert 'Синтетическая речь' not in json.dumps(messages, ensure_ascii=False)


# Remote access: an explicit public origin behind Tailscale Serve, with identity.
PUBLIC = 'https://library.example.ts.net:8444'


def public_handler(library, **access):
    from dev_harness.local_library import Access, hash_password
    if 'password' in access:
        access['password_hash'] = hash_password(access.pop('password'), iterations=1000)
    return handler(library, Path(__file__).resolve().parents[3] / 'web-local', None, None, None,
                   access=Access(origin=PUBLIC, **access))


def public(library, path, http_handler, *, method='GET', extra=None, origin=PUBLIC):
    headers = {'Host': 'library.example.ts.net:8444', 'Origin': origin, **(extra or {})}
    return request(library, path, method=method, headers=headers, http_handler=http_handler)


def test_public_origin_is_closed_without_configured_access(library):
    server_handler = handler(library, Path(__file__).resolve().parents[3] / 'web-local')
    assert public(library, '/api/recordings', server_handler)[0] == 403
    assert public(library, '/api/recordings', server_handler, extra={'Tailscale-User-Login': 'me@example.com'})[0] == 403


def test_tailscale_identity_opens_only_the_configured_origin(library):
    server_handler = public_handler(library, logins='Me@example.com')
    ok = {'Tailscale-User-Login': 'me@example.com'}
    assert public(library, '/api/recordings', server_handler, extra=ok)[0] == 200
    assert public(library, '/', server_handler, extra=ok)[0] == 200
    assert public(library, '/api/recordings', server_handler)[0] == 403
    assert public(library, '/api/recordings', server_handler, extra={'Tailscale-User-Login': 'other@example.com'})[0] == 403
    assert public(library, '/api/recordings', server_handler, extra={**ok, 'X-Forwarded-For': '1.2.3.4'})[0] == 403
    assert public(library, '/api/recordings', server_handler, extra=ok, origin='https://attacker.example')[0] == 403
    assert request(library, '/api/recordings', headers={'Host': 'attacker.example:8444', **ok},
                   http_handler=server_handler)[0] == 403
    # Loopback access is unchanged, and identity headers never substitute for it.
    assert request(library, '/api/recordings', http_handler=server_handler)[0] == 200
    assert request(library, '/api/recordings', headers={'Host': '127.0.0.1:20000', **ok}, http_handler=server_handler)[0] == 403


def test_password_login_prompts_and_verifies_constant_format(library):
    import base64
    from dev_harness.local_library import hash_password, verify_password
    server_handler = public_handler(library, user='pk', password='correct horse')
    status, headers, _ = public(library, '/api/recordings', server_handler)
    assert status == 401 and headers['WWW-Authenticate'].startswith('Basic realm=')
    basic = lambda text: {'Authorization': 'Basic ' + base64.b64encode(text.encode()).decode()}
    assert public(library, '/api/recordings', server_handler, extra=basic('pk:correct horse'))[0] == 200
    assert public(library, '/api/recordings', server_handler, extra=basic('pk:wrong'))[0] == 401
    assert public(library, '/api/recordings', server_handler, extra=basic('other:correct horse'))[0] == 401
    assert public(library, '/api/recordings', server_handler, extra={'Authorization': 'Bearer x'})[0] == 401
    digest = hash_password('secret', iterations=1000)
    assert digest.startswith('pbkdf2-sha256:1000:') and '$' not in digest
    assert verify_password(digest, 'secret') and not verify_password(digest, 'secret ')
    assert not verify_password('garbage', 'secret')


def test_mutations_over_public_origin_keep_same_origin_markers(library):
    record = library.scan()[0]
    deleted = []
    from dev_harness.local_library import Access
    server_handler = handler(library, Path(__file__).resolve().parents[3] / 'web-local',
                             lambda audio: deleted.append(audio) or {'status': 'deleted'}, None, None,
                             access=Access(origin=PUBLIC, logins='me@example.com'))
    path = '/api/recordings/' + record['id']
    ok = {'Tailscale-User-Login': 'me@example.com'}
    assert public(library, path, server_handler, method='DELETE', extra=ok)[0] == 403
    assert not deleted
    assert public(library, path, server_handler, method='DELETE', extra={**ok, 'X-Omiloc-Request': 'delete'})[0] == 200
    assert deleted


@pytest.mark.parametrize('removed', ('legacy', 'group-a', 'group-b'))
def test_delete_identical_legacy_and_group_wavs_targets_only_selected_conversation(library, monkeypatch, removed):
    from dev_harness import local_library_delete as deletion
    monkeypatch.setattr(deletion.safety, 'read_and_validate_sentinel', lambda *args, **kwargs: None)
    services = library.captures.parent.parent
    cfg = SimpleNamespace(layout=SimpleNamespace(services_dir=services, state_root=services),
                          repo_root=services, instance='fixture')
    original = next(library.captures.glob('*/audio.wav'))
    result = library.transcripts / 'result'
    base = json.loads((result / 'manifest.json').read_text())
    keys = {'legacy': 'a' * 64, 'group-a': 'b' * 64, 'group-b': 'c' * 64}
    original.parent.rename(library.captures / 'legacy')
    result.rename(library.transcripts / keys['legacy'])
    (library.transcripts / keys['legacy'] / 'manifest.json').write_text(json.dumps({**base, 'result_key': keys['legacy']}))
    for position, name in enumerate(('group-a', 'group-b')):
        folder = library.captures / name
        shutil.copytree(library.captures / 'legacy', folder)
        group = {'recording_id': 'same-run', 'start_sample': position * 48000, 'end_sample': (position + 1) * 48000}
        meta = folder / 'metadata.json'
        meta.write_text(json.dumps({**json.loads(meta.read_text()), 'conversation_group': group}))
        target = library.transcripts / keys[name]
        shutil.copytree(library.transcripts / keys['legacy'], target)
        (target / 'manifest.json').write_text(json.dumps({**base, 'result_key': keys[name], 'conversation_group': group,
                                                          'capture_key': hashlib.sha256(name.encode()).hexdigest()}))
    # Distinct text makes a digest-only cross-link visible through the HTTP catalogue.
    for name, key in keys.items():
        (library.transcripts / key / 'audio.json').write_text(json.dumps({
            'segments': [{'start': 0, 'end': 1, 'text': name}]}))
    status, _, body = request(library, '/api/recordings')
    assert status == 200
    rows = json.loads(body)['recordings']
    assert len(rows) == 3
    for row in rows:
        audio = library.get(row['id'])['audio']
        assert row['preview'] == audio.parent.name
    requests = []
    deletion.delete_recording(cfg, library.captures / removed / 'audio.wav',
                              delete_database=lambda _, digest, ids: requests.append((digest, ids)))
    assert requests == [(base['audio_sha256'], [keys[removed]])]
    for name, key in keys.items():
        assert (library.captures / name / 'audio.wav').is_file() == (name != removed)
        assert (library.transcripts / key / 'manifest.json').is_file() == (name != removed)
