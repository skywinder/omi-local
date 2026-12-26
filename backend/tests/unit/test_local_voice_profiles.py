"""Local speaker enrollment, publication, and durable correction contracts."""
import io
import json
import uuid
import wave
from unittest.mock import MagicMock

import pytest

from utils import local_voice_archive as archive


def segment(start, end, **extra):
    return {'id': str(uuid.uuid4()), 'text': 'Synthetic speech', 'start': start, 'end': end,
            'is_user': False, 'person_id': None, **extra}


def test_selected_audio_and_revision_only_cover_confirmed_recording():
    rows = [segment(0, 2), segment(3, 7), segment(8, 10)]
    original = b'\x01\x00' * 32_000 + b'\x02\x00' * 16_000 + b'\x03\x00' * 64_000 + b'\x04\x00' * 48_000
    with wave.open(io.BytesIO(archive._wav(original))) as wav:
        selected = archive.selected_clip(wav, rows, [s['id'] for s in rows[:2]])
        with wave.open(io.BytesIO(selected)) as clip:
            assert clip.readframes(96_000) == original[:64_000] + original[96_000:224_000]
        with pytest.raises(archive.VoiceArchiveError, match='source_changed'):
            archive.selected_clip(wav, rows, ['missing'])
        with pytest.raises(archive.VoiceArchiveError, match='unsuitable'):
            archive.selected_clip(wav, rows, [rows[0]['id']])
    recording = {'transcript_segments': rows, 'external_data': {'local_transcript': {'audio_sha256': '0' * 64}}}
    rev = archive.with_voice_revision(recording)['external_data']['local_transcript']['voice_revision']
    rows[0]['is_user'] = True
    assert rev != archive.transcript_revision(recording)


def test_profile_transaction_retry_and_fences(monkeypatch):
    from database import local_voice_profiles as catalog
    uid = 'synthetic-test'
    doc, tx = MagicMock(), MagicMock()
    stored = {}
    doc.get.return_value.to_dict.side_effect = lambda: dict(stored)
    tx.set.side_effect = lambda _ref, value: stored.update(value)
    monkeypatch.setattr(catalog, '_catalog', lambda _uid: doc)
    monkeypatch.setattr(catalog, 'check_recording', lambda *args: True)
    monkeypatch.setattr(catalog.users, 'get_people_by_ids', lambda *_: [])
    sample = ('digest', 'test-space', [1., 0.])
    def add(key, token):
        return catalog._change.to_wrap(tx, uid, 'self', token, key, 'recording', 'revision')
    assert add(sample, '') == 1
    assert add(sample, '') == 1
    assert tx.set.call_count == 1
    token, profiles = catalog.snapshot(uid)
    assert profiles == {'self': {'space': 'test-space', 'name': 'You', 'vectors': [[1., 0.]]}}
    assert 'test-space' not in stored['payload'] and 'digest' not in stored['payload']
    assert add(('digest2', 'test-space', [.9, 0.]), token) == 2
    with pytest.raises(catalog.VoiceConflict, match='profiles_changed'):
        add(('late', 'test-space', [1., 0.]), token)
    assert add(None, None) == 0 and catalog.snapshot(uid)[1] == {}
    with pytest.raises(catalog.VoiceConflict):
        add(sample, token)


def test_archive_labels_use_audio_and_reject_unmatched_or_mixed_turns(monkeypatch):
    from utils import local_voice_engine as engine
    rows = [segment(0, 7), segment(7, 14), segment(12, 16)]
    reports = [{'start': 0., 'end': 7., 'speaker': 'first', 'embedding': [1., 0.]},
               {'start': 7., 'end': 15., 'speaker': 'second', 'embedding': [0., 1.]}]
    def fake_engine(wav_bytes, *, spaces):
        assert spaces == {'test-space'}
        return 'test-space', reports
    monkeypatch.setattr(engine, 'analyze_clip', fake_engine)
    profile = {'self': {'space': 'test-space', 'vectors': [[1., 0.]]}}
    with wave.open(io.BytesIO(archive._wav(bytes(16 * 32000)))) as wav:
        result = archive.recognize_wav(wav, rows, profile, lambda: False)
    assert result == {rows[0]['id']: 'self'}


