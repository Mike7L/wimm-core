import { useCallback, useEffect, useMemo, useState } from 'react';
import { Check, FileText, RotateCcw, X } from 'lucide-react';
import type { OpenItem, OpenItemAnswer, OpenItemsPayload } from './openItemsTypes';
import {
  GEOMETRY,
  RING_DAYS,
  captionArc,
  lastMentionDay,
  layoutOrbit,
  orbitRadius,
  type OrbitState,
} from './orbits';
import { plain, plural } from './feed/feedText';
import { formatDay } from './sourceDateFormat';

// «Дела»: open matters (paragraphs marked `**[D12]**`) as circles around today.
// The further from the centre, the longer the paragraph has had no new source.
// An answer is an ordinary note «По D12 — сделано»; the marker itself goes only
// when the secretary closes it on a pass.

interface OrbitsPanelProps {
  open: boolean;
  /** Document revision: the screen reloads when it changes. */
  rev?: string;
  onOpenBlock: (blockId: number) => void;
}

const STATE_STYLE: Record<OrbitState, { dot: string; label: string; chip: string }> = {
  fresh: { dot: 'fill-emerald-400/20 stroke-emerald-400', label: 'fill-emerald-100', chip: 'bg-emerald-400/15 text-emerald-200' },
  quiet: { dot: 'fill-amber-400/20 stroke-amber-400', label: 'fill-amber-100', chip: 'bg-amber-400/15 text-amber-200' },
  forgotten: { dot: 'fill-rose-400/25 stroke-rose-400', label: 'fill-rose-100', chip: 'bg-rose-400/15 text-rose-200' },
  undated: { dot: 'fill-zinc-500/20 stroke-zinc-500', label: 'fill-zinc-300', chip: 'bg-zinc-700/50 text-zinc-300' },
};

const ANSWERS: Array<{ answer: OpenItemAnswer; label: string; said: string; icon: typeof Check }> = [
  { answer: 'done', label: 'Сделано', said: 'сделано', icon: Check },
  { answer: 'open', label: 'Ещё открыто', said: 'ещё открыто', icon: RotateCcw },
  { answer: 'drop', label: 'Больше не нужно', said: 'больше не нужно', icon: X },
];

const dayForms: [string, string, string] = ['день', 'дня', 'дней'];
const clip = (text: string, n: number) => (text.length > n ? `${text.slice(0, n).replace(/\s+\S*$/, '')}…` : text);

function ageText(days: number | null): string {
  if (days === null) return 'источники без даты';
  if (days === 0) return 'запись сегодня';
  return `${days} ${plural(days, dayForms)} без записей`;
}

