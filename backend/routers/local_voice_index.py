"""Paired owner controls for historical speaker recognition."""
from fastapi import APIRouter, Depends, HTTPException
from utils.local_transport_auth import require_paired_owner
from utils.local_voice_index import start, status

router = APIRouter(tags=['local'])


@router.get('/v1/local/voice-index')
def read_voice_index(uid: str = Depends(require_paired_owner)):
    return status(uid)


@router.post('/v1/local/voice-index')
def start_voice_index(uid: str = Depends(require_paired_owner)):
    try:
        return start(uid)
    except ValueError:
        raise HTTPException(409, 'voice_profiles_empty') from None
