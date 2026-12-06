"""Inbound route surface permitted by the current offline audio stage."""

from __future__ import annotations

import json
import re
from collections.abc import Awaitable, Callable, MutableMapping
from typing import Any

from utils.env_loader import is_offline_runtime

_ALLOWED_HTTP = frozenset(
    {
        ("POST", "/v1/local/audio/parts"),
        ("GET", "/openapi.json"),
        ("GET", "/v1/account/cutover/control"),
        ("GET", "/v1/action-items"),
        ("GET", "/v1/conversations"),
        ("POST", "/v1/local/conversations/search"),
        ("GET", "/v1/local/conversations/classify-categories"),
        ("POST", "/v1/local/conversations/classify-categories"),
        ("POST", "/v1/local/conversations/semantic-search"),
        ("GET", "/v1/local/conversations/chat"),
        ("POST", "/v1/local/conversations/chat"),
        ("GET", "/v1/local/conversations/chat/threads"),
        ("POST", "/v1/local/conversations/chat/threads"),
        ("GET", "/v1/local/archive/recordings"),
        ("POST", "/v1/local/archive/read"),
        ("GET", "/v1/local/memories"),
        ("GET", "/v1/local/folders"),
        ("POST", "/v1/local/folders"),
        ("POST", "/v1/local/folders/reorder"),
        ("POST", "/v1/local/folders/move"),
        ("GET", "/v1/local/people"),
        ("GET", "/v1/local/voice-profiles"),
        ("GET", "/v1/local/voice-index"),
        ("POST", "/v1/local/voice-index"),
        ("POST", "/v1/local/people"),
        ("POST", "/v1/local/action-items"),
        ("GET", "/v1/local/action-items/reminders/schedule"),
        ("GET", "/v1/goals/all"),
        ("POST", "/v1/local/goals"),
        ("GET", "/v1/health"),
        ("GET", "/v1/local/status"),
        ("GET", "/v1/local/preview"),
        ("POST", "/v1/local/library/note-states"),
        ("GET", "/v1/local/processing"),
        ("GET", "/v1/local/processing/live-tuning"),
        ("GET", "/v1/local/processing/summary-settings"),
        ("POST", "/v1/local/processing/summary-settings"),
        ("POST", "/v1/local/processing/live-tuning"),
        ("POST", "/v1/local/processing/save"),
        ("POST", "/v1/local/processing/probe"),
        ("POST", "/v1/local/processing/models"),
        ("POST", "/v1/local/processing/activate"),
        ("HEAD", "/v1/health"),
        ("GET", "/v1/users/available-languages"),
        ("GET", "/v1/users/daily-summaries"),
        ("GET", "/v1/local/daily-recaps/schedule"),
        ("POST", "/v1/local/daily-recaps/schedule"),
        ("POST", "/v1/local/daily-recaps/preview"),
        ("POST", "/v1/local/daily-recaps/generate"),
        ("GET", "/v1/users/me/subscription"),
        ("GET", "/v1/users/people"),
        ("GET", "/v1/users/private-cloud-sync"),
        ("GET", "/v1/users/profile"),
        ("GET", "/v1/users/language"),
        ("PATCH", "/v1/users/language"),
        ("GET", "/v1/users/onboarding"),
        ("GET", "/v1/users/training-data-opt-in"),
        ("GET", "/v1/users/transcription-preferences"),
        ("GET", "/v3/speech-profile"),
        ("PATCH", "/v1/users/onboarding"),
    }
)
_ALLOWED_WEBSOCKETS = frozenset({"/v4/listen"})


