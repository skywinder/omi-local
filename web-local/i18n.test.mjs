import test from 'node:test';
import assert from 'node:assert/strict';
import {locale, mountLanguage, setAttributeLabel, setLabel, t} from './i18n.mjs';
import {categoryLabel} from './recording-categories.mjs';
import {speakerBadge} from './player.mjs';
import {processingFailure, processingRows} from './recording-processing.mjs';
import {summaryStatus} from './recording-summary.mjs';
import {tuningStatus} from './live-tuning.mjs';

function shell(context, stored, blocked = false) {
  let change;
  const picker = {addEventListener(event, handler) { change = handler; }};
  const header = {nodeType: 3, nodeValue: ' Recordings '};
  const build = {nodeType: 3, nodeValue: ' · Build 61'};
  const button = {
    nodeType: 1, attributes: [],
    setAttribute(name, nodeValue) { this.attributes.push({name, nodeValue}); },
    getAttributeNode(name) { return this.attributes.find(attr => attr.name === name); },
    set textContent(value) { this.firstChild = {nodeType: 3, nodeValue: value}; },
  };
  const nodes = [header, build, button];
  const doc = {
    documentElement: {}, getElementById: () => picker,
    createTreeWalker() {
      const items = nodes.values();
      return {nextNode() { return this.currentNode = items.next().value; }};
    },
  };
  for (const [name, value] of Object.entries({
    NodeFilter: {SHOW_TEXT: 4, SHOW_ELEMENT: 1}, Node: {TEXT_NODE: 3},
    localStorage: {
      getItem() { if (blocked) throw new Error(); return stored; },
      setItem(key, value) { if (blocked) throw new Error(); stored = value; },
    },
  })) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, name);
    Object.defineProperty(globalThis, name, {value, configurable: true});
    context.after(() => {
      if (previous) Object.defineProperty(globalThis, name, previous);
      else delete globalThis[name];
    });
  }
  mountLanguage(doc, () => {});
  return {header, build, button, nodes, doc, saved: () => stored,
    choose(value) { picker.value = value; change(); }};
}

test('only UI labels switch in place, including generated attributes and build numbers', context => {
  const ui = shell(context, 'fr');
  assert.equal(ui.doc.documentElement.lang, 'en');
  setLabel(ui.button, 'Delete');
  setAttributeLabel(ui.button, 'aria-label', 'Delete recording');
  const transcript = {nodeType: 3, nodeValue: 'Delete'};
  ui.nodes.push(ui.button.firstChild, transcript);
  ui.choose('ru');
  assert.equal(ui.saved(), 'ru');
  assert.equal(ui.header.nodeValue, ' Записи ');
  assert.equal(ui.build.nodeValue, ' · Сборка 61');
  assert.equal(ui.button.firstChild.nodeValue, 'Удалить');
  assert.equal(ui.button.attributes[0].nodeValue, 'Удалить запись');
  assert.equal(transcript.nodeValue, 'Delete');
  ui.choose('en');
  assert.equal(ui.button.firstChild.nodeValue, 'Delete');
  assert.equal(ui.header.nodeValue, ' Recordings ');
});

test('saved Russian labels preserve names, API values and untrusted content', context => {
  const ui = shell(context, 'ru');
  assert.equal(ui.doc.documentElement.lang, 'ru');
  assert.equal(locale(), 'ru-RU');
  assert.equal(categoryLabel('work'), '💼 Работа');
  assert.equal(speakerBadge({is_user: true}).label, 'Вы');
  assert.equal(speakerBadge({speaker_name: 'Work'}).label, 'Work');
  assert.equal(speakerBadge({speaker: 'SPEAKER_02'}).label, 'Участник 3');
  const [stage] = processingRows({stt: {status: 'ready', provider_name: 'Work'}});
  assert.deepEqual(stage, {stage: 'stt', label: 'Расшифровка', status: 'ready', text: 'Готово', detail: 'Work'});
  assert.match(processingFailure({status: 'failed', processing: {summary: {status: 'failed', error_code: 'http_401'}}}), /401.*ключ/);
  assert.equal(tuningStatus({available: true}), 'Сохранено для следующих эфиров.');
  assert.match(summaryStatus({state: 'queued', progress: {phase: 'sections', completed: 1, total: 2}}), /1\/2.*закрыть/);
  assert.equal(t('Play from {time}: {phrase}', {time: '0:04', phrase: '{time} <b>$&'}), 'Воспроизвести с 0:04. {time} <b>$&');
});

test('blocked browser storage does not prevent changing language', context => {
  const ui = shell(context, undefined, true);
  assert.equal(locale(), 'en-GB');
  ui.choose('ru');
  assert.equal(ui.header.nodeValue, ' Записи ');
  assert.equal(ui.saved(), undefined);
});
