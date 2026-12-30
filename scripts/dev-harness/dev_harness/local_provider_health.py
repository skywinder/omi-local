"""Periodic readiness of the selected providers, written for the phone status endpoint.

The stt-worker is the one owned process allowed to reach selected providers, so it
runs the same probe the library's Check button uses and stores only names and
states. The backend reads the file; it never contacts providers itself.
"""
from __future__ import annotations

import time

from .local_provider_probe import probe as default_probe
from .local_providers import MalformedSettings, Registry, SettingsError, read_json
from .local_stt import atomic_json

FILE_NAME = 'provider-health.json'
INTERVAL_SECONDS = 60
REMOTE_KINDS = {'openai-compatible', 'mycelia', 'external', 'whisperlivekit'}
STATES = {'ready': 'ready', 'available': 'available', 'unavailable': 'unavailable', 'misconfigured': 'misconfigured'}


def path(cfg):
    return cfg.layout.state_root / FILE_NAME


def collect(cfg, *, probe=default_probe, now=None):
    registry = Registry(cfg)
    stages = {}
    revision, profiles = registry.health_snapshot()
    for stage, snapshot in profiles.items():
        if snapshot is None:
            stages[stage] = {'status': 'disabled'}
            continue
        entry = {'kind': snapshot['kind'], 'name': snapshot['name']}
        if 'configuration_revision' in snapshot:
            entry['configuration_revision'] = snapshot['configuration_revision']
        if stage == 'summary':
            entry['profile_id'] = snapshot['id']
        if snapshot['kind'] not in REMOTE_KINDS:
            # Local engines are validated by the worker's own preflight at start.
            stages[stage] = {'status': 'ready', **entry}
            continue
        try:
            key = registry.key(snapshot)
        except SettingsError:
            key = ''
        try:
            result = probe(cfg, snapshot, key=key)
            status = STATES.get(result.get('state'), 'unavailable')
            latency = result.get('latency_ms')
            if stage == 'summary' and status == 'ready' and result.get('model'):
                entry.update(model=result['model'], name=result['model'])
        except Exception:  # noqa: BLE001 - a broken probe must not stop transcription.
            status, latency = 'unavailable', None
        stages[stage] = {'status': status, **entry, **({'latency_ms': latency} if type(latency) is int else {})}
    return {'version': 1, 'applied_revision': revision,
            'checked_at': int(time.time() if now is None else now), 'stages': stages}


def _ready_summary_observation(cfg, profile):
    try:
        report = read_json(path(cfg), {})
        entry = report['stages']['summary']
        # Keep backfill eligibility for reachable providers without a model catalogue.
        if (entry['status'] in ('ready', 'available')
                and entry.get('profile_id') == profile['id']
                and entry.get('configuration_revision') == profile.get('configuration_revision')
                and 0 <= time.time() - report['checked_at'] <= 3 * INTERVAL_SECONDS):
            return entry
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        pass
    return None


def observed_summary_ready(cfg, profile):
    return _ready_summary_observation(cfg, profile) is not None


def observed_summary_model(cfg, profile):
    model = (_ready_summary_observation(cfg, profile) or {}).get('model')
    return model if isinstance(model, str) and 0 < len(model) <= 256 and model.isprintable() else None


def write(cfg, report):
    return Registry(cfg).publish_health(report.get('applied_revision'), lambda: atomic_json(path(cfg), report))


def invalidate_live(cfg, recovery):
    """Hide the old observation before publication. Undo on failure under the same lock."""
    try:
        report = read_json(path(cfg))
    except MalformedSettings:
        return  # A malformed cache is already unusable. I/O failures must abort Apply.
    stages = report.get('stages') if isinstance(report, dict) else None
    if isinstance(stages, dict) and 'live' in stages:
        remaining = {name: entry for name, entry in stages.items() if name != 'live'}
        # Directory fsync can fail after atomic_json has replaced the file.
        recovery.callback(atomic_json, path(cfg), report)
        atomic_json(path(cfg), {**report, 'stages': remaining})


class Monitor:
    def __init__(self, cfg, *, interval=INTERVAL_SECONDS, collect=None):
        self.cfg = cfg
        self.interval = interval
        self._collect = collect or (lambda cfg, now: globals()['collect'](cfg, now=now))
        self._last = None

    def tick(self, now=None):
        now = time.time() if now is None else now
        if self._last is not None and now - self._last < self.interval:
            return
        self._last = now
        try:
            if not write(self.cfg, self._collect(self.cfg, now)):
                self._last = None
        except SettingsError as error:
            # A concurrent activation must not stop the transcription worker.
            if error.status == 409:
                self._last = None
        except OSError:
            pass
