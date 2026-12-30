"""Settings operations served exclusively by the library's same-origin admin routes."""
from copy import deepcopy
import re

import httpx

from .local_providers import Registry, SettingsError
from .local_provider_health import REMOTE_KINDS
from .local_provider_probe import probe
from .local_recording_chat import answer_recording, chat_provider, classify_categories, daily_recap, suggest_tasks, propose_memories
from . import local_summary_regeneration


class Settings:
    def __init__(self, cfg):
        self.cfg = cfg
        self.registry = Registry(cfg)

    def read(self):
        return self.registry.read()

    def live_tuning(self, body=None):
        return self._live_tuning_request(body)

    def live_tuning_next_session(self, body):
        return self._live_tuning_request(body, next_session=True)

    def _live_tuning_request(self, body, *, next_session=False):
        from .local_provider_relay import port
        try:
            with httpx.Client(trust_env=False, follow_redirects=False, timeout=8) as client:
                endpoint = f'http://127.0.0.1:{port(self.cfg)}/tuning'
                if next_session:
                    endpoint += '/next-session'
                response = client.get(endpoint) if body is None else client.post(endpoint, json=body)
                data = response.json()
                if response.is_error:
                    raise SettingsError(data.get('error', 'Settings unavailable.'),
                                        status=response.status_code, field=data.get('field'))
                return data
        except SettingsError:
            raise
        except (httpx.HTTPError, ValueError):
            message = ('Save unconfirmed. Refresh settings and check the value.'
                       if body is not None else 'Cannot reach the Live service. Check that it is running.')
            raise SettingsError(message, status=503) from None

    def dispatch(self, method, path, body):
        if not isinstance(body, dict):
            raise SettingsError('Expected a settings object.')
        if method == 'POST':
            if path == '/api/settings/summary-settings':
                return self.registry.summary_settings(body)
            if path == '/api/settings/live-tuning':
                return self.live_tuning(body)
            if path == '/api/settings/save':
                return self.registry.save(body)
            if path == '/api/settings/activate':
                return self.registry.activate(body)
            if path in {'/api/settings/probe', '/api/settings/models'}:
                profile, key = self.registry.draft(body, models=path.endswith('/models'))
                return probe(self.cfg, profile, key=key, models=path.endswith('/models'))
        if method == 'DELETE' and path.startswith('/api/settings/profiles/'):
            return self.registry.delete(path.rsplit('/', 1)[-1], body.get('revision'))
        raise SettingsError('Not found.', status=404)


