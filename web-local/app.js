import {icon} from './icons.mjs';
import {locale, mountLanguage, setAttributeLabel, setLabel, t} from './i18n.mjs';
import {mountRecordingSummary, summaryStatus} from '/recording-summary.mjs';
import {mountLiveTuning} from './live-tuning.mjs';
import {formatTime, indexSegments, seekTo, playFrom, speakerBadge, findTurns} from '/player.mjs';
import {mountLiveMonitor} from '/live.mjs';
import {mountSettings, mountSummaryTemplates} from '/settings.mjs';
import {processingFailure, renderProcessing} from '/recording-processing.mjs';
import {categories, categoryLabel} from '/recording-categories.mjs';

const $ = id => document.getElementById(id);
const audio = $('audio');
const mobile = matchMedia('(max-width: 650px)');
const views = ['library', 'live', 'recording', 'settings'];
mountLanguage(document, refreshLanguage);
let settingsSection = location.hash === '#summary-templates' ? 'templates' : 'providers';
const providerSettings = mountSettings($('provider-settings'), {
  openTemplates: () => showSettingsSection('templates', {focus: true}),
});
const summaryTemplates = mountSummaryTemplates($('summary-templates'), {
  onSave: (from, to) => providerSettings.catalogSaved(from, to),
});

function showSettingsSection(section, {focus = false} = {}) {
  settingsSection = section;
  const templates = section === 'templates';
  $('provider-settings').hidden = templates;
  $('summary-templates').hidden = !templates;
  for (const tab of ['providers', 'templates']) {
    $(`settings-${tab}-tab`).setAttribute('aria-pressed', String(section === tab));
  }
  if (focus) $('settings-templates-tab').focus();
  if (templates) summaryTemplates.show();
  else providerSettings.show();
}
const state = {records: [], selected: null, detail: null, view: settingsSection === 'templates' ? 'settings' : mobile.matches ? 'library' : 'live', archived: false, favorites: false, ready: false, category: '', noteWrite: false, detailFailed: false,
  waitingForParts: false, noteVersion: 0, request: 0, loading: false, deleting: false, deleteId: null};
const defaultVisibility = {minimumSeconds: 0, hideWithoutAudio: false, hideNoSpeech: false};
const visibilityKey = 'omiloc.library.visibility';
function readVisibility() {
  try {
    const saved = JSON.parse(localStorage.getItem(visibilityKey));
    return {
      minimumSeconds: Number.isInteger(saved?.minimumSeconds) && saved.minimumSeconds >= 0 ? saved.minimumSeconds : 0,
      hideWithoutAudio: saved?.hideWithoutAudio === true,
      hideNoSpeech: saved?.hideNoSpeech === true,
    };
  } catch { return {...defaultVisibility}; }
}
let visibility = readVisibility();

const statuses = {ready: 'Transcript ready', pending: 'Queued', processing: 'Processing',
  waiting_for_parts: 'Waiting for upload', no_speech: 'No speech detected', failed: 'Processing failed', unavailable: 'No transcript'};
function localDate(options) {
  const en = new Intl.DateTimeFormat('en-GB', options);
  const ru = new Intl.DateTimeFormat('ru-RU', options);
  return {en, ru, format: date => (locale() === 'ru-RU' ? ru : en).format(date)};
}
const dayFormat = localDate({day: 'numeric', month: 'long', year: 'numeric'});
const detailDate = localDate({weekday: 'short', day: 'numeric', month: 'long', year: 'numeric',
  hour: '2-digit', minute: '2-digit', timeZoneName: 'shortOffset'});
