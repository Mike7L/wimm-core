// Open matters for the «Дела» screen: paragraphs of the personal document that carry a
// `**[D12]**` marker (docs/Open_Items_Markers_Plan_2026-11-25.md, step 8).
//
// Read-only over the document and secretary/review_queue.md. The marker's form is owned by
// `SecretaryOpenItems` (WimmSecretary/SecretaryOpenItems.swift); the expressions here are a
// port, keep them in step. Code never decides that a paragraph is a matter, never closes one
// and never reads a deadline out of the text: the age shown is the date of the newest source
// the paragraph cites. An answer is an ordinary note «По D12 — сделано» the next pass reads.

import fs from 'node:fs';
import path from 'node:path';
import type { IncomingMessage, ServerResponse } from 'node:http';
import type { DocumentBlock } from '../src/types.ts';
import type { ClosedItem, OpenItem, OpenItemAnswer, OpenItemsPayload } from '../src/openItemsTypes.ts';
import { createNoteViaMcp, readOptional, resolveNoteCli, seenDirectory, workspaceRoot, type InboxDeps } from './inboxApi.ts';

/** `SecretaryOpenItems.marker`. */
const MARKER = /\*\*\[D(\d+)\]\*\*/g;
/** `SecretaryOpenItems.anyMarker`: a marker or a placeholder with the blanks before it. */
const ANY_MARKER = /[ \t]*\*\*\[D\d*\]\*\*/g;
/** `SecretaryOpenItems.journalLine` plus the fields Wimm writes after the number. */
const JOURNAL_LINE = /^[ \t]*-[ \t]+D(\d+)\b(.*)$/;
const JOURNAL_HEADING = '## закрытые дела';
/** A source id in a journal line; «без источника» is not one. */
const SOURCE_ID = /^[SUW]\d+$/;

export const ANSWER_TEXT: Record<OpenItemAnswer, string> = {
  done: 'сделано',
  open: 'ещё открыто',
  drop: 'больше не нужно',
};

const headingTitle = (block: DocumentBlock) => block.markdown.trim().replace(/^#+/, '').trim();

/** Marked paragraphs in document order; a paragraph with two markers is listed twice. */
export function listOpenItems(blocks: DocumentBlock[]): OpenItem[] {
  const items: OpenItem[] = [];
  let top: string | undefined;
  let heading: string | undefined;
  for (const block of blocks) {
    if (block.kind.type === 'heading') {
      heading = headingTitle(block);
      if (block.kind.level <= 2) top = heading;
      continue;
    }
    if (block.kind.type !== 'body' || !block.markdown.includes('**[D')) continue;
    const text = block.markdown.replace(ANY_MARKER, '').trim();
    for (const match of block.markdown.matchAll(MARKER)) {
      items.push({
        number: Number(match[1]),
        blockId: block.id,
        topic: top ?? 'Документ',
        heading: heading && heading !== top ? heading : undefined,
        text,
        sourceCount: block.sources.length,
        lastSourceDay: block.sourceDates?.to || undefined,
      });
    }
  }
  return items;
}

/** Lines of «Закрытые дела» in secretary/review_queue.md, newest first as Wimm writes them. */
export function parseClosedItems(queue: string, limit = 50): ClosedItem[] {
  const closed: ClosedItem[] = [];
  let inside = false;
  for (const line of queue.split('\n')) {
    if (line.startsWith('## ')) {
      inside = line.trim().toLowerCase() === JOURNAL_HEADING;
      continue;
    }
    if (!inside) continue;
    const match = JOURNAL_LINE.exec(line);
    if (!match) continue;
    const [date, source, ...rest] = match[2].split(' · ').map((s) => s.trim()).filter(Boolean);
    closed.push({
      number: Number(match[1]),
      date: /^\d{4}-\d{2}-\d{2}$/.test(date ?? '') ? date : undefined,
      source: source && SOURCE_ID.test(source) ? source : undefined,
      path: rest.join(' · ') || undefined,
    });
    if (closed.length >= limit) break;
  }
  return closed;
}

// MARK: - Answers given on this screen (read marks stay outside the workspace)

type AnswerState = Record<string, { answer: OpenItemAnswer; at: string }>;

function answersFile(docPath: string): string {
  return path.join(seenDirectory(docPath), 'open-items.json');
}

function loadAnswers(docPath: string): AnswerState {
  try {
    const parsed = JSON.parse(fs.readFileSync(answersFile(docPath), 'utf8')) as { answers?: AnswerState };
    return parsed.answers ?? {};
  } catch {
    return {};
  }
}

/** Keeps only answers to matters still marked: a closed number is forgotten here. */
function saveAnswer(docPath: string, open: ReadonlySet<number>, number: number, answer: OpenItemAnswer, at: string) {
  const answers: AnswerState = {};
  for (const [key, value] of Object.entries(loadAnswers(docPath))) if (open.has(Number(key))) answers[key] = value;
  answers[String(number)] = { answer, at };
  const file = answersFile(docPath);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify({ answers }), 'utf8');
  fs.renameSync(tmp, file);
}

