"""Apply recognition after durable archive publication, independently of the WAV importer."""
import asyncio
import fcntl
import logging
import os
from pathlib import Path
import time
from threading import Event, Thread

from google.cloud import firestore
from google.cloud.firestore_v1 import FieldFilter

from database import conversations, local_voice_profiles as profiles
from database._client import db, run_transactional
from utils.local_transport_auth import load_pairing, local_tunnel_enabled

logger = logging.getLogger(__name__)


@firestore.transactional
def _finish(tx, ref, token, revision, status, owner):
    row = ref.get(field_paths=['local_voice_job', 'local_voice_generation', 'local_voice_request_revision', 'local_voice_attempts'],
                  transaction=tx, timeout=5).to_dict() or {}
    if (row.get('local_voice_job') == 'pending' and row.get('local_voice_generation') == token
            and row.get('local_voice_request_revision') == revision):
        if status == 'profiles_changed':
            current = profiles.active_generation(owner, transaction=tx)
            if current:
                tx.update(ref, {'local_voice_generation': current, 'local_voice_attempts': 0,
                                'local_voice_due': time.time() + 15})
                return
            status = firestore.DELETE_FIELD
        attempts = row.get('local_voice_attempts', 0) + 1
        if status == 'retry' and attempts < 5:
            tx.update(ref, {'local_voice_attempts': attempts, 'local_voice_due': time.time() + 15 * 3 ** (attempts - 1)})
        else:
            tx.update(ref, {'local_voice_job': 'unavailable' if status == 'retry' else status,
                            'local_voice_due': firestore.DELETE_FIELD, 'local_voice_attempts': firestore.DELETE_FIELD})


def run_one(stopped):
    from utils.local_voice_archive import recognize, VoiceArchiveError
    from utils.local_voice_engine import VoiceEngineError
    if stopped() or not local_tunnel_enabled():
        return False
    uid = load_pairing()['owner_uid']
    records = db.collection('users').document(uid).collection(conversations.conversations_collection)
    query = records.where(filter=FieldFilter('local_voice_due', '<=', time.time()))
    doc = next(iter(query.select(['local_voice_generation', 'local_voice_request_revision']).limit(1).stream(timeout=5)), None)
    if doc is None:
        return False
    job = doc.to_dict()
    token = job['local_voice_generation']
    revision = job.get('local_voice_request_revision')
    try:
        recognize(uid, doc.id, revision, expected_token=token, stopped=stopped)
        return True  # Publication commits labels and the completion receipt together.
    except profiles.VoiceConflict as error:
        # A manual correction while the model was running should get a fresh snapshot.
        if str(error) == 'voice_source_changed' and revision is None:
            return False
        outcome = 'profiles_changed' if revision is None and str(error) == 'voice_profiles_changed' else 'changed'
    except VoiceEngineError:
        # A Live session can temporarily hold the inference slot.
        outcome = 'retry'
    except VoiceArchiveError as error:
        outcome = 'changed' if error.status == 409 else 'unavailable'
    except (ValueError, OSError):
        outcome = 'unavailable'
    if not stopped():
        run_transactional(db, _finish, doc.reference, token, revision, outcome, uid)
    return True


class ArchiveVoiceWorker:
    def __init__(self):
        self.stop_event = Event()
        self.thread = None

    def start(self):
        if not local_tunnel_enabled():
            return
        self.stop_event = Event()
        self.thread = Thread(target=self._run, args=(self.stop_event,), name='local-archive-voices', daemon=True)
        self.thread.start()

    def _run(self, stop):
        while not stop.is_set():
            try:
                # Native listeners and Compose processes for this owner share the same
                # runtime directory. A process crash automatically releases the lock.
                path = Path(os.environ['OMI_HARNESS_STATE_ROOT']) / '.archive-voice-worker.lock'
                with path.open('a') as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    if run_one(stop.is_set):
                        continue
                    from utils.local_voice_index import run_one as run_index
                    if run_index(load_pairing()['owner_uid'], stop.is_set):
                        continue
            except BlockingIOError:
                pass
            except InterruptedError:
                return
            except Exception:
                logger.warning('Archive voice recognition unavailable')
            stop.wait(10)

    async def stop(self):
        self.stop_event.set()
        if self.thread:
            await asyncio.to_thread(self.thread.join, 2)