def is_offline_http_route_allowed(method: str, path: str) -> bool:
    if method == 'POST' and (
        path == '/v1/local/voice-profiles/{target_id}/samples'
        or re.fullmatch(r'/v1/local/voice-profiles/[A-Za-z0-9_-]{1,128}/samples', path)
        or path == '/v1/local/recordings/{conversation_id}/recognize-voices'
        or re.fullmatch(r'/v1/local/recordings/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/recognize-voices', path)
    ):
        return True
    if method == 'DELETE' and (
        path == '/v1/local/voice-profiles/{target_id}/samples/{sample_id}'
        or re.fullmatch(r'/v1/local/voice-profiles/[A-Za-z0-9_-]{1,128}/samples/[0-9a-f]{64}', path)
        or path == '/v1/local/voice-profiles/{target_id}'
        or re.fullmatch(r'/v1/local/voice-profiles/[A-Za-z0-9_-]{1,128}', path)
    ):
        return True
    if method in {'GET', 'POST'} and (
        path == '/v1/local/conversations/{conversation_id}/memories'
        or re.fullmatch(r'/v1/local/conversations/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/memories', path)
    ):
        return True
    if method == 'POST' and (
        path == '/v1/local/memories/{memory_id}'
        or re.fullmatch(r'/v1/local/memories/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', path)
    ):
        return True
    if method.upper() in {'GET', 'POST', 'DELETE'} and (
        path == '/v1/local/conversations/chat/threads/{thread_id}'
        or re.fullmatch(r'/v1/local/conversations/chat/threads/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', path)
    ):
        return True
    if method.upper() == 'POST' and (
        path == '/v1/local/conversations/{conversation_id}/retry-processing'
        or re.fullmatch(r'/v1/local/conversations/[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}/retry-processing', path)
    ):
        return True
    if method.upper() == 'GET' and (
        path == '/v1/local/goals/{goal_id}' or re.fullmatch(r'/v1/local/goals/[A-Za-z0-9_-]{1,128}', path)
    ):
        return True
    if method.upper() == 'POST' and (
        path in {'/v1/local/goals/{goal_id}/progress', '/v1/local/goals/{goal_id}/lifecycle'}
        or re.fullmatch(r'/v1/local/goals/[A-Za-z0-9_-]{1,128}/(?:progress|lifecycle)', path)
    ):
        return True
    if method.upper() in {'GET', 'POST'} and (
        path in {'/v1/local/conversations/{conversation_id}/regenerate-summary',
                 '/v1/local/conversations/{conversation_id}/summary-jobs'}
        or re.fullmatch(
            r'/v1/local/conversations/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/(?:regenerate-summary|summary-jobs)', path,
        )
    ):
        return True
    if method.upper() in {'GET', 'POST'} and (
        path == '/v1/local/conversations/{conversation_id}/task-suggestions'
        or re.fullmatch(
            r'/v1/local/conversations/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/task-suggestions', path,
        )
    ):
        return True
    if method.upper() in {'GET', 'PATCH'} and (
        path == '/v1/local/action-items/{task_id}' or re.fullmatch(r'/v1/local/action-items/[A-Za-z0-9_-]{1,128}', path)
    ):
        return True
    if method.upper() == 'DELETE' and (
        path == '/v1/local/folders/{folder_id}' or re.fullmatch(r'/v1/local/folders/[A-Za-z0-9_-]{1,128}', path)
    ):
        return True
    if method.upper() == 'PATCH' and (
        path == '/v1/local/folders/{folder_id}' or re.fullmatch(r'/v1/local/folders/[A-Za-z0-9_-]{1,128}', path)
    ):
        return True
    if method.upper() == 'PATCH' and (
        path == '/v1/local/conversations/{conversation_id}/edit'
        or re.fullmatch(r'/v1/local/conversations/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/edit', path)
    ):
        return True
    if method.upper() in {'GET', 'POST'} and (
        path == '/v1/local/conversations/{conversation_id}/chat'
        or re.fullmatch(r'/v1/local/conversations/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/chat', path)
    ):
        return True
    if method.upper() == 'DELETE' and (
        path == '/v1/local/processing/profiles/{profile_id}'
        or re.fullmatch(r'/v1/local/processing/profiles/[A-Za-z0-9_-]{1,64}', path)
    ):
        return True
    if method.upper() == 'GET' and (
        path == '/v1/local/conversations/{conversation_id}/audio'
        or re.fullmatch(r'/v1/local/conversations/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/audio', path)
        or path == '/v1/conversations/{conversation_id}'
        or re.fullmatch(r'/v1/conversations/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', path)
    ):
        return True
    return (method.upper(), path) in _ALLOWED_HTTP


def is_offline_websocket_route_allowed(path: str) -> bool:
    return path in _ALLOWED_WEBSOCKETS


class OfflineRoutePolicyMiddleware:
    """Reject non-allowlisted routes before body, auth, quota or provider code."""

    def __init__(self, app: Callable[..., Awaitable[Any]]) -> None:
        self.app = app

    async def __call__(
        self,
        scope: MutableMapping[str, Any],
        receive: Callable[[], Awaitable[MutableMapping[str, Any]]],
        send: Callable[[MutableMapping[str, Any]], Awaitable[None]],
    ) -> None:
        if not is_offline_runtime() or scope.get("type") not in {"http", "websocket"}:
            await self.app(scope, receive, send)
            return
        path = str(scope.get("path", ""))
        if scope["type"] == "http":
            method = str(scope.get("method", "GET")).upper()
            if is_offline_http_route_allowed(method, path):
                await self.app(scope, receive, send)
                return
            payload = json.dumps(
                {
                    "error": "Route is unavailable in offline runtime",
                    "reason": "offline_route_blocked",
                },
                separators=(",", ":"),
            ).encode()
            await send(
                {
                    "type": "http.response.start",
                    "status": 503,
                    "headers": [(b"content-type", b"application/json"), (b"content-length", str(len(payload)).encode())],
                }
            )
            await send({"type": "http.response.body", "body": payload})
            return
        if is_offline_websocket_route_allowed(path):
            await self.app(scope, receive, send)
            return
        await send({"type": "websocket.close", "code": 1008, "reason": "offline_route_blocked"})
