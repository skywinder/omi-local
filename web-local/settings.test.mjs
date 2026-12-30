import test from 'node:test';
import assert from 'node:assert/strict';
import {draftPayload, mountSettings, mountSummaryTemplates, profileMatches, providerDefaults, providerFields, settingsRequest} from './settings.mjs';
import {mountLiveTuning} from './live-tuning.mjs';
import {processingRows, renderProcessing} from './recording-processing.mjs';

test('adapters expose supported settings and preserve independent diarization', () => {
  assert.deepEqual(providerFields(providerDefaults('live', 'external')).map(field => field.key), ['url']);
  const localLive = providerDefaults('live', 'parakeet-local');
  assert.deepEqual(providerFields(localLive).map(field => field.key), []);
  assert.deepEqual(localLive.settings, {});
  assert.deepEqual(providerFields(providerDefaults('summary', 'openai-compatible')).map(field => field.key), ['base_url', 'model', 'reasoning']);
  assert.equal(providerDefaults('summary', 'openai-compatible').settings.reasoning, 'default');
  assert.deepEqual(providerFields(providerDefaults('translation')).map(field => field.key), ['base_url', 'model', 'reasoning']);
  assert.equal(providerDefaults('translation').kind, 'openai-compatible');
  for (const kind of ['whisperkit', 'whisperx', 'parakeet-mlx', 'openai-compatible']) {
    assert.equal(providerDefaults('stt', kind).settings.diarization_model, 'none');
    assert.ok(!providerFields(providerDefaults('stt', kind)).some(field => field.key.startsWith('speaker_')));
  }
  assert.equal(providerDefaults('stt', 'parakeet-mlx').settings.language, 'auto');
});

test('draft requests retain local settings and explicitly replace or clear a secret', () => {
  const profile = {...providerDefaults('summary'), id: 'summary-1', name: '  Local model  ', has_key: true};
  profile.settings.advanced = {preserved: true};
  const body = draftPayload(profile);
  assert.equal(body.profile.name, 'Local model');
  assert.equal(body.api_key, undefined);
  assert.equal(body.profile.has_key, undefined);
  assert.equal(body.profile.settings.model_source, 'provider');
  assert.equal(body.profile.settings.advanced.preserved, true);
  assert.notEqual(body.profile.settings, profile.settings);
  assert.equal(draftPayload(profile, 'synthetic-secret').api_key, 'synthetic-secret');
  assert.deepEqual(Object.keys(draftPayload(profile, 'synthetic-secret', true)), ['profile', 'clear_key']);
  profile.settings.model = 'selected';
  assert.equal(draftPayload(profile).profile.settings.model_source, 'profile');
});

test('saved profile differs from effective configuration until applied', () => {
  const saved = {...providerDefaults('summary'), id: 'summary-1'};
  const effective = structuredClone(saved);
  assert.equal(profileMatches(saved, effective), true);
  effective.settings.model = 'previous';
  assert.equal(profileMatches(saved, effective), false);
  effective.settings = Object.fromEntries(Object.entries(saved.settings).reverse());
  assert.equal(profileMatches(saved, effective), true);
  assert.equal(profileMatches(saved, null), false);
  saved.has_key = effective.has_key = true;
  saved.configuration_revision = 2; effective.configuration_revision = 1;
  assert.equal(profileMatches(saved, effective), false, 'replaced credential remains unapplied');
});

test('independent speaker settings do not create a false pending STT configuration', () => {
  const saved = {...providerDefaults('stt', 'whisperx'), id: 'stt-1', configuration_revision: 2};
  const effective = structuredClone(saved);
  effective.settings.diarization_model = 'pyannote/speaker-diarization-community-1';
  assert.equal(profileMatches(saved, effective), true);
  effective.settings.model = 'different-model';
  assert.equal(profileMatches(saved, effective), false);
});

