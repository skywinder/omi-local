"""Paired voice enrollment and explicit archive recognition."""
from typing import Annotated
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Path, Response
from pydantic import BaseModel, Field

from database import local_voice_profiles as catalog
from utils import local_voice_archive as archive
from utils.local_transport_auth import require_paired_owner

router = APIRouter(tags=['local'])
Target = Annotated[str, Path(pattern=r'^[A-Za-z0-9_-]{1,128}$')]


class Source(BaseModel):
    revision: str = Field(pattern=r'^[0-9a-f]{64}$')


class Enrollment(Source):
    conversation_id: UUID
    segment_ids: list[UUID] = Field(min_length=1, max_length=12)


def _run(call, *args):
    from utils.local_voice_engine import VoiceEngineError, VoiceSampleError
    try:
        return call(*args)
    except archive.VoiceArchiveError as error:
        raise HTTPException(error.status, str(error)) from None
    except catalog.VoiceConflict as error:
        raise HTTPException(409, str(error)) from None
    except catalog.ProfileFull:
        raise HTTPException(413, 'voice_profile_full') from None
    except VoiceSampleError:
        raise HTTPException(422, 'voice_sample_unsuitable') from None
    except VoiceEngineError:
        raise HTTPException(503, 'voice_engine_unavailable') from None


@router.get('/v1/local/voice-profiles')
def list_profiles(response: Response, uid: str = Depends(require_paired_owner)):
    response.headers['Cache-Control'] = 'private, no-store'
    _, profiles = catalog.snapshot(uid)
    samples = catalog.list_samples(uid)
    return {'profiles': [{'target_id': k, 'sample_count': len(p['vectors']), 'samples': samples.get(k, [])}
                         for k, p in profiles.items()]}


@router.post('/v1/local/voice-profiles/{target_id}/samples')
def enroll(target_id: Target, body: Enrollment, uid: str = Depends(require_paired_owner)):
    from utils.local_live_voice import invalidate
    count = _run(archive.enroll, uid, target_id, str(body.conversation_id), list(map(str, body.segment_ids)), body.revision)
    invalidate(uid)
    return {'target_id': target_id, 'sample_count': count}


@router.delete('/v1/local/voice-profiles/{target_id}')
def forget(target_id: Target, uid: str = Depends(require_paired_owner)):
    from utils.local_live_voice import invalidate
    _run(catalog.change, uid, target_id)
    invalidate(uid)
    return {'target_id': target_id, 'sample_count': 0}


@router.post('/v1/local/recordings/{conversation_id}/recognize-voices')
def recognize(conversation_id: UUID, body: Source, response: Response, uid: str = Depends(require_paired_owner)):
    matched = _run(archive.request_recognition, uid, str(conversation_id), body.revision)
    if matched is None:
        response.status_code = 202
        return {'status': 'pending'}
    return {'matched_segments': matched}


@router.delete('/v1/local/voice-profiles/{target_id}/samples/{sample_id}')
def delete_sample(target_id: Target, sample_id: str, uid: str = Depends(require_paired_owner)):
    import re
    from utils.local_live_voice import invalidate
    if not re.fullmatch(r'[0-9a-f]{64}', sample_id):
        raise HTTPException(400, 'voice_sample_unavailable')
    count = _run(catalog.delete_sample, uid, target_id, sample_id)
    invalidate(uid)
    return {'target_id': target_id, 'sample_count': count}
