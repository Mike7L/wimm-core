import { useCallback, useEffect, useRef, useState } from 'react';
import { toVisiblePlainText } from './markdownRender';
import { runPrefetchedPlayback } from './readAloudPipeline';
import type { DocumentBlock } from './types';

const MAX_CHUNK_LENGTH = 500;

/** On-device voices `wimm-cli speak` knows: TeraTTSv2 (`ru_*`, Alyona's engine) and Supertonic-3. */
export const READ_ALOUD_VOICES = [
  { id: 'ru_f2', label: 'Tera ru_f2 — женский (как у Алёны)' },
  { id: 'ru_f1', label: 'Tera ru_f1 — женский' },
  { id: 'ru_m1', label: 'Tera ru_m1 — мужской' },
  { id: 'ru_m5', label: 'Tera ru_m5 — мужской' },
  { id: 'F4', label: 'Supertonic F4 — светлый женский' },
  { id: 'F1', label: 'Supertonic F1 — мягкий женский' },
  { id: 'F2', label: 'Supertonic F2 — спокойный женский' },
  { id: 'F3', label: 'Supertonic F3 — яркий женский' },
  { id: 'F5', label: 'Supertonic F5 — тёплый женский' },
  { id: 'M5', label: 'Supertonic M5 — низкий мужской' },
  { id: 'M1', label: 'Supertonic M1 — чёткий мужской' },
  { id: 'M2', label: 'Supertonic M2 — энергичный мужской' },
  { id: 'M3', label: 'Supertonic M3 — сухой мужской' },
  { id: 'M4', label: 'Supertonic M4 — мягкий баритон' },
];

async function requestSpeech(text: string, voice: string, signal: AbortSignal): Promise<Blob> {
  const response = await fetch('/api/shoulders/tts', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ text, voice, speed: voice.startsWith('ru_') ? 1.05 : 1.0 }),
    signal,
  });
  if (!response.ok) throw new Error('Speech synthesis failed');
  return response.blob();
}

function readText(block: DocumentBlock): string {
  if (block.kind.type === 'hidden' || block.markdown.startsWith('**Редакция:')) return '';
  return toVisiblePlainText(block.markdown
    .replace(/!\[[^\]]*\]\([^)]+\)/g, '')
    .replace(/^\s*(?:#{1,6}\s+|>\s*|[-*+]\s+|\d+\.\s+)/gm, ''))
    .replace(/\s+([.,:;!?])/g, '$1');
}

function* speechChunks(text: string) {
  while (text.length > MAX_CHUNK_LENGTH) {
    const wordEnd = text.lastIndexOf(' ', MAX_CHUNK_LENGTH);
    const end = wordEnd > 0 ? wordEnd : MAX_CHUNK_LENGTH;
    yield text.slice(0, end);
    text = text.slice(end).trimStart();
  }
  if (text) yield text;
}

function playAudio(blob: Blob, signal: AbortSignal): Promise<void> {
  signal.throwIfAborted();
  const url = URL.createObjectURL(blob);
  const audio = new Audio(url);
  let cancel: () => void;
  return new Promise<void>((resolve, reject) => {
    cancel = () => {
      audio.pause();
      audio.removeAttribute('src');
      resolve();
    };
    signal.addEventListener('abort', cancel, { once: true });
    audio.onended = () => resolve();
    audio.onerror = () => reject(new Error('Audio playback failed'));
    audio.play().catch(reject);
  }).finally(() => {
    signal.removeEventListener('abort', cancel);
    URL.revokeObjectURL(url);
  });
}

export function useDocumentReadAloud() {
  const run = useRef<AbortController | null>(null);
  const [blockId, setBlockId] = useState<number | null>(null);
  const [error, setError] = useState('');

  const stop = useCallback(() => {
    run.current?.abort();
    run.current = null;
    setBlockId(null);
    setError('');
  }, []);

  useEffect(() => () => run.current?.abort(), []);

  const start = async (blocks: DocumentBlock[], voice: string, fromId?: number) => {
    stop();
    const items: Array<{ blockId: number; text: string }> = [];
    for (const block of blocks) {
      if (fromId !== undefined && block.id < fromId) continue;
      const text = readText(block);
      if (!text) continue;
      for (const textChunk of speechChunks(text)) {
        items.push({ blockId: block.id, text: textChunk });
      }
    }
    if (!items.length) return;
    const abort = new AbortController();
    run.current = abort;
    setBlockId(items[0].blockId);
    try {
      await runPrefetchedPlayback({
        items,
        signal: abort.signal,
        fetchAudio: (item, signal) => requestSpeech(item.text, voice, signal),
        playAudio,
        onItemStart: (item) => setBlockId(item.blockId),
      });
    } catch {
      if (!abort.signal.aborted) setError('Не удалось прочитать текст вслух.');
    } finally {
      if (run.current === abort) {
        run.current = null;
        setBlockId(null);
      }
    }
  };

  return { start, stop, blockId, error };
}