test('requests use same-origin mutation guard and preserve actionable validation errors', async () => {
  let request;
  await settingsRequest('/save', {revision: 7}, 'POST', async (url, options) => {
    request = {url, options}; return {ok: true, json: async () => ({revision: 8})};
  });
  assert.equal(request.url, '/api/settings/save');
  assert.equal(request.options.headers['X-Omiloc-Request'], 'settings');
  assert.deepEqual(JSON.parse(request.options.body), {revision: 7});
  await assert.rejects(settingsRequest('/activate', {}, 'POST', async () => ({ok: false, status: 409,
    json: async () => ({error: 'Recording is active', field: 'settings.url'})})), error =>
    error.status === 409 && error.field === 'settings.url' && error.message === 'Recording is active');
  await assert.rejects(settingsRequest('/activate', {}, 'POST', async () => ({ok: false, status: 503,
    json: async () => ({error: 'Readiness unresolved', outcome: 'indeterminate'})})), error => error.outcome === 'indeterminate');
});

function dom(t) {
  class Element {
    children = []; attrs = {}; listeners = {}; dataset = {}; className = ''; value = ''; disabled = false; content = '';
    constructor(tag) { this.tag = tag; }
    append(...children) { for (const child of children) { child.parentElement = this; this.children.push(child); } }
    replaceChildren(...children) { this.children = []; this.append(...children); }
    set textContent(value) { this.content = value; this.children = []; }
    get textContent() { return this.content + this.children.map(child => child.textContent).join(''); }
    setAttribute(key, value) { this.attrs[key] = value; }
    removeAttribute(key) { delete this.attrs[key]; }
    addEventListener(event, fn) { this.listeners[event] = fn; }
    dispatch(event) { return this.listeners[event]?.({preventDefault() {}}); }
    focus() { this.focused = true; }
    reportValidity() { return true; }
    remove() { this.parentElement.children = this.parentElement.children.filter(child => child !== this); }
    querySelectorAll(selector) {
      return this.children.flatMap(child => [child, ...child.querySelectorAll('*')]).filter(child => selector === '*' || selector.split(',').some(item =>
        item.startsWith('.') ? child.className.split(' ').includes(item.slice(1)) : child.tag === item));
    }
    querySelector(selector) { return this.querySelectorAll(selector)[0] || null; }
  }
  const old = Object.getOwnPropertyDescriptor(globalThis, 'document');
  Object.defineProperty(globalThis, 'document', {configurable: true, value: {
    createElement: tag => new Element(tag), createDocumentFragment: () => new Element('fragment'),
  }});
  t.after(() => { if (old) Object.defineProperty(globalThis, 'document', old); else delete globalThis.document; });
  const root = new Element('section');
  const category = id => root.querySelectorAll('.provider-category')
    .find(section => section.attrs['aria-labelledby'] === `provider-category-${id}`);
  return {root, category, click: (text, stage) => { const target = (stage ? category(stage) : root).querySelectorAll('button').find(button => button.textContent === text);
    assert.ok(target, `button ${text} exists`); assert.equal(target.disabled, false); return target.dispatch('click'); },
    input: (name, value) => { const target = root.querySelectorAll('input,select').find(input => input.name === name);
      assert.ok(target, `field ${name} exists`); target.value = value; target.dispatch('input'); return target; }};
}
async function settle() { for (let i = 0; i < 10; i++) await Promise.resolve(); }

test('manual summary backfill and automatic recovery are independent', async t => {
  const ui = dom(t);
  const state = serverState();
  let backfill = {automatic: false, requested: false, state: 'idle', failed: 0};
  const calls = [];
  const settings = mountSettings(ui.root, {request: async (path, body) => {
    if (path === '') return {...state, summary_backfill: backfill};
    assert.equal(path, '/summary-backfill');
    calls.push(body);
    backfill = {...backfill, automatic: body.automatic ?? backfill.automatic,
      requested: body.run ?? backfill.requested, state: 'waiting_for_model'};
    return backfill;
  }});
  await settings.show();
  await ui.click('Backfill missing summaries', 'summary');
  assert.match(ui.category('summary').textContent, /Waiting for the active summary model/);
  await ui.click('Turn on automatic backfill', 'summary');
  const auto = ui.category('summary').querySelectorAll('button').find(b => b.textContent === 'Turn off automatic backfill');
  assert.equal(auto.attrs['aria-pressed'], 'true');
  settings.updateAvailability({}, {...backfill, requested: false, state: 'idle'});
  const manual = ui.category('summary').querySelectorAll('button').find(b => b.textContent === 'Backfill missing summaries');
  assert.equal(manual.disabled, false);
  assert.deepEqual(calls, [{run: true}, {automatic: true}]);
});