@pytest.mark.parametrize('file_backed', [False, True])
def test_publication_wont_overwrite_manual_assignments_or_checked_raw(tmp_path, monkeypatch, file_backed):
    from database import conversations, local_voice_profiles as catalog
    from utils import local_transcript as transcript
    uid = 'synthetic-owner'
    monkeypatch.setenv('OMI_HARNESS_STATE_ROOT', str(tmp_path))
    manifest = {'audio_sha256': 'a' * 64, 'result_key': 'b' * 64, 'duration_seconds': 30,
                'started_at': '2026-01-01T00:00:00Z', 'source': 'omi', 'profile': {'engine': 'whisperx'},
                'conversation_group': {'start_sample': 0, 'end_sample': 480000}}
    folder = transcript.local_transcript_root() / manifest['result_key']
    folder.mkdir(parents=True)
    original = {'segments': [segment(0., 8.), segment(10., 20.)]}
    path = folder / 'audio.json'
    path.write_text(json.dumps(original))
    (folder / 'manifest.json').write_text(json.dumps(manifest))
    monkeypatch.setattr(transcript, 'GROUPED_INLINE_TRANSCRIPT_BYTES', 1 if file_backed else 1_000_000)
    model = transcript.build_conversation(original, manifest)
    stored = transcript.grouped_import_document(model, manifest, path)
    ref, tx = MagicMock(), MagicMock()
    ref.get.return_value.to_dict.side_effect = lambda: stored.copy()
    tx.update.side_effect = lambda _ref, patch: stored.update(patch)
    monkeypatch.setattr(catalog, 'check_recording', lambda *args: (ref, dict(stored)))
    monkeypatch.setattr(catalog, 'guard_generation', lambda *args: None)
    mock_db = MagicMock()
    mock_db.collection.return_value.document.return_value.collection.return_value.document.return_value = ref
    monkeypatch.setattr(conversations, 'db', mock_db)
    a,b = [s.id for s in model.transcript_segments]
    targets = {a: 'self', b: 'friend'}
    def run():
        return conversations._publish_local_voices.to_wrap(tx, uid, model.id, 'v', 'model', targets, lambda: False)
    assert run() == 2
    def participants():
        return transcript.read_participants(stored['local_voice_participants'], uid)
    assert participants() == {'self': True, 'person_ids': ['friend'], 'unknown': False}
    def read():
        row = conversations._prepare_conversation_for_read(dict(stored), uid)
        return transcript.hydrate_grouped_transcript(row, transcript.local_transcript_root(), uid)['transcript_segments']
    assert [(s['is_user'], s['person_id']) for s in read()] == [(True, None), (False, 'friend')]
    before = {'is_user': True, 'person_id': None}
    cleared = {'is_user': False, 'person_id': None}
    def apply(_ref, patch):
        from google.cloud import firestore
        for k,v in patch.items():
            if v is firestore.DELETE_FIELD:
                stored.pop(k, None)
            else:
                stored[k] = v
    tx.update.side_effect = apply
    assert conversations._patch_local_recording.to_wrap(tx, uid, model.id, 'speaker', {a: before}, cleared, None)[0] == 'ok'
    assert participants() == {'self': False, 'person_ids': ['friend'], 'unknown': True}
    assert run() == 1
    assert [(s['is_user'], s['person_id']) for s in read()] == [(False, None), (False, 'friend')]
    from models.conversation import Conversation
    detail = archive.with_voice_revision({**model.model_dump(), **stored, 'transcript_segments': read()})
    wire = Conversation.model_validate(detail).model_dump(mode='json')
    assert [s['speaker_label_source'] for s in wire['transcript_segments']] == ['manual', 'auto']
    assert 'local_voice_state' not in detail and 'local_voice_state' not in wire
    assert json.loads(path.read_text()) == original


def test_recognition_route_auth_and_status(monkeypatch):
    from fastapi import FastAPI
    from fastapi.testclient import TestClient
    from routers import local_voice_profiles as routes
    from utils.local_transport_auth import require_paired_owner
    app = FastAPI()
    app.include_router(routes.router)
    client = TestClient(app)
    path = '/v1/local/recordings/' + str(uuid.uuid4()) + '/recognize-voices'
    assert client.post(path, json={'revision': 'b' * 64}).status_code in (401, 404)
    app.dependency_overrides[require_paired_owner] = lambda: 'test-owner'
    monkeypatch.setattr(archive, 'request_recognition', lambda *_: 2)
    assert client.post(path, json={'revision': 'b' * 64}).json() == {'matched_segments': 2}
    def changed(*args):
        raise archive.VoiceArchiveError(409, 'voice_source_changed')
    monkeypatch.setattr(archive, 'request_recognition', changed)
    assert client.post(path, json={'revision': 'b' * 64}).status_code == 409


