"""Private, revisioned voice exemplars for the paired owner."""
import base64
import json
import struct
import uuid

from google.cloud import firestore

from database import conversations, users
from database._client import db, run_transactional
from utils import encryption


class VoiceConflict(ValueError):
    pass


class ProfileFull(ValueError):
    pass


def _catalog(uid):
    return db.collection('users').document(uid).collection('local_settings').document('voice_profiles')


def _read(data, uid):
    return json.loads(encryption.decrypt(data['payload'], uid)) if data and 'payload' in data else {}


def generation(uid):
    row = _catalog(uid).get(field_paths=['generation'], timeout=5).to_dict() or {}
    return row.get('generation', '')


def active_generation(uid, *, transaction=None):
    row = _catalog(uid).get(field_paths=['generation', 'count'], transaction=transaction, timeout=5).to_dict() or {}
    return row.get('generation') if row.get('count') else None


def person_exists(uid, target):
    return db.collection('users').document(uid).collection('people').document(target).get(
        field_paths=['name'], timeout=5).exists


def _vector(payload):
    if isinstance(payload, dict):
        payload = payload['vector']
    raw = base64.b64decode(payload, validate=True)
    return [n for n, in struct.iter_unpack('<f', raw)]


def snapshot(uid):
    row = _catalog(uid).get(timeout=5).to_dict() or {}
    stored = _read(row, uid)
    names = {p['id']: p['name'] for p in users.get_people_by_ids(uid, [t for t in stored if t != 'self'])}
    names['self'] = 'You'
    return row.get('generation', ''), {
        target: {'space': p['space'], 'name': names[target], 'vectors': [_vector(v) for v in p['samples'].values()]}
        for target, p in stored.items() if target in names
    }


def check_recording(uid, conversation_id, version, transaction):
    ref = db.collection('users').document(uid).collection(conversations.conversations_collection).document(conversation_id)
    doc = ref.get(transaction=transaction, timeout=6)
    if not doc.exists or doc.update_time != version:
        raise VoiceConflict('voice_source_changed')
    return ref, doc.to_dict()


@firestore.transactional
def _change(tx, uid, target, token, sample, conversation_id, version):
    catalog = _catalog(uid)
    raw = catalog.get(transaction=tx, timeout=5).to_dict() or {}
    profiles = _read(raw, uid)
    if sample is None:
        if profiles.pop(target, None) is None:
            return 0
        count = 0
    else:
        check_recording(uid, conversation_id, version, tx)
        if target != 'self':
            person = db.collection('users').document(uid).collection('people').document(target)
            if not person.get(transaction=tx, timeout=5).exists:
                raise VoiceConflict('voice_person_unavailable')
        key, space, vector, *source = sample
        profile = profiles.setdefault(target, {'space': space, 'samples': {}})
        samples = profile['samples']
        if profile['space'] != space:
            raise VoiceConflict('voice_profile_model_changed')
        existing = samples.get(key)
        if existing is not None and (not source or isinstance(existing, dict)):
            return len(samples)
        if raw.get('generation', '') != token:
            raise VoiceConflict('voice_profiles_changed')
        if any(key in other['samples'] for name, other in profiles.items() if name != target):
            raise VoiceConflict('voice_sample_already_assigned')
        if existing is None and len(samples) >= 24:
            raise ProfileFull()
        encoded_vector = base64.b64encode(struct.pack(f'<{len(vector)}f', *vector)).decode('ascii')
        samples[key] = ({'vector': encoded_vector, 'conversation_id': conversation_id, 'segment_ids': source[0]}
                        if source else encoded_vector)
        count = len(samples)
    encoded = encryption.encrypt(json.dumps(profiles, separators=(',', ':'), allow_nan=False), uid)
    if len(encoded) > 800_000:
        raise ProfileFull()
    tx.set(catalog, {'generation': uuid.uuid4().hex, 'count': len(profiles), 'payload': encoded})
    return count


def change(uid, target, *, token=None, sample=None, conversation_id=None, version=None):
    return run_transactional(db, _change, uid, target, token, sample, conversation_id, version)


def guard_generation(tx, uid, expected):
    current = _catalog(uid).get(field_paths=['generation'], transaction=tx, timeout=5).to_dict() or {}
    if current.get('generation', '') != expected:
        raise VoiceConflict('voice_profiles_changed')

@firestore.transactional
def _queue(tx, uid, identifier, version, requested, current, token):
    ref, row = check_recording(uid, identifier, version, tx)
    guard_generation(tx, uid, token)
    if row.get('local_voice_generation') == token:
        if (row.get('local_voice_job') == 'ready' and row.get('local_voice_result_revision') == current
                and requested in {current, row.get('local_voice_request_revision')}):
            return row.get('local_voice_matches_count', 0)
        if (row.get('local_voice_job') == 'pending' and requested == current
                and row.get('local_voice_request_revision') in {None, current}):
            return None
    if current != requested:
        raise VoiceConflict('voice_source_changed')
    tx.update(ref, {'local_voice_job': 'pending', 'local_voice_generation': token,
                    'local_voice_due': 0, 'local_voice_request_revision': requested,
                    'local_voice_attempts': firestore.DELETE_FIELD})
    return None


def queue_recognition(uid, identifier, version, requested, current, token):
    return run_transactional(db, _queue, uid, identifier, version, requested, current, token)


def list_samples(uid):
    row = _catalog(uid).get(timeout=5).to_dict() or {}
    profiles = _read(row, uid)
    return {target: [
        {'id': key, **({'conversation_id': value['conversation_id'], 'segment_ids': value['segment_ids']}
                       if isinstance(value, dict) else {})}
        for key, value in profile['samples'].items()
    ] for target, profile in profiles.items()}


@firestore.transactional
def _delete_sample(tx, uid, target, sample_id):
    ref = _catalog(uid)
    row = ref.get(transaction=tx, timeout=5).to_dict() or {}
    profiles = _read(row, uid)
    profile = profiles.get(target)
    if profile is None or sample_id not in profile['samples']:
        raise VoiceConflict('voice_sample_unavailable')
    del profile['samples'][sample_id]
    if not profile['samples']:
        del profiles[target]
    payload = encryption.encrypt(json.dumps(profiles, separators=(',', ':'), allow_nan=False), uid)
    tx.set(ref, {'generation': uuid.uuid4().hex, 'count': len(profiles), 'payload': payload})
    return len(profile['samples'])


def delete_sample(uid, target, sample_id):
    return run_transactional(db, _delete_sample, uid, target, sample_id)