function serverState() {
  const profile = {...providerDefaults('summary'), id: 'summary-1', name: 'Local model', has_key: true};
  profile.settings = {base_url: 'http://127.0.0.1:11434/v1', model: 'synthetic-model'};
  return {version: 1, revision: 7, profiles: [profile], active: {live: null, stt: null, diarization: null, summary: profile.id},
    effective: {live: null, stt: null, diarization: null, summary: structuredClone(profile)}};
}

test('a managed Parakeet profile can be saved and selected without entering a port', async t => {
  const ui = dom(t), state = serverState(), calls = [];
  const settings = mountSettings(ui.root, {request: async (path, body) => {
    calls.push({path, body});
    if (path === '/save') {
      state.profiles.push({...body.profile, id: 'local-live', settings: {url: 'ws://127.0.0.1:19090/asr'}});
      state.revision++;
    }
    if (path === '/activate') {
      state.effective.live = structuredClone(state.profiles.find(p => p.id === body.id));
      state.revision++;
    }
    return structuredClone(state);
  }});
  await settings.show();
  ui.click('+ Add provider', 'live');
  const kind = ui.root.querySelectorAll('select').find(input => input.name === 'kind');
  kind.value = 'parakeet-local';
  kind.dispatch('change');
  ui.input('name', 'Parakeet');
  ui.root.querySelector('form').dispatch('submit');
  await settle();
  assert.deepEqual(calls.at(-1).body.profile.settings, {});
  ui.click('Use provider', 'live');
  await settle();
  assert.equal(calls.at(-1).body.id, 'local-live');
  assert.match(ui.category('live').textContent, /ParakeetActive/);
});

test('translation settings explain the server model used automatically', async t => {
  const ui = dom(t), state = serverState();
  state.active.translation = null;
  state.effective.translation = {...state.effective.summary, stage: 'translation', inherited_from: 'summary'};
  const settings = mountSettings(ui.root, {request: async () => structuredClone(state)});
  await settings.show();
  assert.match(ui.category('translation').textContent, /Uses the active summary model/);
  assert.match(ui.root.textContent, /Active provider · Local model/);
  const automatic = ui.root.querySelectorAll('button').find(b => b.textContent === 'Use summary model');
  assert.equal(automatic, undefined);
});

test('finished-recording speaker selection stays independent of the live server', async t => {
  const ui = dom(t), calls = [], state = serverState();
  const live = {...providerDefaults('live', 'external'), id: 'live-1', name: 'Live server'};
  live.settings.url = 'wss://speech.example/asr';
  const speakers = {...providerDefaults('diarization', 'mycelia'), id: 'speakers-1', name: 'Recording speakers'};
  speakers.settings.base_url = 'https://speakers.example';
  state.profiles.push(live, speakers);
  state.active.live = live.id; state.effective.live = structuredClone(live);
  const settings = mountSettings(ui.root, {request: async (path, body) => {
    calls.push({path, body});
    if (path === '/activate') {
      state.active[body.stage] = body.id;
      state.effective[body.stage] = structuredClone(state.profiles.find(profile => profile.id === body.id));
      state.revision++;
    }
    return structuredClone(state);
  }});
  await settings.show();
  assert.match(ui.root.textContent, /Show text while recording/);
  assert.match(ui.root.textContent, /still capture audio/);
  assert.match(ui.root.textContent, /Identify who spoke in finished recordings/);
  ui.click('Use provider', 'diarization'); await settle();
  assert.deepEqual(calls.at(-1), {path: '/activate', body: {revision: 7, stage: 'diarization', id: speakers.id}});
  assert.match(ui.root.textContent, /Recording speakersActive/);
  assert.match(ui.root.textContent, /Live serverActive/);
  assert.equal(calls.filter(call => call.path === '/activate').length, 1);
});

