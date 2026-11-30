import {settingsRequest} from './settings.mjs';

export function tuningStatus(state) {
  if (!state.available) return state.message || 'Live controls are unavailable.';
  if (state.failed_sessions) return 'The server did not confirm the change. Check your connection and retry.';
  if (!state.active_sessions) return 'Saved for new Live streams.';
  if (state.pending_sessions) return 'Some saved settings will take effect in new Live streams.';
  if (state.applied_sessions < state.active_sessions) return 'Applying to the current stream…';
  return 'Applied to active streams.';
}

function element(tag, text) {
  const node = document.createElement(tag);
  if (text) node.textContent = text;
  return node;
}

export function mountLiveTuning(details, request = settingsRequest) {
  const form = element('form');
  const fields = element('fieldset');
  const inputs = {}, sliders = {};
  const changed = new Set();
  let editGeneration = 0;
  let base, reading = false, saving = false, notice = '', uncertain = null;

  for (const [key, label, min, max, step] of [
    ['asr_coalesce_min_s', 'Audio buffer (seconds)', 0, 10, 0.1],
    ['max_speakers', 'Maximum speakers', 1, 4, 1],
  ]) {
    const group = element('div'), title = element('label', label);
    const number = element('input'), range = element('input');
    number.type = 'number'; range.type = 'range'; number.required = true;
    number.id = 'live-' + key; title.htmlFor = number.id;
    range.setAttribute('aria-label', label);
    for (const input of [number, range]) {
      input.min = min; input.max = max; input.step = step;
      input.addEventListener('input', () => {
        (input === number ? range : number).value = input.value;
        changed.add(key);
      });
      input.addEventListener('change', () => { changed.add(key); apply(); });
    }
    inputs[key] = number; sliders[key] = range;
    group.className = 'live-tuning-field';
    const control = element('div');
    control.className = 'live-tuning-slider';
    control.append(range, number);
    group.append(title, control); fields.append(group);
  }
  const label = element('label', 'On-screen transcript'), mode = element('select');
  label.className = 'live-tuning-field';
  for (const [value, name] of [['stable', 'Confirmed phrases'], ['draft', 'Include drafts']]) {
    const option = element('option', name); option.value = value; mode.append(option);
  }
  mode.onchange = () => { changed.add('preview_mode'); apply(); };
  inputs.preview_mode = mode; label.append(mode); fields.append(label);
  const hint = element('p',
    'Changes save automatically. Web edits go to active streams; changing the speaker limit in the app updates the same server setting for new streams.');
  hint.className = 'live-tuning-hint';
  const retry = element('button', 'Retry loading settings');
  retry.type = 'button';
  retry.hidden = true;
  const status = element('p', 'Loading settings…');
  status.setAttribute('role', 'status');
  const feedback = element('div');
  feedback.className = 'live-tuning-feedback';
  feedback.append(status, retry);
  form.append(fields, hint, feedback);
  details.append(form);

  function show(data) {
    base = data;
    fields.disabled = !data.available;
    retry.hidden = true;
    if (data.available) {
      for (const [key, input] of Object.entries(inputs)) input.value = data.settings[key];
      for (const [key, slider] of Object.entries(sliders)) slider.value = data.settings[key];
      if (uncertain) {
        const {settings, keys, conflict} = uncertain;
        if (!keys.every(key => data.settings[key] === settings[key])) {
          notice = conflict
            ? 'Settings changed elsewhere. Latest values loaded. Make your change again.'
            : 'Could not confirm the change. Latest values loaded. Make your change again.';
        }
        uncertain = null;
      }
    }
    status.textContent = data.available && notice ? notice : tuningStatus(data);
  }

  function cannotRead() {
    base = null;
    fields.disabled = true;
    retry.hidden = false;
    status.textContent = uncertain
      ? 'Could not confirm the save or load the current settings.'
      : 'Could not load Live transcription settings.';
  }

  const read = () => request('/live-tuning', undefined, 'GET');

  async function refresh() {
    if (reading || saving || changed.size || document.hidden || !details.open || details.closest('[hidden]')) return;
    const generation = editGeneration;
    reading = true;
    retry.disabled = true;
    try {
      const data = await read();
      // Ignore a poll started before a save.
      if (!changed.size && !saving && generation === editGeneration) show(data);
    } catch {
      if (!changed.size && !saving && generation === editGeneration) cannotRead();
    } finally {
      reading = false;
      retry.disabled = false;
    }
  }

  async function apply() {
    if (!base?.available || saving || !changed.size || !form.reportValidity()) return;
    editGeneration++;
    const revision = base.revision;
    const settings = {asr_coalesce_min_s: Number(inputs.asr_coalesce_min_s.value),
      max_speakers: Number(inputs.max_speakers.value), preview_mode: mode.value};
    const keys = [...changed];
    changed.clear();
    saving = fields.disabled = true;
    notice = '';
    retry.hidden = true;
    status.textContent = 'Saving settings…';
    try {
      show(await request('/live-tuning', {revision, settings, changed_fields: keys}));
    } catch (error) {
      // The server may have committed a write whose response was lost.
      // Read the current revision before allowing a new edit; never replay a write here.
      uncertain = {settings, keys, conflict: error.status === 409};
      status.textContent = 'Checking saved settings…';
      try { show(await read()); }
      catch { cannotRead(); }
    } finally {
      saving = false;
    }
  }

  fields.disabled = true;
  retry.onclick = refresh;
  form.onsubmit = event => { event.preventDefault(); apply(); };
  details.addEventListener('toggle', refresh);
  return refresh;
}