def test_paired_enroll_list_recognize_forget_round_trip(monkeypatch):
    from fastapi import FastAPI
    from fastapi.testclient import TestClient
    from database import conversations, local_voice_profiles as catalog
    from routers import local_voice_profiles as routes
    from utils import local_voice_engine as engine
    from utils.local_transport_auth import require_paired_owner
    uid = 'synthetic-owner'
    recording = str(uuid.uuid4())
    sample = segment(0, 6)
    other = segment(6, 12)
    source = {'transcript_segments': [sample, other], 'external_data': {'local_transcript': {'audio_sha256': 'f' * 64}}}
    revision = archive.transcript_revision(source)
    monkeypatch.setattr(archive, '_source', lambda *_: ('snapshot', source))
    wav = archive._wav(bytes(12 * 32000))
    monkeypatch.setattr(archive, '_open', lambda *_: io.BytesIO(wav))
    def infer(data, *, spaces=None):
        with wave.open(io.BytesIO(data)) as audio:
            seconds = audio.getnframes() / audio.getframerate()
        turns = [{'speaker': 'a', 'start': 0., 'end': 6., 'embedding': [1., 0.]}]
        if seconds > 6:
            assert spaces == {'test-model'}
            turns.append({'speaker': 'b', 'start': 6., 'end': seconds, 'embedding': [0., 1.]})
        return 'test-model', turns
    monkeypatch.setattr(engine, 'analyze_clip', infer)
    doc, tx = MagicMock(), MagicMock()
    stored = {}
    doc.get.return_value.to_dict.side_effect = lambda: dict(stored)
    tx.set.side_effect = lambda _ref, data: stored.update(data)
    monkeypatch.setattr(catalog, '_catalog', lambda _uid: doc)
    monkeypatch.setattr(catalog, 'run_transactional', lambda _db, fn, *args: fn.to_wrap(tx, *args))
    monkeypatch.setattr(catalog, 'check_recording', lambda *_: None)
    monkeypatch.setattr(catalog.users, 'get_people_by_ids', lambda *_: [])
    publish = MagicMock(return_value=1)
    monkeypatch.setattr(conversations, 'publish_local_voice_matches', publish)
    app = FastAPI()
    app.include_router(routes.router)
    app.dependency_overrides[require_paired_owner] = lambda: uid
    client = TestClient(app)
    root = '/v1/local/voice-profiles'
    body = {'conversation_id': recording, 'segment_ids': [sample['id']], 'revision': revision}
    assert client.post(root + '/self/samples', json=body).json() == {'target_id': 'self', 'sample_count': 1}
    assert client.post(root + '/self/samples', json=body).json()['sample_count'] == 1
    profile = client.get(root).json()['profiles'][0]
    assert profile['target_id'] == 'self' and profile['sample_count'] == 1
    assert profile['samples'][0]['conversation_id'] == recording
    assert profile['samples'][0]['segment_ids'] == [sample['id']]
    monkeypatch.setattr(catalog, 'queue_recognition', lambda *_: None)
    queued = client.post('/v1/local/recordings/' + recording + '/recognize-voices', json={'revision': revision})
    assert queued.status_code == 202 and queued.json() == {'status': 'pending'}
    assert archive.recognize(uid, recording, revision) == 1
    assert publish.call_args.args[4] == {sample['id']: 'self'}
    sample_id = profile['samples'][0]['id']
    assert client.delete(root + '/self/samples/' + sample_id).json() == {'target_id': 'self', 'sample_count': 0}
    assert client.delete(root + '/self').json() == {'target_id': 'self', 'sample_count': 0}
    assert client.get(root).json() == {'profiles': []}