test('editing and checking a draft does not save or activate; save and use are distinct actions', async t => {
  const ui = dom(t), calls = [], state = serverState();
  const settings = mountSettings(ui.root, {request: async (path, body, method) => {
    calls.push({path, body, method});
    if (path === '/probe') return {state: 'ready', message: 'Synthetic metadata ready'};
    if (path === '/save') { state.profiles[0] = {...body.profile, has_key: true}; state.revision++; }
    if (path === '/activate') { state.effective.summary = structuredClone(state.profiles[0]); state.revision++; }
    return structuredClone(state);
  }});
  await settings.show();
  ui.click('Edit');
  ui.input('model', 'changed-model'); ui.input('api-key', 'synthetic-secret');
  assert.equal(calls.length, 1);
  ui.root.querySelector('form').querySelectorAll('button').find(button => button.textContent === 'Test connection').dispatch('click'); await settle();
  assert.equal(calls.at(-1).path, '/probe');
  assert.match(ui.root.textContent, /This check uses no recordings/);
  assert.equal(ui.root.querySelectorAll('input').find(input => input.name === 'api-key').value, 'synthetic-secret');
  assert.equal(ui.root.querySelectorAll('button').find(button => button.textContent === 'Delete').disabled, true);
  ui.root.querySelector('form').dispatch('submit'); await settle();
  assert.equal(calls.at(-1).path, '/save');
  assert.equal(calls.at(-1).body.revision, 7);
  assert.equal(calls.at(-1).body.api_key, 'synthetic-secret');
  assert.match(ui.root.textContent, /Saved edits are pending/);
  assert.equal(ui.root.querySelector('form'), null);
  assert.doesNotMatch(ui.root.textContent, /synthetic-secret/);
  ui.click('Use provider'); await settle();
  assert.equal(calls.at(-1).path, '/activate');
  assert.equal(calls.at(-1).body.revision, 8);
  assert.equal(calls.at(-1).body.id, 'summary-1');
  assert.doesNotMatch(ui.root.textContent, /Saved edits are pending/);
});

test('failed activation keeps effective profile and re-enables retry controls', async t => {
  const ui = dom(t), state = serverState();
  const settings = mountSettings(ui.root, {request: async path => {
    if (path === '/activate') throw new Error('Завершите текущую запись.');
    return structuredClone(state);
  }});
  await settings.show(); ui.click('Turn off automatic summaries'); await settle();
  assert.match(ui.root.textContent, /Local modelActive/);
  assert.match(ui.root.textContent, /Завершите текущую запись/);
  assert.equal(ui.root.querySelectorAll('button').find(button => button.textContent === 'Turn off automatic summaries').disabled, false);
  assert.equal(ui.root.querySelectorAll('button').find(button => button.textContent === 'Delete').disabled, true);
});

for (const outcome of ['timeout', 'indeterminate']) test(`activation ${outcome} rereads effective settings and never repeats the mutation`, async t => {
  const ui = dom(t), state = serverState(), paths = [];
  const settings = mountSettings(ui.root, {request: async path => {
    paths.push(path);
    if (path === '/activate') {
      state.active.summary = null; state.effective.summary = null;
      const error = new Error('Readiness unresolved');
      if (outcome === 'timeout') error.name = 'TimeoutError'; else error.outcome = 'indeterminate';
      throw error;
    }
    return structuredClone(state);
  }});
  await settings.show(); ui.click('Turn off automatic summaries'); await settle();
  assert.deepEqual(paths, ['', '/activate', '']);
  assert.match(ui.root.textContent, /Change not confirmed/);
  assert.match(ui.category('summary').textContent, /Automatic summaries off/);
  assert.match(ui.root.textContent, /The request was not repeated/);
});