export function localDay(now = new Date()): string {
  const pad = (n: number) => String(n).padStart(2, '0');
  return `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}`;
}

export function buildOpenItems(deps: Pick<InboxDeps, 'docPath' | 'parse'>, now = new Date()): OpenItemsPayload {
  const { blocks } = deps.parse(fs.readFileSync(deps.docPath, 'utf8'));
  const answers = loadAnswers(deps.docPath);
  const items = listOpenItems(blocks).map((item) => {
    const given = answers[String(item.number)];
    return given ? { ...item, answer: given.answer, answeredAt: given.at } : item;
  });
  const root = workspaceRoot(deps.docPath);
  return {
    today: localDay(now),
    items,
    closed: parseClosedItems(readOptional(root && path.join(root, 'secretary', 'review_queue.md'))),
  };
}

function json(res: ServerResponse, status: number, body: unknown) {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(body));
}

/** Returns true when the request was an open-items route. */
export async function handleOpenItems(req: IncomingMessage, res: ServerResponse, url: URL, deps: InboxDeps): Promise<boolean> {
  if (!url.pathname.startsWith('/api/open-items')) return false;

  if (req.method === 'GET' && url.pathname === '/api/open-items') {
    json(res, 200, buildOpenItems(deps));
    return true;
  }

  // The same path as an answer to a question: a note the next pass reads. No model call,
  // no edit of the document or the queue; the marker goes only when the secretary closes it.
  if (req.method === 'POST' && url.pathname === '/api/open-items/answer') {
    const body = await deps.readJsonBody(req);
    const number = Number(body.number);
    const answer = body.answer as OpenItemAnswer;
    if (!Number.isInteger(number) || !Object.hasOwn(ANSWER_TEXT, answer)) {
      return json(res, 400, { error: 'Нужны номер дела и ответ' }), true;
    }
    const { blocks } = deps.parse(fs.readFileSync(deps.docPath, 'utf8'));
    const open = new Set(listOpenItems(blocks).map((item) => item.number));
    if (!open.has(number)) return json(res, 404, { error: `D${number} нет среди открытых дел` }), true;
    const bin = resolveNoteCli(deps);
    if (!bin) return json(res, 503, { error: 'wimm-cli не найден: ответ не сохранён' }), true;
    const noteText = `По D${number} — ${ANSWER_TEXT[answer]}`;
    const file = await createNoteViaMcp(bin, `Ответ по D${number}`, noteText);
    const at = new Date().toISOString().replace(/\.\d{3}Z$/, 'Z');
    saveAnswer(deps.docPath, open, number, answer, at);
    json(res, 200, { ok: true, noteText, file, answer, answeredAt: at });
    return true;
  }

  json(res, 404, { error: 'Not found' });
  return true;
}