class Processing(Settings):
    """Paired-phone controls: select prepared engines, edit network adapters only."""

    STAGES = {'live', 'stt', 'diarization', 'summary', 'translation'}
    FIELDS = {
        ('live', 'external'): {'url'},
        ('stt', 'openai-compatible'): {'provider_url', 'model', 'language', 'device', 'diarization_model'},
        ('diarization', 'mycelia'): {'base_url', 'min_speakers', 'max_speakers'},
        ('summary', 'openai-compatible'): {'base_url', 'model', 'reasoning', 'model_source'},
        ('translation', 'openai-compatible'): {'base_url', 'model', 'reasoning'},
    }
    PRIVATE_FIELDS = {'python', 'model_dir', 'library_path', 'assets_path', 'speaker_python', 'speaker_cache'}

    def __init__(self, cfg, summary_jobs=None):
        super().__init__(cfg)
        self.summary_jobs = summary_jobs

    @classmethod
    def can_edit(cls, profile):
        if not isinstance(profile, dict):
            return False
        fields = cls.FIELDS.get((profile.get('stage'), profile.get('kind')))
        settings = profile.get('settings', {})
        return (fields is not None and isinstance(settings, dict) and not set(settings) - fields
                and settings.get('diarization_model', 'none') == 'none'
                and settings.get('model_source', 'profile') == 'profile')

    @classmethod
    def can_probe_saved(cls, profile):
        # Only network adapters. Never start a host executable for a phone check.
        return profile['kind'] in REMOTE_KINDS

    @classmethod
    def public(cls, state):
        result = deepcopy(state)
        result['text_model_profiles_version'] = 1
        for profile in [*result['profiles'], *result['effective'].values()]:
            if profile is None:
                continue
            profile['can_edit'] = cls.can_edit(profile)
            profile['can_probe_saved'] = cls.can_probe_saved(profile)
            settings = profile.get('settings', {})
            for key in cls.PRIVATE_FIELDS:
                settings.pop(key, None)
            if isinstance(settings.get('diarization'), dict):
                settings['diarization'].pop('python', None)
        return result

    def read(self):
        return self.public(self.registry.read())

    def live_tuning(self, body=None):
        result = super().live_tuning(body)
        return {**result, 'supports_live_updates': True}

    def recording_chat_provider(self):
        return chat_provider(self.registry)

    def summary_regeneration_options(self):
        return local_summary_regeneration.options(self.registry)

    def dispatch(self, method, path, body):
        if not isinstance(body, dict):
            raise SettingsError('Expected a settings object.')
        operation = path.removeprefix('/api/processing/')
        if method == 'POST' and operation == 'daily-recap':
            return daily_recap(self.registry, body)
        if method == 'POST' and operation == 'regenerate-summary':
            return local_summary_regeneration.regenerate(self.registry, body)
        if method == 'POST' and self.summary_jobs is not None:
            if operation == 'summary-job':
                return self.summary_jobs.submit(body)
            if operation == 'summary-job-status':
                return self.summary_jobs.status(body) if 'request_id' in body else self.summary_jobs.latest(body)
        if method == 'POST' and operation == 'summary-settings':
            return self.registry.summary_settings(body)
        if method == 'POST' and operation in {'recording-chat', 'archive-chat'}:
            return answer_recording(self.registry, body, archive=operation == 'archive-chat')
        if method == 'POST' and operation == 'classify-categories':
            return classify_categories(self.registry, body)
        if method == 'POST' and operation == 'memory-proposals':
            return propose_memories(self.registry, body)
        if method == 'POST' and operation == 'task-suggestions':
            return suggest_tasks(self.registry, body)
        if method == 'POST' and operation == 'live-tuning':
            # Older paired clients still send a next-stream speaker edit.
            if set(body) == {'revision', 'max_speakers'}:
                return self.live_tuning_next_session(body)
            return self.live_tuning(body)
        if method == 'POST' and operation == 'probe' and set(body) == {'id', 'revision'}:
            profile = self.registry.saved_profile(body['id'], body['revision'])
            if not self.can_probe_saved(profile):
                raise SettingsError('Check this prepared engine on the server.', status=403)
            return probe(self.cfg, profile, key=self.registry.key(profile))
        if method == 'POST' and operation in {'save', 'probe', 'models'}:
            profile = body.get('profile')
            if not self.can_edit(profile):
                raise SettingsError('Configure this profile on the server, then select it in the app.', status=403)
            previous = next((p for p in self.registry.read()['profiles'] if p['id'] == profile.get('id')), None)
            if previous and not self.can_edit(previous):
                raise SettingsError('This prepared local profile can only be selected.', status=403)
        elif method == 'POST' and operation == 'activate':
            if body.get('stage') not in self.STAGES:
                raise SettingsError('Select a processing stage.')
        elif method == 'DELETE' and re.fullmatch(r'profiles/[A-Za-z0-9_-]{1,64}', operation):
            previous = next((p for p in self.registry.read()['profiles'] if p['id'] == operation.rsplit('/', 1)[-1]), None)
            if previous and not self.can_edit(previous):
                raise SettingsError('Remove this prepared local profile on the server.', status=403)
        else:
            raise SettingsError('Not found.', status=404)
        result = super().dispatch(method, '/api/settings/' + operation, body)
        return self.public(result) if 'profiles' in result else result