test('clearing optional speaker counts omits the properties in saved settings', async t => {
  const ui = dom(t), state = serverState(), calls = [];
  const settings = mountSettings(ui.root, {request: async (path, body) => {
    calls.push({path, body}); return structuredClone(state);
  }});
  await settings.show(); ui.click('+ Add provider', 'diarization');
  const kind = ui.root.querySelectorAll('select').find(input => input.name === 'kind');
  kind.value = 'mycelia'; kind.dispatch('change');
  ui.input('name', 'Speaker server'); ui.input('base_url', 'http://127.0.0.1:21003');
  ui.input('min_speakers', '2'); ui.input('max_speakers', '4');
  ui.input('min_speakers', ''); ui.input('max_speakers', '');
  ui.root.querySelector('form').dispatch('submit'); await settle();
  assert.equal(calls.at(-1).path, '/save');
  assert.equal('min_speakers' in calls.at(-1).body.profile.settings, false);
  assert.equal('max_speakers' in calls.at(-1).body.profile.settings, false);
});

test('model discovery works before choosing a model and leaves manual entry available', async t => {
  const ui = dom(t), calls = [], state = serverState();
  const settings = mountSettings(ui.root, {request: async (path, body) => {
    calls.push({path, body});
    if (path === '/models') return {state: 'ready', message: 'Models found', models: ['first-model', 'second-model']};
    return structuredClone(state);
  }});
  await settings.show(); ui.click('+ Add provider', 'summary');
  ui.input('name', 'New server'); ui.input('base_url', 'http://127.0.0.1:11434/v1');
  const model = ui.root.querySelectorAll('input').find(input => input.name === 'model');
  ui.root.querySelector('form').reportValidity = () => {
    assert.equal(model.required, false, 'discovery validates URL while allowing an empty model'); return true;
  };
  ui.click('Load models'); await settle();
  assert.equal(calls.at(-1).path, '/models');
  assert.equal(calls.at(-1).body.profile.settings.model, '');
  assert.equal(model.required, false, 'a blank summary model follows the provider');
  assert.equal(ui.root.querySelector('datalist').children.length, 2);
  ui.input('model', 'manual-model');
  assert.equal(model.value, 'manual-model');
  ui.root.querySelector('form').dispatch('submit'); await settle();
  assert.equal(calls.at(-1).body.profile.settings.model_source, 'profile');
});

test('processing display handles old records and renders untrusted summaries as plain text', t => {
  assert.deepEqual(processingRows(undefined), []);
  const ui = dom(t), summary = document.createElement('section');
  renderProcessing(ui.root, summary, {summary: {overview: '<script>synthetic</script>'}, processing: {
    stt: {status: 'ready', model: 'local'}, diarization: {status: 'failed', provider_name: 'Speaker server'},
    summary: {status: 'pending'}, credentials: {secret: 'must not appear'},
  }});
  assert.equal(summary.hidden, false);
  assert.match(summary.textContent, /<script>synthetic<\/script>/);
  assert.equal(summary.querySelectorAll('script').length, 0);
  assert.match(ui.root.textContent, /Failed/);
  assert.doesNotMatch(ui.root.textContent, /must not appear/);
  renderProcessing(ui.root, summary, {});
  assert.equal(summary.hidden, true);
  assert.equal(ui.root.hidden, true);
});


test('summary panel explains processing and failure until a summary exists', t => {
  const ui = dom(t), summary = document.createElement('section');
  renderProcessing(ui.root, summary, {processing: {summary: {status: 'pending'}}});
  assert.equal(summary.hidden, false);
  assert.match(summary.textContent, /after processing/);
  renderProcessing(ui.root, summary, {processing: {stt: {status: 'failed'}, summary: {status: 'pending'}}});
  assert.match(summary.textContent, /Transcription failed/);
  renderProcessing(ui.root, summary, {processing: {summary: {status: 'failed'}}});
  assert.match(summary.textContent, /Summary generation failed/);
  renderProcessing(ui.root, summary, {summary: {overview: 'Saved'}, processing: {summary: {status: 'failed'}}});
  assert.match(summary.textContent, /Saved/);
});


