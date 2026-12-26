"""Resumable, owner-requested recognition of existing recordings."""
import time
from google.cloud import firestore

from database import conversations, local_voice_profiles
from database._client import db, run_transactional
from utils.local_voice_archive import recognize, VoiceArchiveError
from utils.local_voice_engine import VoiceEngineError


def _index(uid):
    return db.collection('users').document(uid).collection('local_settings').document('voice_index')


def status(uid):
    row = _index(uid).get(timeout=5).to_dict() or {}
    return {key: row.get(key, default) for key, default in (
        ('status', 'idle'), ('scanned', 0), ('completed', 0), ('failed', 0))}


@firestore.transactional
def _start(tx, uid, token):
    ref = _index(uid)
    current = ref.get(transaction=tx, timeout=5).to_dict() or {}
    if current.get('status') == 'running':
        return
    tx.set(ref, {'status': 'running', 'generation': token, 'cursor': '', 'scanned': 0,
                 'completed': 0, 'failed': 0, 'attempts': 0, 'due': 0})


def start(uid):
    token = local_voice_profiles.active_generation(uid)
    if not token:
        raise ValueError('voice_profiles_empty')
    run_transactional(db, _start, uid, token)
    return status(uid)


@firestore.transactional
def _advance(tx, ref, cursor, token, outcome):
    row = ref.get(transaction=tx, timeout=5).to_dict() or {}
    if row.get('status') != 'running' or row.get('generation') != token or row.get('cursor') != cursor:
        return
    if outcome == 'retry' and row.get('attempts', 0) < 4:
        attempts = row.get('attempts', 0) + 1
        tx.update(ref, {'attempts': attempts, 'due': time.time() + 15 * 3 ** (attempts - 1)})
        return
    if outcome == 'done':
        tx.update(ref, {'status': 'completed', 'due': 0})
        return
    next_cursor, result = outcome if isinstance(outcome, tuple) else ('', 'failed')
    patch = {'cursor': next_cursor, 'scanned': row.get('scanned', 0) + 1, 'attempts': 0, 'due': 0}
    if result in {'completed', 'failed'}:
        patch[result] = row.get(result, 0) + 1
    tx.update(ref, patch)


def run_one(uid, stopped):
    ref = _index(uid)
    job = ref.get(timeout=5).to_dict() or {}
    if job.get('status') != 'running' or job.get('due', 0) > time.time() or stopped():
        return False
    cursor, token = job.get('cursor', ''), job.get('generation')
    if local_voice_profiles.generation(uid) != token:
        ref.update({'status': 'failed'})
        return False
    collection = db.collection('users').document(uid).collection(conversations.conversations_collection)
    query = collection.order_by('__name__')
    if cursor:
        query = query.start_after({'__name__': collection.document(cursor)})
    docs = list(query.limit(1).stream(timeout=5))
    if not docs:
        run_transactional(db, _advance, ref, cursor, token, 'done')
        return False
    doc = docs[0]
    row = doc.to_dict() or {}
    local = (row.get('external_data') or {}).get('local_transcript') or {}
    result = 'skipped'
    if (local.get('audio_sha256') and not row.get('deleted') and not row.get('is_locked')
            and row.get('status') == 'completed'):
        # A previous automatic or explicit result for this profile generation already covered it.
        if row.get('local_voice_job') != 'ready' or row.get('local_voice_generation') != token:
            try:
                recognize(uid, doc.id, None, expected_token=token, stopped=stopped)
                result = 'completed'
            except local_voice_profiles.VoiceConflict:
                result = 'skipped'
            except VoiceEngineError:
                if job.get('attempts', 0) < 4:
                    run_transactional(db, _advance, ref, cursor, token, 'retry')
                    return False
                result = 'failed'
            except (VoiceArchiveError, ValueError, OSError):
                result = 'failed'
    if not stopped():
        run_transactional(db, _advance, ref, cursor, token, (doc.id, result))
    return True