const displayDate = localDate({day: 'numeric', month: 'long', year: 'numeric', hour: '2-digit', minute: '2-digit'});
const mobileDate = localDate({day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit'});
const timeFormat = localDate({hour: '2-digit', minute: '2-digit'});
const isoDay = new Intl.DateTimeFormat('sv-SE', {year: 'numeric', month: '2-digit', day: '2-digit'});
const day = value => dayFormat.format(new Date(value));
function node(tag, cls, text) { const el = document.createElement(tag); if (cls) el.className = cls; if (text !== undefined) el.textContent = text; return el; }
async function get(path) { const response = await fetch(path, {cache: 'no-store', signal: AbortSignal.timeout(10000)}); if (!response.ok) throw new Error('Unavailable'); return response.json(); }
function message(text = '') { setLabel($('player-message'), text); $('player-message').hidden = !text; }

function recordingTime(element, value, formatter) {
  element.dateTime = value;
  element.textContent = formatter.format(new Date(value));
  return element;
}

function sourceLabel(record) {
  const source = ['Phone microphone', 'Микрофон телефона'].includes(record.source) ? t('Phone microphone') : record.source;
  return [record.phone, source].filter(Boolean).join(' · ');
}

function renderRecordingInfo(record) {
  recordingTime($('recording-date'), record.started_at, mobile.matches ? mobileDate : displayDate);
  $('recording-date').title = detailDate.format(new Date(record.started_at));
  const info = $('recording-meta');
  const source = node('span', 'recording-source');
  source.append(icon('mic'), node('span', '', sourceLabel(record)));
  const duration = node('span', 'recording-duration');
  duration.append(icon('clock'), node('span', '', formatTime(record.duration)));
  info.replaceChildren(source, duration);
  if (statuses[record.status]) {
    const status = node('span', 'recording-state', t(statuses[record.status]));
    status.dataset.status = record.status;
    info.append(status);
  }
}

function showView(view = state.view) {
  state.view = view;
  document.body.dataset.view = view;
  const live = view === 'live';
  const recording = view === 'recording';
  $('live-monitor').hidden = !live;
  $('active-recordings').setAttribute('aria-pressed', String(live));
  $('settings-workspace').hidden = view !== 'settings';
  $('welcome').hidden = !recording || !!state.detail;
  if (recording && !state.detail) {
    const waiting = state.records.some(r => r.id === state.selected && r.status === 'waiting_for_parts');
    let title = 'Select a recording';
    let description = 'Open a recording to play its audio and read the transcript.';
    if (waiting) {
      title = statuses.waiting_for_parts;
      description = 'Audio and transcript will appear when the remaining parts arrive.';
    } else if (state.detailFailed) {
      title = 'Could not open the recording';
      description = 'Check your connection and try again.';
    } else if (state.selected) {
      title = 'Loading recording…';
      description = '';
    }
    setLabel($('welcome-title'), title);
    setLabel($('welcome-description'), description);
    $('retry-recording').hidden = !state.detailFailed;
  }
  $('recording-detail').hidden = !recording || !state.detail;
  $('player').hidden = !recording || !state.detail;
  for (const mode of views) {
    $(`view-${mode}`).classList.toggle('selected', mode === view);
    $(`view-${mode}`).setAttribute('aria-pressed', String(mode === view));
  }
  if (!recording) audio.pause();
  if (view === 'settings') showSettingsSection(settingsSection);
}

// Keep the card's position in memory even if polling inserts more recordings.
// Browser history contains only a page marker, never an ID or a search.
let cardTop;
function ensureDetailEntry() {
  if (history.state?.omilocDetail !== performance.timeOrigin) {
    history.pushState({omilocDetail: performance.timeOrigin}, '');
  }
}

function openRecording(id, card) {
  if (mobile.matches && state.view === 'library') {
    cardTop = card?.getBoundingClientRect().top;
    ensureDetailEntry();
  }
  return select(id);
}

function returnToList() {
  showView('library');
  const selected = [...$('recordings').querySelectorAll('.recording')]
    .find(card => card.dataset.recordingId === state.selected);
  if (selected && cardTop !== undefined) $('library').scrollTop += selected.getBoundingClientRect().top - cardTop;
  else if (selected) selected.scrollIntoView({block: 'nearest'});
  else $('library').scrollTop = 0;
  (selected || $('search')).focus({preventScroll: true});
}

function backToList() {
  if (history.state?.omilocDetail === performance.timeOrigin) history.back();
  else returnToList();
}

addEventListener('popstate', event => {
  if (!mobile.matches) return;
  if (event.state?.omilocDetail === performance.timeOrigin && state.selected) {
    if (state.detail) {
      showView('recording');
      $('recording-title').focus({preventScroll: true});
    } else select(state.selected);
  } else if (state.view === 'recording') {
    if ($('delete-dialog').open) {
      if (!state.deleting) $('delete-dialog').close();
      ensureDetailEntry();
    } else returnToList();
  }
});
mobile.addEventListener('change', () => {
  cardTop = undefined;
  if (mobile.matches && state.view === 'recording') ensureDetailEntry();
  if (!mobile.matches && state.view === 'library') showView('live');
  if (state.detail) renderRecordingInfo(state.detail);
});

function matchesSearch(record, query) {
  if (!query) return true;
  const date = new Date(record.started_at);
  return [record.summary?.title, record.preview, dayFormat.en.format(date), timeFormat.format(date), isoDay.format(date),
    dayFormat.ru.format(date), sourceLabel(record), record.source, categoryLabel(record.note?.category)]
    .join(' ').toLocaleLowerCase('ru-RU').includes(query);
}

function renderList() {
  const focusedId = document.activeElement?.dataset?.recordingId;
  let replacement;
  const query = $('search').value.trim().toLocaleLowerCase('ru-RU');
  const items = state.records.filter(r => Boolean(r.note?.archived) === state.archived
    && (!state.favorites || r.note?.starred) && (!state.ready || r.status === 'ready')
    && (!Number.isFinite(r.duration) || r.duration < 0 || r.duration >= visibility.minimumSeconds)
    && (!visibility.hideWithoutAudio || (r.has_audio ?? r.status !== 'waiting_for_parts'))
    && (!visibility.hideNoSpeech || r.status !== 'no_speech')
    && (!state.category || r.note?.category === state.category)
    && matchesSearch(r, query));
  $('count').textContent = items.length;
  const fragment = document.createDocumentFragment();
  let previous = '';
  for (const r of items) {
    const date = day(r.started_at);
    if (date !== previous) { fragment.append(node('p', 'group-label', date)); previous = date; }
    const button = node('button', `recording${state.selected === r.id ? ' active' : ''}`);
    button.setAttribute('aria-pressed', String(state.selected === r.id));
    button.dataset.recordingId = r.id;
    if (r.id === focusedId) replacement = button;
    const title = node('span', 'recording-name');
    if (r.note?.emoji) title.append(node('span', 'recording-emoji', r.note.emoji));
    title.append(node('span', 'recording-label', r.summary?.title || t('Untitled recording')));
    if (r.note?.starred) {
      const star = node('span', 'favorite-mark');
      star.setAttribute('aria-label', t('Favorited'));
      star.append(icon('star'));
      title.append(star);
    }
    const time = recordingTime(node('time', 'recording-time'), r.started_at, timeFormat);
    time.title = detailDate.format(new Date(r.started_at));
    button.append(title, time);
    if (r.preview) button.append(node('span', 'recording-preview', r.preview));

    const bottom = node('span', 'recording-bottom');
    if (r.note?.category && categories.has(r.note.category)) {
      bottom.append(node('span', 'recording-category', t(categories.get(r.note.category)[1])));
    }
    const source = node('span', 'source');
    source.append(icon('mic'), node('span', '', sourceLabel(r)));
    const length = node('span', 'recording-length');
    length.append(icon('clock'), node('span', '', formatTime(r.duration)));
    bottom.append(source, length);
    button.append(bottom);
    const status = processingFailure(r) || t(statuses[r.status]);
    if (status && r.status !== 'ready') {
      const notice = node('span', 'recording-status', status);
      notice.dataset.status = r.status;
      button.append(notice);
    }
    button.addEventListener('click', () => openRecording(r.id, button));
    fragment.append(button);
  }
  if (!items.length) {
    const empty = state.records.length ? 'No matching recordings.'
      : $('connection').hidden ? 'No recordings yet.' : 'Waiting for connection…';
    fragment.append(node('p', 'empty-list', t(empty)));
  }
  $('recordings').replaceChildren(fragment);
  if (focusedId && (!mobile.matches || state.view === 'library')) (replacement || $('search')).focus({preventScroll: true});
}

function noteFeedback(text = '') {
  setLabel($('note-feedback'), text);
  $('note-feedback').hidden = !text;
}

function renderNoteActions() {
  const note = state.detail?.note;
  $('note-actions').hidden = !note;
  $('category-control').hidden = !note;
  for (const attr of ['aria-label', 'title']) {
    setAttributeLabel($('note-star'), attr, note?.starred ? 'Remove from favorites' : 'Add to favorites');
    setAttributeLabel($('note-archive'), attr, note?.archived ? 'Restore from archive' : 'Archive');
  }
  $('note-star').setAttribute('aria-pressed', String(note?.starred === true));
  $('note-archive').dataset.archived = String(!!note?.archived);
  $('note-category').value = categories.has(note?.category) ? note.category : 'other';
  for (const id of ['note-star', 'note-archive', 'note-category']) {
    $(id).disabled = state.noteWrite || state.detail?.notes_unavailable === true;
  }
}

async function changeNote(field, value) {
  const note = state.detail?.note;
  if (!note || state.noteWrite || state.detail.notes_unavailable) return;
  const id = state.selected;
  const request = state.request;
  const change = field === 'category' ? {category: {expected: note.category, value}} : {[field]: !note[field]};
  state.noteWrite = true;
  ++state.noteVersion;
  noteFeedback('Saving…');
  renderNoteActions();
  try {
    const response = await fetch(`/api/recordings/${id}/notes`, {method: 'PATCH',
      headers: {'Content-Type': 'application/json', 'X-Omiloc-Request': 'notes'},
      body: JSON.stringify(change), signal: AbortSignal.timeout(10000)});
    const result = await response.json();
    if (!response.ok || !result.note) throw new Error(result.error || 'Change not confirmed.');
    state.records = state.records.map(row => row.id === id ? {...row, note: result.note} : row);
    if (request === state.request && state.detail) {
      state.detail.note = result.note;
      noteFeedback();
    }
    renderList();
  } catch (error) {
    if (request === state.request) noteFeedback(error instanceof TypeError ? 'Change not confirmed.' : error.message || 'Change not confirmed.');
  } finally {
    state.noteWrite = false;
    renderNoteActions();
    await refresh();
  }
}

const turnQuery = $('turn-query');
// Keep search results reachable below the player, including when its controls wrap.
new ResizeObserver(([entry]) => {
  $('recording-detail').style.setProperty('--player-height', entry.target.offsetHeight + 'px');
}).observe($('player'));
let turnMatches = [], turnPosition = 0, turnButtons = [], highlightedPhrase, activeTurn;
let findSegment = indexSegments([]);

function showTurnMatch(scroll) {
  if (highlightedPhrase) {
    const line = highlightedPhrase.parentElement;
    highlightedPhrase.replaceWith(highlightedPhrase.textContent);
    line.normalize();
    highlightedPhrase = null;
  }
  const match = turnMatches[turnPosition];
  $('turn-count').textContent = !turnQuery.value.trim() ? '' : match
    ? t('Turn {current} of {total}', {current: turnPosition + 1, total: turnMatches.length}) : t('No matches');
  for (const id of ['turn-prev', 'turn-next']) $(id).disabled = turnMatches.length < 2;
  if (!match) return;
  const button = turnButtons[match.index];
  const line = button.querySelector('.segment-text');
  const phrase = line.textContent;
  highlightedPhrase = node('mark', '', phrase.slice(match.start, match.end));
  line.replaceChildren(phrase.slice(0, match.start), highlightedPhrase, phrase.slice(match.end));
  if (scroll) button.scrollIntoView({block: 'center'});
}

function updateTurnSearch(segments, scroll, keepIndex = -1) {
  turnMatches = findTurns(segments, turnQuery.value);
  turnPosition = Math.max(0, turnMatches.findIndex(match => match.index >= keepIndex));
  showTurnMatch(scroll);
}

function stepTurn(direction) {
  if (!turnMatches.length) return;
  turnPosition = (turnPosition + direction + turnMatches.length) % turnMatches.length;
  showTurnMatch(true);
}

turnQuery.addEventListener('input', () => updateTurnSearch(state.detail?.segments || [], true));
turnQuery.addEventListener('keydown', event => {
  if (event.key === 'Enter' && !event.isComposing) {
    event.preventDefault();
    stepTurn(event.shiftKey ? -1 : 1);
  }
});
$('turn-prev').addEventListener('click', () => stepTurn(-1));
$('turn-next').addEventListener('click', () => stepTurn(1));

function renderTranscript(record) {
  renderRecap(record);
  const fragment = document.createDocumentFragment();
  const notice = record.transcript_source === 'original' ? 'Showing the original transcript while updates from Next are being verified.'
    : record.speaker_names_unavailable ? 'Speaker names are temporarily unavailable.' : '';
  if (notice) fragment.append(node('p', 'monitor-note', t(notice)));
  record.segments.forEach(segment => {
    const button = node('button', 'segment');
    const speaker = speakerBadge(segment);
    button.setAttribute('aria-label', [speaker.label, t('Play from {time}: {phrase}', {time: formatTime(segment.start), phrase: segment.text})].filter(Boolean).join('. '));
    const time = node('span', 'segment-time');
    time.append(icon('play'), node('span', '', formatTime(segment.start)));
    button.append(time);
    if (speaker.label) {
      const badge = node('span', 'segment-speaker', speaker.label);
      badge.dataset.speaker = speaker.tone;
      button.append(badge);
    }
    button.append(node('span', 'segment-text', segment.text));
    button.addEventListener('click', async () => {
      message();
      try { await playFrom(audio, segment.start, record.duration); syncPlayer(); }
      catch { message('Could not play audio. Press Play to retry.'); }
    });
    fragment.append(button);
  });
  if (!record.segments.length) {
    const copy = {pending: 'Waiting for transcription. Audio is available.', processing: 'Transcribing. Text will appear here.', no_speech: 'No speech detected. Audio is available.', failed: 'Processing failed. Audio is available.', unavailable: 'No transcript yet. Audio is available.'};
    fragment.append(node('p', 'empty-transcript', record.transcript_source === 'unavailable' ? t('Could not load the current transcript. Refresh to retry. Audio is available.') : t(copy[record.status] || copy.unavailable)));
  }
  $('transcript').replaceChildren(fragment);
  highlightedPhrase = null;
  turnButtons = $('transcript').querySelectorAll('.segment');
  findSegment = indexSegments(record.segments);
  $('transcript-find').hidden = !turnButtons.length;
  updateTurnSearch(record.segments, false, turnMatches[turnPosition]?.index);
  syncPlayer();
}

let canonicalRecap;
function renderRecap(record) {
  $('recording-title').textContent = record.summary?.title || t('Untitled recording');
  const summary = !record.summary_current && canonicalRecap?.id === record.id ? {...record.summary, overview: canonicalRecap.overview} : record.summary;
  renderProcessing($('recording-processing'), $('recording-summary'), {...record, summary});
}

function syncRecap(id, options) {
  if (state.detail?.id !== id) return;
  const progress = $('summary-progress');
  progress.hidden = !['queued', 'failed'].includes(options.job?.state);
  if (!progress.hidden) setLabel(progress, () => summaryStatus(options.job));
  if (typeof options.overview !== 'string') return;
  if (state.detail.summary_current) {
    if (state.detail.summary?.overview !== options.overview) refresh();
    return;
  }
  canonicalRecap = {id, overview: options.overview};
  renderRecap(state.detail);
}

async function select(id, open = true) {
  const request = ++state.request;
  summaryControls.open(null);
  $('summary-progress').hidden = true;
  $('summary-options').hidden = true;
  $('summary-options').open = false;
  turnQuery.value = '';
  turnMatches = [];
  audio.pause();
  audio.removeAttribute('src');
  audio.load();
  state.selected = id;
  state.detailFailed = false;
  canonicalRecap = null;
  state.detail = null;
  noteFeedback();
  showView(open ? 'recording' : state.view);
  message();
  renderList();
  state.waitingForParts = state.records.some(r => r.id === id && r.status === 'waiting_for_parts');
  if (open && mobile.matches) $('welcome-title').focus({preventScroll: true});
  if (state.waitingForParts) return;
  try {
    const record = await get(`/api/recordings/${id}`);
    if (request !== state.request) return;
    const focusTitle = state.view === 'recording' && mobile.matches && document.activeElement === $('welcome-title');
    state.detail = record;
    renderNoteActions();
    if (record.notes_unavailable) noteFeedback('Favorites and categories are temporarily unavailable.');
    showView();
    renderRecordingInfo(record);
    $('duration').textContent = formatTime(record.duration);
    $('seek').max = record.duration;
    $('seek').value = 0;
    audio.src = `/api/recordings/${id}/audio`;
    audio.playbackRate = Number($('speed').value);
    if (record.decode_warning) message('The recording may have audio gaps.');
    renderTranscript(record);
    $('recording-detail').scrollTop = 0;
    if (focusTitle) $('recording-title').focus({preventScroll: true});
    $('summary-options').hidden = !record.summary_editable;
    summaryControls.open(record.summary_editable ? id : null);
  } catch {
    if (request !== state.request) return;
    state.detail = null;
    state.detailFailed = true;
    showView();
  }
}

const summaryControls = mountRecordingSummary($('summary-controls'), {onOptions: syncRecap});

function refreshLanguage() {
  syncVisibilityButton();
  renderList();
  if (state.detail) {
    renderRecordingInfo(state.detail);
    renderTranscript(state.detail);
  }
}

function syncPlayer() {
  $('play').dataset.playing = String(!audio.paused);
  $('play').setAttribute('aria-label', t(audio.paused ? 'Play' : 'Pause'));
  $('elapsed').textContent = formatTime(audio.currentTime);
  const seek = $('seek');
  seek.value = audio.currentTime;
  const fraction = seek.max > 0 ? Math.min(1, Number(seek.value) / seek.max) : 0;
  seek.style.setProperty('--played', 100 * fraction + '%');
  const active = state.detail ? turnButtons[findSegment(audio.currentTime)] : undefined;
  if (active !== activeTurn) {
    activeTurn?.classList.remove('current');
    activeTurn?.removeAttribute('aria-current');
    active?.classList.add('current');
    active?.setAttribute('aria-current', 'true');
    activeTurn = active;
  }
}

async function refresh() {
  if (state.loading || state.deleting || state.noteWrite || $('delete-dialog').open) return;
  const noteVersion = state.noteVersion;
  state.loading = true;
  $('refresh').disabled = true;
  try {
    const {recordings, notes_unavailable: notesUnavailable} = await get('/api/recordings');
    if (noteVersion !== state.noteVersion) return;
    if (notesUnavailable) {
      const known = new Map(state.records.map(row => [row.id, row]));
      for (const row of recordings) {
        const previous = known.get(row.id);
        if (!row.note && previous?.note) {
          row.note = previous.note;
          row.summary = previous.summary;
        }
      }
    }
    const changed = JSON.stringify(recordings) !== JSON.stringify(state.records);
    state.records = recordings;
    $('connection').hidden = true;
    if (state.selected && !recordings.some(r => r.id === state.selected)) {
      audio.pause(); state.selected = null; state.detail = null; state.detailFailed = false; ++state.request;
      summaryControls.open(null);
      if (mobile.matches && state.view === 'recording') backToList();
      else showView();
    }
    if (changed || !recordings.length) renderList();
    if (!mobile.matches && !state.selected && recordings.length && state.view === 'recording') await select(recordings[0].id);
    else if (state.waitingForParts && state.view === 'recording' &&
             recordings.some(r => r.id === state.selected && r.status !== 'waiting_for_parts')) {
      await select(state.selected, false);
    } else if (state.detail && state.view === 'recording') {
      const id = state.selected;
      const request = state.request;
      const record = await get(`/api/recordings/${id}`);
      if (request !== state.request || noteVersion !== state.noteVersion || !state.detail) return;
      if (record.notes_unavailable && !record.note) {
        record.note = state.detail.note;
        if (state.detail.summary_current) {
          record.summary = state.detail.summary;
          record.summary_current = true;
          if (state.detail.processing?.summary) {
            record.processing = {...record.processing, summary: state.detail.processing.summary};
          }
        }
      }
      state.detail.note = record.note;
      state.detail.notes_unavailable = record.notes_unavailable;
      renderNoteActions();
      if (record.started_at !== state.detail.started_at || sourceLabel(record) !== sourceLabel(state.detail)
          || record.transcript_source !== state.detail.transcript_source || record.speaker_names_unavailable !== state.detail.speaker_names_unavailable || record.summary_current !== state.detail.summary_current || record.status !== state.detail.status || JSON.stringify([record.segments, record.summary, record.processing]) !== JSON.stringify([state.detail.segments, state.detail.summary, state.detail.processing])) {
        state.detail = record;
        renderRecordingInfo(record);
        renderTranscript(record);
        summaryControls.refresh(id);
      }
    }
  } catch {
    setLabel($('connection'), 'Cannot reach the audio library. Reconnecting…');
    $('connection').hidden = false;
    if (!state.records.length) renderList();
  } finally { state.loading = false; $('refresh').disabled = false; }
}

$('play').addEventListener('click', async () => { if (!state.detail) return; message(); if (!audio.paused) audio.pause(); else { try { await audio.play(); } catch { message('Audio unavailable. Refresh the recording and try again.'); } } });
$('back').addEventListener('click', () => { if (state.detail) seekTo(audio, audio.currentTime - 10, state.detail.duration); });
$('forward').addEventListener('click', () => { if (state.detail) seekTo(audio, audio.currentTime + 10, state.detail.duration); });
$('seek').addEventListener('input', () => { if (state.detail) { seekTo(audio, Number($('seek').value), state.detail.duration); syncPlayer(); } });
$('speed').addEventListener('change', () => { audio.playbackRate = Number($('speed').value); });
for (const event of ['timeupdate', 'play', 'pause', 'ended', 'loadedmetadata', 'seeked']) audio.addEventListener(event, syncPlayer);
audio.addEventListener('error', () => { if (state.detail && audio.getAttribute('src')) message('Could not load audio. Refresh the recording and try again.'); });
$('retry-recording').addEventListener('click', () => { if (state.selected) select(state.selected); });
$('refresh').addEventListener('click', refresh);
for (const button of document.querySelectorAll('[data-folder]')) button.addEventListener('click', async () => {
  const buttons = document.querySelectorAll('[data-folder]');
  buttons.forEach(item => { item.disabled = true; });
  $('folder-message').hidden = true;
  try {
    const response = await fetch(`/api/folders/${button.dataset.folder}/open`, {
      method: 'POST', headers: {'X-Omiloc-Request': 'open-folder'}, signal: AbortSignal.timeout(10000),
    });
    const result = await response.json();
    if (!response.ok) throw new Error(result.error || 'Could not open the folder.');
    setLabel($('folder-message'), 'Folder opened in Finder.');
  } catch (error) {
    setLabel($('folder-message'), error instanceof TypeError || error instanceof SyntaxError
      ? 'Library unavailable. Refresh the page and try again.'
      : error.name === 'TimeoutError' ? 'Response delayed. Check Finder.' : error.message);
  } finally {
    $('folder-message').hidden = false;
    buttons.forEach(item => { item.disabled = false; });
  }
});
$('delete').addEventListener('click', () => {
  if (!state.detail) return;
  state.deleteId = state.selected;
  $('delete-error').hidden = true;
  $('delete-dialog').showModal();
});
$('delete-cancel').addEventListener('click', () => $('delete-dialog').close());
$('delete-dialog').addEventListener('cancel', event => { if (state.deleting) event.preventDefault(); });
$('delete-confirm').addEventListener('click', async () => {
  if (state.deleting || !state.deleteId) return;
  state.deleting = true;
  $('delete-confirm').disabled = true;
  $('delete-cancel').disabled = true;
  setLabel($('delete-confirm'), 'Deleting…');
  audio.pause();
  try {
    const response = await fetch(`/api/recordings/${state.deleteId}`, {method: 'DELETE', headers: {'X-Omiloc-Request': 'delete'}, signal: AbortSignal.timeout(70000)});
    const result = await response.json();
    if (!response.ok) throw new Error(result.error || 'Could not delete the recording.');
    $('delete-dialog').close();
  } catch (error) {
    setLabel($('delete-error'), error.name === 'TimeoutError' ? 'Response delayed. Refresh the list to check the result.'
      : error instanceof TypeError ? 'Could not delete the recording.' : error.message);
    $('delete-error').hidden = false;
  } finally {
    state.deleting = false;
    $('delete-confirm').disabled = false;
    $('delete-cancel').disabled = false;
    setLabel($('delete-confirm'), 'Delete');
    await refresh();
  }
});
$('search').addEventListener('input', renderList);
for (const section of ['providers', 'templates']) {
  $(`settings-${section}-tab`).addEventListener('click', () => showSettingsSection(section));
}
$('back-to-recordings').addEventListener('click', backToList);
for (const [name, key] of [['archive', 'archived'], ['favorites', 'favorites'], ['ready', 'ready']]) {
  const control = $(`filter-${name}`);
  control.addEventListener('click', () => {
    state[key] = !state[key];
    control.classList.toggle('selected', state[key]);
    control.setAttribute('aria-pressed', String(state[key]));
    renderList();
  });
}
const visibilityDialog = $('visibility-dialog');
const visibilityButton = $('filter-visibility');
function fillVisibilityForm(values, category = '') {
  $('filter-category').value = category;
  $('filter-minimum-duration').value = values.minimumSeconds;
  $('filter-no-audio').checked = values.hideWithoutAudio;
  $('filter-no-speech').checked = values.hideNoSpeech;
}
function syncVisibilityButton() {
  const count = Number(visibility.minimumSeconds > 0) + Number(visibility.hideWithoutAudio) + Number(visibility.hideNoSpeech) + Number(!!state.category);
  visibilityButton.classList.toggle('selected', count > 0);
  visibilityButton.setAttribute('aria-label', count ? `${t('Filters')} (${count})` : t('Filters'));
  $('filter-count').textContent = count;
  $('filter-count').hidden = !count;
  $('clear-category').hidden = !state.category;
  if (state.category) {
    const name = t(categories.get(state.category)[1]);
    $('selected-category').textContent = name;
    $('clear-category').setAttribute('aria-label', t('Remove filter {name}', {name}));
  }
}
syncVisibilityButton();
visibilityButton.addEventListener('click', () => {
  fillVisibilityForm(visibility, state.category);
  visibilityDialog.showModal();
});
$('filter-reset').addEventListener('click', () => fillVisibilityForm(defaultVisibility));
$('filter-cancel').addEventListener('click', () => visibilityDialog.close());
$('visibility-form').addEventListener('submit', event => {
  event.preventDefault();
  state.category = $('filter-category').value;
  visibility = {
    minimumSeconds: $('filter-minimum-duration').valueAsNumber,
    hideWithoutAudio: $('filter-no-audio').checked,
    hideNoSpeech: $('filter-no-speech').checked,
  };
  try { localStorage.setItem(visibilityKey, JSON.stringify(visibility)); } catch { /* Keep filters for this visit. */ }
  syncVisibilityButton();
  visibilityDialog.close();
  renderList();
});
for (const key of categories.keys()) {
  for (const id of ['filter-category', 'note-category']) {
    const option = node('option');
    setLabel(option, () => t(categories.get(key)[1]));
    option.value = key;
    $(id).append(option);
  }
}
$('clear-category').addEventListener('click', () => {
  state.category = '';
  syncVisibilityButton();
  renderList();
  visibilityButton.focus();
});
$('folders').addEventListener('click', () => $('folders-dialog').showModal());
$('note-star').addEventListener('click', () => changeNote('starred'));
$('note-archive').addEventListener('click', () => changeNote('archived'));
$('note-category').addEventListener('change', event => changeNote('category', event.target.value));
document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
setInterval(() => { if (!document.hidden) refresh(); }, 5000);
for (const view of views) $(`view-${view}`).addEventListener('click', () => {
  showView(view);
  if (view === 'recording') refresh();
});
const activeRecordings = $('active-recordings');
activeRecordings.addEventListener('click', () => {
  showView('live');
  $('view-live').focus();
});
const controls = $('live-tuning');
mountLiveMonitor($('live-monitor'), {
  controls, refreshControls: mountLiveTuning(controls), onStages: providerSettings.updateAvailability,
  onSources(labels, activity) {
    activeRecordings.hidden = !labels.length;
    activeRecordings.dataset.tone = activity.tone;
    $('active-inputs').textContent = [...labels, activity.label].join(' · ');
  },
});
showView();
refresh();

if (document.modelContext?.registerTool) {
  const lifetime = new AbortController();
  addEventListener('pagehide', () => lifetime.abort(), {once: true});
  const tools = [
    {name: 'list_recordings', description: 'List the local recordings available in this library.',
      inputSchema: {type: 'object', properties: {}, additionalProperties: false},
      annotations: {readOnlyHint: true, untrustedContentHint: true},
      execute: async () => (await get('/api/recordings')).recordings.map(({id, started_at, source, duration, status}) => ({id, started_at, source, duration, status}))},
    {name: 'open_recording', description: 'Open a recording and its transcript on the page, without playing or deleting it.',
      inputSchema: {type: 'object', properties: {id: {type: 'string'}}, required: ['id'], additionalProperties: false},
      annotations: {readOnlyHint: false, untrustedContentHint: true},
      execute: async input => {
        if (typeof input?.id !== 'string' || !/^[A-Za-z0-9_-]+$/.test(input.id) || $('delete-dialog').open) throw new Error('Recording cannot be opened.');
        await openRecording(input.id);
        if (state.detail?.id !== input.id) throw new Error('Recording unavailable.');
        return {status: 'opened', segments: state.detail.segments.length};
      }},
  ];
  for (const tool of tools) {
    try { Promise.resolve(document.modelContext.registerTool(tool, {signal: lifetime.signal})).catch(() => {}); }
    catch { /* The visible controls work in browsers without this optional API. */ }
  }
}