test('quick controls preserve an edited revision across a poll and reconcile a conflict', async t => {
  const {root} = dom(t);
  root.closest = () => null;
  let state = {available: true, revision: 1, active_sessions: 0,
    settings: {asr_coalesce_min_s: 1, max_speakers: 2, preview_mode: 'stable'}};
  const calls = [];
  let release;
  const refresh = mountLiveTuning(root, async (_path, body, method) => {
    calls.push(body);
    if (method === 'GET') {
      if (calls.length === 2) return new Promise(resolve => { release = resolve; });
      return structuredClone(state);
    }
    if (body.revision !== state.revision) throw Object.assign(new Error('Настройки изменились.'), {status: 409});
    state = {...state, settings: body.settings, revision: state.revision + 1};
    return structuredClone(state);
  });
  await refresh();
  assert.equal(calls.length, 0);
  root.open = true;
  await refresh();
  const oldPoll = refresh();
  const number = root.querySelectorAll('input').find(input => input.id === 'live-max_speakers');
  const form = root.querySelector('form');
  number.value = '3'; number.dispatch('input'); number.dispatch('change');
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(calls[2], {revision: 1, settings: state.settings, changed_fields: ['max_speakers']});
  release({...state, revision: 1, settings: {...state.settings, max_speakers: 1}});
  await oldPoll;
  assert.equal(Number(number.value), 3);
  state.revision++;
  number.value = '4'; number.dispatch('input'); number.dispatch('change');
  await new Promise(resolve => setImmediate(resolve));
  assert.match(root.textContent, /Settings changed elsewhere/);
  assert.equal(calls.length, 5);
  assert.equal(Number(number.value), 3);
  assert.equal(form.querySelector('fieldset').disabled, false);
});

test('a provider can be tested directly without changing the active stage', async t => {
  const ui = dom(t), state = serverState(), paths = [];
  const settings = mountSettings(ui.root, {request: async path => {
    paths.push(path);
    return path === '/probe' ? {state: 'available'} : structuredClone(state);
  }});
  await settings.show();
  const list = ui.root.querySelector('.provider-list');
  assert.equal(list.tag, 'ul');
  assert.equal(list.querySelector('.provider-row').tag, 'li');
  assert.match(ui.root.textContent, /Connection not tested/);
  assert.match(ui.root.textContent, /New processing jobs generate a summary after transcription/);
  await ui.click('Test connection');
  assert.deepEqual(paths, ['', '/probe']);
  assert.match(ui.root.querySelector('.provider-health').textContent, /Server responded/);
  ui.click('Edit');
  assert.ok(ui.root.querySelector('.provider-row').querySelector('form'));
  ui.click('Close');
  assert.equal(ui.root.querySelector('form'), null);
});

test('manual checks yield to newer observations, expire and clear on reload', async t => {
  t.mock.timers.enable({apis: ['setTimeout']});
  const ui = dom(t), state = serverState();
  const settings = mountSettings(ui.root, {request: async path =>
    path === '/probe' ? {state: 'ready'} : structuredClone(state)});
  await settings.show();
  const status = () => ui.category('summary').querySelector('.provider-health').textContent;
  const report = {stale: false, checked_at: 100, summary: {status: 'unavailable', kind: 'openai-compatible', name: 'Local model'}};
  settings.updateAvailability(report);
  await ui.click('Test connection');
  assert.equal(status(), 'Ready to connect');
  settings.updateAvailability({...report, checked_at: 101});
  assert.equal(status(), 'Unavailable');
  await ui.click('Test connection');
  t.mock.timers.tick(180000);
  assert.equal(status(), 'Unavailable');
  await ui.click('Test connection');
  await ui.click('Refresh');
  assert.equal(status(), 'Unavailable');
  await ui.click('Test connection');
  state.profiles[0].configuration_revision = 8;
  await ui.click('Refresh');
  assert.equal(status(), 'Connection not tested');
});

