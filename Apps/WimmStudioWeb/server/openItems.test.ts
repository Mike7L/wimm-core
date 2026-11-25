import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { DocumentBlock } from '../src/types.ts';
import { ANSWER_TEXT, buildOpenItems, listOpenItems, localDay, parseClosedItems } from './openItemsApi.ts';
import { parsePersonalDocument } from './documentApi.ts';

let nextId = 0;
const heading = (level: number, title: string): DocumentBlock => ({
  id: nextId++,
  kind: { type: 'heading', level },
  markdown: `${'#'.repeat(level)} ${title}`,
  sources: [],
  startOffset: 0,
  endOffset: 0,
});
const body = (markdown: string, sources: string[] = [], to?: string): DocumentBlock => ({
  id: nextId++,
  kind: { type: 'body' },
  markdown,
  sources,
  sourceDates: to ? { from: to, to, dated: sources.length, undated: 0, imported: 0 } : undefined,
  startOffset: 0,
  endOffset: 0,
});

test('marked paragraphs are listed with their topic, text and newest source day', () => {
  const car = body('13 ноября написал в ведомство; ответа нет [S41] **[D12]**', ['S41'], '2026-11-13');
  const blocks = [
    heading(1, 'Жизнь'),
    heading(2, 'Ведомства'),
    heading(3, 'Машина'),
    car,
    body('Обычный абзац без пометки [S40]', ['S40'], '2026-11-01'),
    heading(2, 'Деньги'),
    body('Вернуть долг соседу и спросить про залог **[D7]** **[D9]**'),
  ];
  const items = listOpenItems(blocks);
  assert.deepEqual(items.map((i) => i.number), [12, 7, 9]);
  assert.deepEqual(items[0], {
    number: 12,
    blockId: car.id,
    topic: 'Ведомства',
    heading: 'Машина',
    text: '13 ноября написал в ведомство; ответа нет [S41]',
    sourceCount: 1,
    lastSourceDay: '2026-11-13',
  });
  // Two markers on one paragraph: two matters with the same text, no heading below the topic.
  assert.equal(items[1].text, 'Вернуть долг соседу и спросить про залог');
  assert.equal(items[1].blockId, items[2].blockId);
  assert.equal(items[1].topic, 'Деньги');
  assert.equal(items[1].heading, undefined);
  assert.equal(items[1].lastSourceDay, undefined);
});

test('a placeholder, a plain reference and a heading are not matters', () => {
  const blocks = [
    heading(2, 'Раздел **[D3]**'),
    body('Секретарь ещё не пронумеровал **[D]**'),
    body('Ссылка [D12] без выделения'),
    { ...body('Скрытый блок **[D4]**'), kind: { type: 'hidden' } as const },
  ];
  assert.deepEqual(listOpenItems(blocks), []);
});

test('a paragraph above every level-2 heading takes the level-1 title', () => {
  const items = listOpenItems([heading(1, 'Жизнь'), body('Позвонить в банк **[D1]**'), body('Без заголовка выше'), heading(2, 'Деньги')]);
  assert.equal(items[0].topic, 'Жизнь');
  assert.equal(listOpenItems([body('Совсем без заголовков **[D2]**')])[0].topic, 'Документ');
});

test('the closed journal is read only under its own heading', () => {
  const queue = [
    '# Очередь',
    '',
    '## Открытые вопросы',
    '',
    '- **Q58** D3 упомянуто в вопросе [S41]',
    '',
    '## Закрытые дела',
    '',
    '- D12 · 2026-11-26 · S57 · Ведомства › Машина',
    '- D7 · 2026-11-25 · без источника · Деньги',
    'просто строка',
    '',
    '## Другое',
    '',
    '- D99 · 2026-01-01 · S1 · Не журнал',
  ].join('\n');
  assert.deepEqual(parseClosedItems(queue), [
    { number: 12, date: '2026-11-26', source: 'S57', path: 'Ведомства › Машина' },
    { number: 7, date: '2026-11-25', source: undefined, path: 'Деньги' },
  ]);
  assert.deepEqual(parseClosedItems(''), []);
  assert.equal(parseClosedItems(queue, 1).length, 1);
});

test('the payload joins the document, the journal and answers given on this screen', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'wimm-open-items-'));
  const previousBase = process.env.WIMM_INBOX_BASE_DIR;
  process.env.WIMM_INBOX_BASE_DIR = path.join(root, 'library');
  try {
    fs.mkdirSync(path.join(root, 'docs'), { recursive: true });
    fs.mkdirSync(path.join(root, 'secretary'), { recursive: true });
    const docPath = path.join(root, 'docs', 'doc.md');
    fs.writeFileSync(docPath, 'текст не важен: разбор подменён');
    fs.writeFileSync(path.join(root, 'secretary', 'review_queue.md'), '## Закрытые дела\n\n- D2 · 2026-11-20 · S5 · Деньги\n');
    const blocks = [heading(2, 'Ведомства'), body('Написал в ведомство [S41] **[D12]**', ['S41'], '2026-11-13')];
    const payload = buildOpenItems({ docPath, parse: () => ({ blocks, references: {} }) }, new Date(2026, 10, 25, 9, 0));
    assert.equal(payload.today, '2026-11-25');
    assert.equal(payload.items.length, 1);
    assert.equal(payload.items[0].answer, undefined);
    assert.deepEqual(payload.closed, [{ number: 2, date: '2026-11-20', source: 'S5', path: 'Деньги' }]);
  } finally {
    if (previousBase === undefined) delete process.env.WIMM_INBOX_BASE_DIR;
    else process.env.WIMM_INBOX_BASE_DIR = previousBase;
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('answers are the three fixed phrases of the note', () => {
  assert.deepEqual(ANSWER_TEXT, { done: 'сделано', open: 'ещё открыто', drop: 'больше не нужно' });
  assert.equal(localDay(new Date(2026, 0, 5, 23, 59)), '2026-01-05');
});

test('the document parser does not take a matter or question marker for a source', () => {
  const doc = [
    '## Ведомства',
    '',
    'Написал в ведомство; ответа нет [S41] [U3] **[D12]**',
    '',
    'Подал анкету [S42] **[Q58]** **[D]**',
    '',
    '[S41]: note://2026-11-13_10-00-00',
    '',
  ].join('\n');
  const { blocks } = parsePersonalDocument(doc);
  const bodies = blocks.filter((b) => b.kind.type === 'body');
  assert.deepEqual(bodies[0].sources, ['S41', 'U3']);
  assert.deepEqual(bodies[1].sources, ['S42']);
  const items = listOpenItems(blocks);
  assert.deepEqual(items.map((i) => [i.number, i.sourceCount]), [[12, 2]]);
});