export function OrbitsPanel({ open, rev, onOpenBlock }: OrbitsPanelProps) {
  const [payload, setPayload] = useState<OpenItemsPayload | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [selected, setSelected] = useState<number | null>(null);
  const [extra, setExtra] = useState(0);
  const [sending, setSending] = useState<OpenItemAnswer | null>(null);
  const [sendError, setSendError] = useState<string | null>(null);

  const load = useCallback(async () => {
    try {
      const res = await fetch('/api/open-items', { cache: 'no-store' });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
      setPayload(data as OpenItemsPayload);
      setError(null);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  }, []);

  useEffect(() => {
    if (open) void load();
  }, [open, rev, load]);

  const items = payload?.items ?? [];
  const today = payload?.today ?? '';
  const { sectors, dots } = useMemo(() => layoutOrbit(items, today, extra), [items, today, extra]);
  const dotOf = useMemo(() => new Map(dots.map((d) => [d.number, d])), [dots]);
  const current = items.find((item) => item.number === selected) ?? null;

  const counts = useMemo(() => {
    const result: Record<OrbitState, number> = { fresh: 0, quiet: 0, forgotten: 0, undated: 0 };
    for (const dot of dots) result[dot.state] += 1;
    return result;
  }, [dots]);

  /** Quietest first: the ones most likely to be forgotten lead the list. */
  const byAge = useMemo(
    () => [...items].sort((a, b) => (dotOf.get(b.number)?.days ?? -1) - (dotOf.get(a.number)?.days ?? -1)),
    [items, dotOf]
  );

  const answer = async (item: OpenItem, kind: OpenItemAnswer) => {
    setSending(kind);
    setSendError(null);
    try {
      const res = await fetch('/api/open-items/answer', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ number: item.number, answer: kind }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
      await load();
    } catch (err) {
      setSendError(err instanceof Error ? err.message : String(err));
    } finally {
      setSending(null);
    }
  };

  const g = GEOMETRY;

  return (
    <section aria-label="Дела" className="h-full overflow-y-auto bg-zinc-950 text-zinc-100">
      <div className="mx-auto w-full max-w-6xl px-4 py-4 md:px-6 md:py-5">
        <header className="flex flex-wrap items-baseline gap-x-4 gap-y-1">
          <h1 className="text-lg font-semibold">Дела</h1>
          <p className="text-sm text-zinc-400">
            {items.length > 0
              ? `Открыто ${items.length}. Чем дальше от центра, тем дольше о деле нет записей.`
              : 'Открытые дела из документа.'}
          </p>
          {payload && payload.closed.length > 0 && (
            <p className="text-sm text-zinc-500">Закрыто: {payload.closed.length}</p>
          )}
        </header>

        {error && (
          <p role="alert" className="mt-4 rounded-lg border border-rose-500/40 bg-rose-500/10 px-3 py-2 text-sm text-rose-200">
            Не удалось прочитать дела: {error}
          </p>
        )}

        {payload && items.length === 0 && !error && (
          <div className="mx-auto mt-16 max-w-md text-center">
            <p className="text-base text-zinc-200">В документе пока нет помеченных дел</p>
            <p className="mt-2 text-sm text-zinc-400">
              Дело — это абзац с пометкой вида <code className="rounded bg-zinc-800 px-1 py-0.5 text-zinc-200">**[D12]**</code>. Пометки ставит
              секретарь на проходе; как только появится первая, она будет здесь.
            </p>
          </div>
        )}

        {items.length > 0 && (
          <div className="mt-4 grid gap-6 md:grid-cols-[minmax(0,1fr)_340px]">
            <div className="min-w-0">
              <div className="grid grid-cols-3 gap-2">
                <Stat label="Свежие" hint="до 3 дней" value={counts.fresh} tone="text-emerald-300" />
                <Stat label="Затихают" hint="до 2 недель" value={counts.quiet} tone="text-amber-300" />
                <Stat label="Забыты" hint="дольше 2 недель" value={counts.forgotten} tone="text-rose-300" />
              </div>

              <div className="mt-3 flex items-center gap-3">
                <label htmlFor="orbits-extra" className="shrink-0 text-sm text-zinc-400">
                  Если молчать ещё
                </label>
                <input
                  id="orbits-extra"
                  type="range"
                  min={0}
                  max={30}
                  step={1}
                  value={extra}
                  onChange={(e) => setExtra(Number(e.target.value))}
                  className="min-w-0 flex-1 accent-amber-400"
                />
                <span className="w-16 shrink-0 text-right text-sm tabular-nums text-zinc-200">
                  {extra} {plural(extra, dayForms)}
                </span>
              </div>

              <svg
                viewBox="0 0 680 660"
                className="mx-auto mt-1 block w-full max-w-[720px]"
                role="group"
                aria-label="Орбиты открытых дел"
                onClick={() => setSelected(null)}
              >
                {RING_DAYS.map((ring) => (
                  <circle
                    key={ring.days}
                    cx={g.cx}
                    cy={g.cy}
                    r={orbitRadius(ring.days)}
                    className="fill-none stroke-zinc-700"
                    strokeWidth={0.75}
                    strokeDasharray="3 5"
                  />
                ))}
                {counts.undated > 0 && (
                  <circle cx={g.cx} cy={g.cy} r={g.undated} className="fill-none stroke-zinc-800" strokeWidth={0.75} />
                )}
                {sectors.length > 1 &&
                  sectors.slice(1).map((sector) => {
                    const a = (sector.start * Math.PI) / 180;
                    return (
                      <line
                        key={`spoke-${sector.topic}`}
                        x1={g.cx + 40 * Math.cos(a)}
                        y1={g.cy + 40 * Math.sin(a)}
                        x2={g.cx + (g.undated + 14) * Math.cos(a)}
                        y2={g.cy + (g.undated + 14) * Math.sin(a)}
                        className="stroke-zinc-800"
                        strokeWidth={0.75}
                      />
                    );
                  })}
                {sectors.map((sector, index) => {
                  const arc = captionArc(sector);
                  return (
                    <g key={`caption-${sector.topic}`}>
                      <path id={`orbit-caption-${index}`} d={arc.d} fill="none" />
                      <text className="fill-zinc-400 text-[13px]">
                        <textPath href={`#orbit-caption-${index}`} startOffset="50%" textAnchor="middle">
                          {clip(sector.topic, Math.max(3, Math.floor(arc.length / 8)))}
                        </textPath>
                      </text>
                    </g>
                  );
                })}
                {RING_DAYS.map((ring) => (
                  <text
                    key={`ring-${ring.days}`}
                    x={g.cx}
                    y={g.cy - orbitRadius(ring.days)}
                    textAnchor="middle"
                    dominantBaseline="central"
                    className="fill-zinc-400 stroke-zinc-950 text-[11px]"
                    strokeWidth={5}
                    paintOrder="stroke"
                  >
                    {ring.label}
                  </text>
                ))}
                <circle cx={g.cx} cy={g.cy} r={30} className="fill-zinc-800 stroke-zinc-700" strokeWidth={0.75} />
                <text x={g.cx} y={g.cy} textAnchor="middle" dominantBaseline="central" className="fill-zinc-300 text-[12px]">
                  сегодня
                </text>

                {items.map((item) => {
                  const dot = dotOf.get(item.number);
                  if (!dot) return null;
                  const style = STATE_STYLE[dot.state];
                  const waiting = item.answer === 'done' || item.answer === 'drop';
                  const active = item.number === selected;
                  return (
                    <g
                      key={item.number}
                      role="button"
                      tabIndex={0}
                      aria-label={`D${item.number}, ${item.topic}, ${ageText(dot.days)}`}
                      aria-pressed={active}
                      className="cursor-pointer outline-none [&:focus-visible>circle]:stroke-[3]"
                      style={{ transform: `translate(${dot.x.toFixed(1)}px, ${dot.y.toFixed(1)}px)`, transition: 'transform 600ms ease' }}
                      onClick={(e) => {
                        e.stopPropagation();
                        setSelected(item.number);
                        setSendError(null);
                      }}
                      onKeyDown={(e) => {
                        if (e.key !== 'Enter' && e.key !== ' ') return;
                        e.preventDefault();
                        setSelected(item.number);
                        setSendError(null);
                      }}
                    >
                      <title>{clip(plain(item.text), 90)}</title>
                      <circle
                        r={dot.r}
                        className={waiting ? `fill-transparent ${style.dot.split(' ')[1]}` : style.dot}
                        strokeWidth={active ? 3 : 1}
                        strokeDasharray={waiting ? '3 3' : undefined}
                      />
                      <text textAnchor="middle" dominantBaseline="central" className={`${style.label} text-[11px] font-medium`}>
                        {item.number}
                      </text>
                    </g>
                  );
                })}
              </svg>
              <p className="text-center text-xs text-zinc-500">
                Размер круга — сколько источников у абзаца. Пунктирный круг — ответ дан, пометку снимет секретарь.
              </p>
            </div>

            <div className="min-w-0 space-y-4">
              <div className="rounded-xl border border-zinc-800 bg-zinc-900 p-4 md:sticky md:top-4 md:z-10">
                {current ? (
                  <ItemCard
                    item={current}
                    days={dotOf.get(current.number)?.days ?? null}
                    state={dotOf.get(current.number)?.state ?? 'undated'}
                    extra={extra}
                    sending={sending}
                    error={sendError}
                    onAnswer={(kind) => void answer(current, kind)}
                    onOpenBlock={() => onOpenBlock(current.blockId)}
                  />
                ) : (
                  <p className="text-sm text-zinc-400">Выберите круг или строку списка: здесь появится абзац и три ответа.</p>
                )}
              </div>

              <div>
                <h2 className="px-1 text-xs font-medium tracking-wide text-zinc-500">Самые тихие сверху</h2>
                <ul className="mt-1.5 divide-y divide-zinc-800/80 rounded-xl border border-zinc-800">
                  {byAge.map((item) => {
                    const dot = dotOf.get(item.number);
                    const state = dot?.state ?? 'undated';
                    return (
                      <li key={item.number}>
                        <button
                          type="button"
                          onClick={() => {
                            setSelected(item.number);
                            setSendError(null);
                          }}
                          aria-pressed={item.number === selected}
                          className={`flex w-full items-start gap-2.5 px-3 py-2 text-left transition hover:bg-zinc-900 ${
                            item.number === selected ? 'bg-zinc-900' : ''
                          }`}
                        >
                          <span className={`mt-0.5 min-w-9 shrink-0 rounded-md px-1.5 py-0.5 text-center text-[11px] font-medium tabular-nums ${STATE_STYLE[state].chip}`}>
                            D{item.number}
                          </span>
                          <span className="min-w-0 flex-1">
                            <span className="line-clamp-2 text-sm text-zinc-200">{clip(plain(item.text), 110)}</span>
                            <span className="text-xs text-zinc-500">
                              {item.topic} · {ageText(dot?.days ?? null)}
                            </span>
                          </span>
                        </button>
                      </li>
                    );
                  })}
                </ul>
              </div>
            </div>
          </div>
        )}
      </div>
    </section>
  );
}

function Stat({ label, hint, value, tone }: { label: string; hint: string; value: number; tone: string }) {
  return (
    <div className="rounded-lg bg-zinc-900/70 px-3 py-2">
      <p className="truncate text-xs text-zinc-300">{label}</p>
      <p className={`text-xl font-semibold tabular-nums ${tone}`}>{value}</p>
      <p className="truncate text-[11px] text-zinc-500">{hint}</p>
    </div>
  );
}

function ItemCard({
  item,
  days,
  state,
  extra,
  sending,
  error,
  onAnswer,
  onOpenBlock,
}: {
  item: OpenItem;
  days: number | null;
  state: OrbitState;
  extra: number;
  sending: OpenItemAnswer | null;
  error: string | null;
  onAnswer: (answer: OpenItemAnswer) => void;
  onOpenBlock: () => void;
}) {
  const last = lastMentionDay(item);
  const given = ANSWERS.find((a) => a.answer === item.answer);
  return (
    <div>
      <div className="flex flex-wrap items-center gap-2">
        <span className={`rounded-md px-1.5 py-0.5 text-xs font-medium tabular-nums ${STATE_STYLE[state].chip}`}>D{item.number}</span>
        <span className="min-w-0 text-xs text-zinc-400">{[item.topic, item.heading].filter(Boolean).join(' › ')}</span>
      </div>
      <p className="mt-1.5 text-xs text-zinc-500">
        {last ? `Последняя запись ${formatDay(last)} · ${ageText(days)}` : 'У абзаца нет источников с датой'}
        {extra > 0 && days !== null ? ' (с учётом ползунка)' : ''}
        {item.sourceCount > 0 ? ` · источников: ${item.sourceCount}` : ''}
      </p>
      <p className="mt-3 text-[15px] leading-relaxed text-zinc-100">{plain(item.text)}</p>

      {given && (
        <p className="mt-3 rounded-lg bg-zinc-800/70 px-3 py-2 text-xs text-zinc-300">
          Записан ответ «{given.said}»
          {item.answeredAt ? ` · ${formatDay(item.answeredAt.slice(0, 10))}` : ''}.{' '}
          {item.answer === 'open' ? 'Дело осталось открытым.' : 'Пометку снимет секретарь на следующем проходе.'}
        </p>
      )}

      <div className="mt-3 flex flex-wrap gap-2">
        {ANSWERS.map(({ answer, label, icon: Icon }) => (
          <button
            key={answer}
            type="button"
            onClick={() => onAnswer(answer)}
            aria-busy={sending === answer}
            className={`inline-flex items-center gap-1.5 rounded-full border border-zinc-700 bg-zinc-900 px-3 py-1.5 text-sm text-zinc-200 transition hover:bg-zinc-800 ${
              sending !== null ? 'pointer-events-none opacity-60' : ''
            }`}
          >
            <Icon className="h-4 w-4" aria-hidden="true" />
            {sending === answer ? 'Записываю…' : label}
          </button>
        ))}
      </div>
      {error && (
        <p role="alert" className="mt-2 text-xs text-rose-300">
          Ответ не записан: {error}
        </p>
      )}

      <button
        type="button"
        onClick={onOpenBlock}
        className="mt-3 inline-flex items-center gap-1.5 text-xs text-amber-200/90 transition hover:text-amber-100"
      >
        <FileText className="h-3.5 w-3.5" aria-hidden="true" />
        Показать в документе
      </button>
    </div>
  );
}