test('a slow manual check does not overwrite an observation received while it was running', async t => {
  const ui = dom(t), state = serverState();
  let finish;
  const settings = mountSettings(ui.root, {request: async path => path === '/probe'
    ? new Promise(resolve => { finish = resolve; }) : structuredClone(state)});
  await settings.show();
  const report = {stale: false, checked_at: 100,
    summary: {status: 'ready', kind: 'openai-compatible', name: 'Local model'}};
  settings.updateAvailability(report);
  const pending = ui.click('Test connection');
  settings.updateAvailability({stale: false, checked_at: 101, summary: {...report.summary, status: 'unavailable'}});
  finish({state: 'ready'});
  await pending;
  assert.equal(ui.category('summary').querySelector('.provider-health').textContent, 'Unavailable');
});

test('a newer unversioned observation cannot verify a changed Live address with the same name', async t => {
  const ui = dom(t), state = serverState();
  const live = {...providerDefaults('live', 'external'), id: 'imported', name: 'Live'};
  live.settings.url = 'wss://before.example/asr';
  state.profiles.push(live);
  state.active.live = live.id;
  state.effective.live = structuredClone(live);
  const settings = mountSettings(ui.root, {request: async () => structuredClone(state)});
  await settings.show();
  const status = () => ui.category('live').querySelector('.provider-health').textContent;
  const report = {status: 'unavailable', name: live.name, kind: live.kind};
  settings.updateAvailability({stale: false, checked_at: 100, live: report});
  assert.equal(status(), 'Unavailable');
  live.settings.url = 'wss://after.example/asr';
  live.configuration_revision = ++state.revision;
  state.effective.live = structuredClone(live);
  await ui.click('Refresh');
  settings.updateAvailability({stale: false, checked_at: 160, live: report});
  assert.equal(status(), 'Connection not tested');
  settings.updateAvailability({stale: false, checked_at: 220, live: {
    ...report, status: 'ready', configuration_revision: live.configuration_revision,
  }});
  assert.equal(status(), 'Available');
});

test('automatic summary can report the loaded model for the applied revision', async t => {
  const ui = dom(t), state = serverState();
  delete state.profiles[0].settings.model;
  state.profiles[0].configuration_revision = 3;
  state.effective.summary = structuredClone(state.profiles[0]);
  const settings = mountSettings(ui.root, {request: async () => structuredClone(state)});
  await settings.show();
  for (const [revision, status] of [[2, 'Connection not tested'], [3, 'Available']]) {
    settings.updateAvailability({stale: false, checked_at: 100, summary: {
      status: 'ready', configuration_revision: revision, kind: 'openai-compatible', name: 'Loaded model',
    }});
    assert.equal(ui.category('summary').querySelector('.provider-health').textContent, status);
  }
});

test('switching a saved summary template updates the default and keeps the catalog', async t => {
  const ui = dom(t), requests = [], saved = {revision: 7, default_template_id: 'short',
    templates: [{id: 'short', name: 'Compact notes', prompt: 'Keep decisions.'},
      {id: 'detail', name: 'Detailed notes', prompt: 'Explain decisions.'}]};
  const templates = mountSummaryTemplates(ui.root, {request: async (path, body, method) => {
    requests.push({path, body, method});
    return body ? {...body, revision: 8} : structuredClone(saved);
  }});
  await templates.show();
  assert.equal(ui.root.querySelector('.template-default').textContent, 'Default for new recordings · Compact notes');
  assert.equal(ui.root.querySelector('.template-row').textContent, 'Compact notesDefault');
  assert.equal(ui.root.querySelector('textarea'), null);
  ui.click('Detailed notes');
  assert.equal(ui.root.querySelectorAll('.template-row')[1].querySelector('textarea').value, 'Explain decisions.');
  ui.click('Detailed notes');
  assert.equal(ui.root.querySelector('textarea'), null);
  ui.click('Detailed notes');
  const saving = ui.click('Set as default');
  assert.equal(ui.root.querySelector('.template-default').textContent, 'Pending default · Detailed notes');
  await saving;
  assert.deepEqual(requests[1].body, {...saved, default_template_id: 'detail'});
  assert.equal(ui.root.querySelector('.template-default').textContent, 'Default for new recordings · Detailed notes');
});

