import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {runInNewContext} from 'node:vm';
import {locale, setLabel, setAttributeLabel, t} from './i18n.mjs';
import {processingFailure} from './recording-processing.mjs';
import {summaryStatus} from './recording-summary.mjs';
import {categories, categoryLabel} from './recording-categories.mjs';
import {findTurns, formatTime, indexSegments, speakerBadge} from './player.mjs';

// Execute the production controller with DOM/network seams; rendering has its own tests.
const source = readFileSync(new URL('./app.js', import.meta.url), 'utf8').replace(/^import .*;\n/gm, '');
const html = readFileSync(new URL('./index.html', import.meta.url), 'utf8');
function browser(narrow = false) {
  class Element {
    children = []; listeners = {}; attrs = {}; dataset = {}; value = ''; content = ''; hidden = false;
    style = {setProperty(name, value) { this[name] = value; }}; currentTime = 0; paused = true;
    classList = {
      names: new Set(),
      add(name) { this.names.add(name); },
      remove(name) { this.names.delete(name); },
      toggle(name, on) { if (on) this.add(name); else this.remove(name); },
      contains(name) { return this.names.has(name); },
    };
    get childElementCount() { return this.children.length; }
    append(...children) { this.children.push(...children); }
    replaceChildren(...children) { this.children = children; }
    set textContent(value) { this.content = value; this.children = []; }
    get textContent() { return this.content + this.children.map(child => child.textContent).join(''); }
    setAttribute(key, value) { this.attrs[key] = value; }
    getAttribute(key) { return this.attrs[key]; }
    removeAttribute(key) { delete this.attrs[key]; if (key === 'src') delete this.src; }
    addEventListener(event, listener) { this.listeners[event] = listener; }
    click() { return this.listeners.click?.(); }
    querySelectorAll(selector) {
      if (selector === '.segment') return this.children[0].children.filter(button => button.className === 'segment');
      return selector === '.recording' ? this.children[0].children.filter(card => card.dataset.recordingId) : [];
    }
    querySelector() { return null; }
    focus() { dom.activeElement = this; }
    getBoundingClientRect() { return {top: dom.cardPosition - (nodes.library.scrollTop || 0)}; }
    scrollIntoView() { dom.scrolled = this; }
    closest() { return this; }
    showModal() { this.open = true; }
    close() { this.open = false; this.listeners.close?.(); }
    pause() { this.paused = true; }
    load() {}
  }
  const nodes = Object.fromEntries([...html.matchAll(/\bid="([^"]+)"/g)].map(([, id]) => [id, new Element()]));
  const requests = [];
  const events = {};
  const entries = [null];
  let index = 0;
  const history = {
    get state() { return entries[index]; },
    pushState(state) { entries.splice(++index, entries.length, state); },
    back() { if (index > 0) events.popstate({state: entries[--index]}); },
    forward() { if (index + 1 < entries.length) events.popstate({state: entries[++index]}); },
  };
  const media = {matches: narrow, addEventListener(event, handler) { this[event] = handler; }};
  function resize(matches) {
    media.matches = matches;
    media.change();
  }
  const dom = {body: new Element(), cardPosition: 500,
      getElementById(id) { assert.ok(nodes[id], `HTML contains ${id}`); return nodes[id]; },
      createElement: () => new Element(), createDocumentFragment: () => new Element(),
      createTextNode: textContent => ({textContent}),
      querySelectorAll: () => [], addEventListener() {}};
  runInNewContext(source, {
    document: dom, history, performance, locale, setAttributeLabel, setLabel, t, icon: () => new Element(), mountLanguage() {},
    addEventListener: (event, listener) => { events[event] = listener; },
    formatTime, indexSegments, findTurns, speakerBadge, categories, categoryLabel, processingFailure,
    summaryStatus, mountRecordingSummary(root, {onOptions}) {
      dom.summaryUpdate = onOptions;
      return {open() {}, refresh() {}};
    },
    mountSettings: () => ({show() {}}),
    mountSummaryTemplates() {}, mountLiveTuning() {}, mountLiveMonitor() {}, renderProcessing() {},
    ResizeObserver: class { observe() {} },
    matchMedia: () => media, location: {hash: ''}, setInterval() {}, AbortSignal,
    fetch: (url, options) => new Promise(resolve => requests.push({url, options, reply: (body, ok = true) => resolve({ok, json: async () => body})})),
  });
  return {nodes, requests, dom, history, resize};
}
const record = {id: 'synthetic', started_at: '2026-10-29T10:00:00Z', source: 'CV1', duration: 20,
  preview: 'Сохранённая фраза', status: 'ready', segments: []};
async function settle() { for (let i = 0; i < 15; i++) await Promise.resolve(); }
function archiveButton(ui) { return ui.nodes.recordings.children[0].children.find(e => e.listeners.click); }

test('category changes apply only on submit and the chip clears just that filter', async () => {
  const {nodes, requests, dom} = browser(true);
  requests[0].reply({recordings: [
    {...record, note: {category: 'work'}}, {...record, id: 'second'}, {...record, id: 'silent', status: 'no_speech'},
  ]});
  await settle();
  const filters = nodes['filter-visibility'];
  filters.click();
  nodes['filter-category'].value = 'work';
  nodes['filter-cancel'].click();
  assert.equal(nodes.count.textContent, '3');
  filters.click();
  assert.equal(nodes['filter-category'].value, '');
  nodes['filter-category'].value = 'work';
  nodes['filter-minimum-duration'].valueAsNumber = 0;
  nodes['filter-no-speech'].checked = true;
  nodes['visibility-form'].listeners.submit({preventDefault() {}});
  assert.equal(filters.attrs['aria-label'], 'Filters (2)');
  assert.equal(nodes['selected-category'].textContent, 'Work');
  assert.equal(nodes.count.textContent, '1');
  nodes['clear-category'].click();
  assert.equal(dom.activeElement, filters);
  assert.equal(nodes.count.textContent, '2');
  assert.equal(nodes['clear-category'].hidden, true);
  assert.equal(nodes['filter-count'].textContent, '1');
  nodes.folders.click();
  assert.ok(nodes['folders-dialog'].open);
});

test('archive search matches local dates in both languages, time and trimmed text', async () => {
  const {nodes, requests} = browser();
  const started_at = new Date(2026, 9, 29, 10).toISOString();
  requests[0].reply({recordings: [{...record, started_at}]});
  await settle();
  for (const query of ['29 October', '29 октября', '2026-10-29', '10:00', ' ФРАЗА ', 'absent', '   ']) {
    nodes.search.value = query;
    nodes.search.listeners.input();
    assert.equal(nodes.count.textContent, query === 'absent' ? '0' : '1', query);
  }
});

test('recording toolbar reflects saved actions and follows playback with a focused slider', async () => {
  const {nodes, requests} = browser();
  requests[0].reply({recordings: [record]});
  await settle();
  const open = archiveButton({nodes}).click();
  requests[1].reply({...record, note: {starred: true, archived: false}});
  await open;
  assert.equal(nodes['note-star'].attrs['aria-label'], 'Remove from favorites');
  assert.equal(nodes['note-archive'].attrs.title, 'Archive');
  const save = nodes['note-archive'].click();
  const archived = {...record, note: {starred: true, archived: true}};
  requests[2].reply({note: archived.note});
  await settle();
  requests[3].reply({recordings: [archived]});
  await settle();
  requests[4].reply(archived);
  await save;
  assert.equal(nodes['note-archive'].attrs['aria-label'], 'Restore from archive');
  assert.equal(nodes['note-archive'].dataset.archived, 'true');
  nodes.seek.focus();
  nodes.audio.currentTime = 5;
  nodes.audio.listeners.timeupdate();
  assert.equal(nodes.seek.value, 5);
  assert.equal(nodes.seek.style['--played'], '25%');
});

test('the current turn follows playback, silence, seeking and transcript replacement', async () => {
  const ui = browser();
  const {nodes, requests} = ui;
  const segments = [{start: 0, end: 2, text: 'First'}, {start: 3, end: 5, text: 'Next'}];
  requests[0].reply({recordings: [record]});
  await settle();
  const open = archiveButton(ui).click();
  requests[1].reply({...record, segments});
  await open;

  function checkCurrent(index) {
    const buttons = nodes.transcript.querySelectorAll('.segment');
    assert.equal(buttons.length, 2);
    buttons.forEach((button, i) => {
      assert.equal(button.classList.contains('current'), i === index);
      assert.equal(button.getAttribute('aria-current'), i === index ? 'true' : undefined);
    });
  }
  checkCurrent(0);
  nodes.audio.currentTime = 2;
  nodes.audio.listeners.timeupdate();
  checkCurrent(-1);
  nodes.audio.currentTime = 3;
  nodes.audio.listeners.timeupdate();
  checkCurrent(1);
  nodes.audio.currentTime = 1;
  nodes.audio.listeners.seeked();
  checkCurrent(0);

  const refresh = nodes.refresh.click();
  requests[2].reply({recordings: [record]});
  await settle();
  requests[3].reply({...record, segments: [{...segments[0], end: 3, text: 'Edited'}, segments[1]]});
  await refresh;
  assert.match(nodes.transcript.textContent, /Edited/);
  checkCurrent(0);
  nodes.audio.currentTime = 2;
  nodes.audio.listeners.timeupdate();
  checkCurrent(0);
});

test('collapsed summary options surface generation and failure for the open recording only', async () => {
  const {nodes, requests, dom} = browser();
  requests[0].reply({recordings: [record]});
  await settle();
  const open = archiveButton({nodes}).click();
  requests[1].reply({...record, summary_editable: true});
  await open;
  const status = nodes['summary-progress'];
  dom.summaryUpdate(record.id, {job: {state: 'queued', progress: {phase: 'waiting'}}});
  assert.equal(status.hidden, false);
  assert.match(status.textContent, /Summary queued/);
  dom.summaryUpdate('previous', {job: {state: 'ready'}});
  assert.equal(status.hidden, false);
  dom.summaryUpdate(record.id, {job: {state: 'failed', error: 'timeout'}});
  assert.match(status.textContent, /timed out/);
  dom.summaryUpdate(record.id, {job: {state: 'ready'}});
  assert.equal(status.hidden, true);
});

test('waiting card opens its status without requesting detail or audio and respects visibility', async () => {
  const ui = browser();
  ui.requests[0].reply({recordings: [{...record, status: 'waiting_for_parts', has_audio: false}]});
  await settle();
  assert.match(archiveButton(ui).textContent, /Waiting for upload/);
  await archiveButton(ui).click();
  assert.equal(ui.requests.length, 1);
  assert.equal(ui.nodes.welcome.hidden, false);
  assert.equal(ui.nodes['welcome-title'].textContent, 'Waiting for upload');
  assert.equal(ui.nodes.player.hidden, true);
  assert.equal(ui.nodes['retry-recording'].hidden, true);
  ui.nodes['filter-no-audio'].checked = true;
  ui.nodes['visibility-form'].listeners.submit({preventDefault() {}});
  assert.equal(ui.nodes.count.textContent, '0');
});

test('a selected upload opens when ready and keyboard focus survives the list refresh', async () => {
  const ui = browser();
  ui.requests[0].reply({recordings: [{...record, status: 'waiting_for_parts'}]});
  await settle();
  archiveButton(ui).focus();
  await archiveButton(ui).click();
  assert.equal(ui.dom.activeElement, archiveButton(ui));
  const refresh = ui.nodes.refresh.click();
  ui.requests[1].reply({recordings: [record]});
  await settle();
  assert.equal(ui.requests[2].url, '/api/recordings/synthetic');
  ui.requests[2].reply(record);
  await refresh;
  assert.equal(ui.dom.activeElement, archiveButton(ui));
  assert.equal(ui.nodes['recording-detail'].hidden, false);
  assert.equal(ui.nodes.player.hidden, false);
});

test('mobile detail reveals a waiting upload but respects focus changes during a slow read', async () => {
  const ui = browser(true);
  ui.requests[0].reply({recordings: [{...record, id: 'waiting', status: 'waiting_for_parts'}, record]});
  await settle();
  await archiveButton(ui).click();
  assert.equal(ui.dom.activeElement, ui.nodes['welcome-title']);
  assert.equal(ui.dom.body.dataset.view, 'recording');
  ui.nodes['back-to-recordings'].click();
  assert.equal(ui.dom.activeElement, archiveButton(ui));
  const selection = ui.nodes.recordings.children[0].children.find(card => card.dataset.recordingId === record.id).click();
  ui.history.back();
  ui.nodes.search.focus();
  ui.requests[1].reply(record);
  await selection;
  assert.equal(ui.dom.activeElement, ui.nodes.search);
  assert.equal(ui.dom.body.dataset.view, 'library');
  assert.equal(ui.nodes.player.hidden, true);
});

test('retry opens the selected recording after a transient detail error', async () => {
  const ui = browser();
  ui.requests[0].reply({recordings: [record]}); await settle();
  const first = archiveButton(ui).click();
  ui.requests[1].reply({}, false); await first;
  assert.equal(ui.nodes.player.hidden, true);
  assert.equal(ui.nodes['retry-recording'].hidden, false);
  ui.nodes['retry-recording'].click();
  assert.equal(ui.requests[2].url, ui.requests[1].url);
  ui.requests[2].reply(record); await settle();
  assert.equal(ui.nodes['recording-detail'].hidden, false);
  assert.equal(ui.nodes.player.hidden, false);
  assert.equal(ui.nodes.audio.src, '/api/recordings/synthetic/audio');
});

test('mobile history restores the list, selection and filters without exposing a recording ID', async () => {
  const ui = browser(true);
  const {nodes, dom, history, requests} = ui;
  assert.equal(dom.body.dataset.view, 'library');
  requests[0].reply({recordings: [{...record, note: {starred: true}}]});
  await settle();
  nodes.search.value = 'фраза';
  nodes['filter-favorites'].click();
  nodes.library.scrollTop = 370;
  const open = archiveButton(ui).click();
  assert.ok(!JSON.stringify(history.state).includes(record.id));
  assert.equal(dom.body.dataset.view, 'recording');
  requests[1].reply(record);
  await open;
  assert.equal(dom.activeElement, nodes['recording-title']);
  nodes.delete.click();
  history.back();
  assert.equal(nodes['delete-dialog'].open, false);
  assert.equal(dom.body.dataset.view, 'recording');
  nodes.audio.paused = false;
  nodes.library.scrollTop = 0;
  history.back();
  assert.equal(dom.body.dataset.view, 'library');
  assert.equal(nodes.audio.paused, true);
  assert.equal(nodes.search.value, 'фраза');
  assert.equal(nodes['filter-favorites'].attrs['aria-pressed'], 'true');
  assert.equal(nodes.library.scrollTop, 370);
  assert.equal(dom.activeElement, archiveButton(ui));
  history.forward();
  assert.equal(dom.body.dataset.view, 'recording');
  assert.equal(nodes.player.hidden, false);
  dom.cardPosition += 120;
  nodes['back-to-recordings'].click();
  assert.equal(dom.body.dataset.view, 'library');
  assert.equal(nodes.library.scrollTop, 490);
  assert.equal(requests.length, 2);
});

test('rotating between desktop and mobile keeps just one history entry for detail', async () => {
  const ui = browser(false);
  const {nodes, requests, history, dom, resize} = ui;
  const next = {...record, id: 'other'};
  requests[0].reply({recordings: [record, next]});
  await settle();
  const open = archiveButton(ui).click();
  requests[1].reply(record);
  await open;
  resize(true);
  history.back();
  assert.equal(dom.body.dataset.view, 'library');
  history.forward();
  assert.equal(dom.body.dataset.view, 'recording');

  resize(false);
  nodes['view-live'].click();
  resize(true);
  nodes['view-library'].click();
  const reopen = nodes.recordings.querySelectorAll('.recording')[1].click();
  requests[2].reply(next);
  await reopen;
  assert.deepEqual(Object.keys(history.state), ['omilocDetail']);
  history.back();
  assert.equal(dom.body.dataset.view, 'library');
  history.forward();
  assert.equal(dom.body.dataset.view, 'recording');
  resize(false);
  history.back();
  resize(true);
  nodes['back-to-recordings'].click();
  assert.equal(dom.body.dataset.view, 'library');
});

test('mobile Back works after a failed read and a removed recording never opens its neighbor', async () => {
  const {nodes, dom, requests} = browser(true);
  const next = {...record, id: 'other'};
  requests[0].reply({recordings: [record, next]});
  await settle();
  const attempt = archiveButton({nodes}).click();
  requests[1].reply({}, false);
  await attempt;
  assert.equal(nodes['retry-recording'].hidden, false);
  nodes['back-to-recordings'].click();
  assert.equal(dom.body.dataset.view, 'library');
  const open = archiveButton({nodes}).click();
  requests[2].reply(record);
  await open;
  const refresh = nodes.refresh.click();
  requests[3].reply({recordings: [next]});
  await refresh;
  assert.equal(dom.body.dataset.view, 'library');
  assert.equal(requests.length, 4);
  assert.equal(dom.activeElement, nodes.search);
});