def test_new_import_job_survives_temporary_worker_capacity(monkeypatch):
    from utils import local_voice_jobs as jobs
    from utils.local_voice_engine import VoiceEngineError
    mono = MagicMock()
    collection = mono.collection.return_value.document.return_value.collection.return_value
    doc = MagicMock()
    doc.id = 'synthetic-recording'
    doc.to_dict.return_value = {'local_voice_generation': 'a'}
    source = {'local_voice_job': 'pending', 'local_voice_generation': 'a', 'local_voice_due': 0}
    doc.reference.get.return_value.to_dict.side_effect = lambda: source.copy()
    collection.where.return_value.select.return_value.limit.return_value.stream.side_effect = lambda **kwargs: iter([doc])
    tx = MagicMock()
    tx.update.side_effect = lambda _ref, patch: source.update(patch)
    monkeypatch.setattr(jobs, 'db', mono)
    monkeypatch.setattr(jobs, 'run_transactional', lambda db, fn, *args: fn.to_wrap(tx, *args))
    monkeypatch.setattr(jobs, 'local_tunnel_enabled', lambda: True)
    monkeypatch.setattr(jobs, 'load_pairing', lambda: {'owner_uid': 'fixture'})
    infer = MagicMock(side_effect=[VoiceEngineError('busy'), 1])
    monkeypatch.setattr(archive, 'recognize', infer)
    assert jobs.run_one(lambda: False) and source['local_voice_job'] == 'pending'
    assert source['local_voice_attempts'] == 1 and source['local_voice_due'] > 0
    assert jobs.run_one(lambda: False)
    assert tx.update.call_count == 1  # Successful inference publishes its own atomic completion receipt.
    infer.assert_called_with('fixture', doc.id, None, expected_token='a', stopped=infer.call_args.kwargs['stopped'])

    # Enrollment during backoff should rebase only automatic work, never an explicit request.
    infer.side_effect = jobs.profiles.VoiceConflict('voice_profiles_changed')
    current = MagicMock(return_value='b')
    monkeypatch.setattr(jobs.profiles, 'active_generation', current)
    assert jobs.run_one(lambda: False)
    current.assert_called_once_with('fixture', transaction=tx)
    assert source['local_voice_generation'] == 'b' and source['local_voice_attempts'] == 0
    assert source['local_voice_due'] > 0 and source['local_voice_job'] == 'pending'
    assert jobs.run_one(lambda: False) and tx.update.call_count == 2  # Old worker cannot overwrite new job.
    source['local_voice_request_revision'] = 'manual'
    doc.to_dict.return_value = source.copy()
    assert jobs.run_one(lambda: False) and source['local_voice_job'] == 'changed'
    source.update(local_voice_job="pending", local_voice_request_revision=None, local_voice_attempts=0)
    doc.to_dict.return_value = source.copy()
    current.return_value = None
    assert jobs.run_one(lambda: False) and source['local_voice_job'] is jobs.firestore.DELETE_FIELD


def test_duplicate_reruns_share_job_and_fenced_completion_receipt(monkeypatch):
    from database import local_voice_profiles as catalog
    ref, tx = MagicMock(), MagicMock()
    stored = {}
    monkeypatch.setattr(catalog, 'check_recording', lambda *args: (ref, stored.copy()))
    monkeypatch.setattr(catalog, 'guard_generation', lambda *args: None)
    tx.update.side_effect = lambda _ref, fields: stored.update(fields)

    def request(submitted, current):
        return catalog._queue.to_wrap(tx, 'fixture', 'recording', 'version', submitted, current, 'profile-v1')

    assert request('initial', 'initial') is None
    assert request('initial', 'initial') is None
    assert tx.update.call_count == 1
    stored.update(local_voice_job='ready', local_voice_result_revision='after-names', local_voice_matches_count=3)
    assert request('initial', 'after-names') == 3
    assert request('after-names', 'after-names') == 3
    with pytest.raises(catalog.VoiceConflict):
        request('initial', 'manual-edit')
    assert tx.update.call_count == 1


def test_legacy_sample_has_no_source_and_deleting_last_invalidates_generation(monkeypatch):
    from database import local_voice_profiles as catalog
    uid = 'synthetic-owner'
    doc, tx = MagicMock(), MagicMock()
    stored = {}
    doc.get.return_value.to_dict.side_effect = lambda: dict(stored)
    tx.set.side_effect = lambda _ref, data: stored.update(data)
    monkeypatch.setattr(catalog, '_catalog', lambda _uid: doc)
    monkeypatch.setattr(catalog, 'run_transactional', lambda _db, fn, *args: fn.to_wrap(tx, *args))
    monkeypatch.setattr(catalog, 'check_recording', lambda *_: None)
    key = 'a' * 64
    assert catalog.change(uid, 'self', token='', sample=(key, 'space', [1., 0.]),
                          conversation_id='synthetic', version=1) == 1
    previous = stored['generation']
    assert catalog.list_samples(uid) == {'self': [{'id': key}]}
    assert catalog.change(uid, 'self', token=previous, sample=(key, 'space', [1., 0.], ['turn']),
                          conversation_id='synthetic', version=1) == 1
    assert catalog.list_samples(uid) == {'self': [
        {'id': key, 'conversation_id': 'synthetic', 'segment_ids': ['turn']}
    ]}
    previous = stored['generation']
    assert catalog.delete_sample(uid, 'self', key) == 0
    assert stored['count'] == 0 and stored['generation'] != previous
    assert catalog.list_samples(uid) == {}