test('all provider categories share one view and only matching active rows inherit available status', async t => {
  const ui = dom(t), state = serverState();
  state.profiles.push({...state.profiles[0], id: 'backup', name: 'Backup'});
  const settings = mountSettings(ui.root, {request: async () => structuredClone(state)});
  await settings.show();
  assert.deepEqual(ui.root.querySelectorAll('.provider-category').map(section => section.attrs['aria-labelledby']),
    ['provider-category-live', 'provider-category-stt', 'provider-category-diarization', 'provider-category-summary', 'provider-category-translation']);
  const health = ui.category('summary').querySelectorAll('.provider-health');
  const report = {stale: false, checked_at: 100, summary: {status: 'ready', kind: 'openai-compatible', name: 'Local model'}};
  settings.updateAvailability(report);
  assert.equal(health[0].textContent, 'Available');
  assert.equal(health[1].textContent, 'Connection not tested');
  settings.updateAvailability({...report, summary: {...report.summary, status: 'available'}});
  assert.equal(health[0].textContent, 'Server responded');
  settings.updateAvailability({...report, summary: {...report.summary, configuration_revision: 999}});
  assert.equal(health[0].textContent, 'Connection not tested');
  ui.click('Edit', 'summary');
  const draft = ui.input('name', 'Unsaved name');
  settings.updateAvailability({...report, stale: true});
  assert.equal(ui.category('summary').querySelector('.provider-health').textContent, 'Connection not tested');
  assert.equal(ui.root.querySelector('form').querySelector('input'), draft);
  assert.equal(draft.value, 'Unsaved name');
});

test('automatic summaries show confirmed on and off states with a way back to the saved provider', async t => {
  const ui = dom(t), state = serverState(), calls = [];
  const settings = mountSettings(ui.root, {request: async (path, body) => {
    if (path === '/activate') {
      calls.push(body);
      state.active.summary = body.id;
      state.effective.summary = state.profiles.find(profile => profile.id === body.id) || null;
      state.revision++;
    }
    return structuredClone(state);
  }});
  await settings.show();
  assert.equal(ui.category('summary').querySelector('.summary-setting-state').textContent, 'Automatic summaries on');
  await ui.click('Turn off automatic summaries', 'summary');
  assert.equal(ui.category('summary').querySelector('.summary-setting-state').textContent, 'Automatic summaries off');
  assert.match(ui.category('summary').textContent, /Existing summaries stay available/);
  assert.match(ui.category('summary').textContent, /Resume with Local model/);
  await ui.click('Enable automatic summaries', 'summary');
  assert.equal(ui.category('summary').querySelector('.summary-setting-state').textContent, 'Automatic summaries on');
  assert.deepEqual(calls, [{revision: 7, stage: 'summary', id: null}, {revision: 8, stage: 'summary', id: 'summary-1'}]);
});

test('with automatic summaries off and multiple providers, enabling targets the chosen row', async t => {
  const ui = dom(t), state = serverState(), calls = [];
  state.active.summary = null;
  state.effective.summary = null;
  state.profiles.push({...state.profiles[0], id: 'backup', name: 'Backup'});
  const settings = mountSettings(ui.root, {request: async (path, body) => {
    if (path === '/activate') {
      calls.push(body);
      state.active.summary = body.id;
      state.effective.summary = state.profiles.find(profile => profile.id === body.id);
      state.revision++;
    }
    return structuredClone(state);
  }});
  await settings.show();
  const rows = ui.category('summary').querySelectorAll('.provider-row');
  const enable = rows[1].querySelectorAll('button').find(button => button.textContent === 'Enable');
  assert.equal(enable.attrs['aria-label'], 'Enable automatic summaries with Backup');
  await enable.dispatch('click');
  assert.deepEqual(calls, [{revision: 7, stage: 'summary', id: 'backup'}]);
  assert.match(ui.category('summary').querySelectorAll('.provider-row').find(row => row.className.includes(' active')).textContent, /BackupActive/);
});
