// Layout of the «Дела» orbit: every open matter is a circle around today.
// Distance from the centre is how long the paragraph has had no new source,
// the sector is its topic, the size is how many sources it cites. Display only:
// nothing here decides what a matter is or when it is due.

import type { OpenItem } from './openItemsTypes';

export type OrbitState = 'fresh' | 'quiet' | 'forgotten' | 'undated';

export const FRESH_DAYS = 3;
export const QUIET_DAYS = 14;
/** Rings drawn behind the circles. */
export const RING_DAYS: Array<{ days: number; label: string }> = [
  { days: FRESH_DAYS, label: '3 дня' },
  { days: QUIET_DAYS, label: '2 недели' },
  { days: 60, label: '2 месяца' },
];
/** Everything older sits on the outer orbit. */
const MAX_DAYS = 450;

export interface Geometry {
  cx: number;
  cy: number;
  /** Radius of a matter mentioned today. */
  inner: number;
  /** Radius of a matter silent for `MAX_DAYS` or longer. */
  outer: number;
  /** Radius for matters whose sources carry no date. */
  undated: number;
}

export const GEOMETRY: Geometry = { cx: 340, cy: 330, inner: 62, outer: 244, undated: 270 };

const DAY_MS = 86_400_000;
const dayNumber = (day: string) => Math.round(Date.parse(`${day.slice(0, 10)}T00:00:00Z`) / DAY_MS);

/** Whole days from one `YYYY-MM-DD` to another. */
export function daysBetween(from: string, to: string): number {
  return dayNumber(to) - dayNumber(from);
}

function localDayOf(iso: string): string | undefined {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return undefined;
  const pad = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

/** The newest sign of life: the newest cited source, or the owner's «ещё открыто» given here. */
export function lastMentionDay(item: OpenItem): string | undefined {
  const answered = item.answer === 'open' && item.answeredAt ? localDayOf(item.answeredAt) : undefined;
  if (!item.lastSourceDay) return answered;
  return answered && answered > item.lastSourceDay ? answered : item.lastSourceDay;
}

/** Days without a new mention, or null when nothing the paragraph cites has a date. */
export function silenceDays(item: OpenItem, today: string): number | null {
  const last = lastMentionDay(item);
  return last ? Math.max(0, daysBetween(last, today)) : null;
}

export function orbitState(days: number | null): OrbitState {
  if (days === null) return 'undated';
  if (days <= FRESH_DAYS) return 'fresh';
  return days <= QUIET_DAYS ? 'quiet' : 'forgotten';
}

/** Log scale: the first weeks get most of the room, years are pressed to the edge. */
export function orbitRadius(days: number, g: Geometry = GEOMETRY): number {
  const d = Math.min(MAX_DAYS, Math.max(0, days));
  return g.inner + ((g.outer - g.inner) * Math.log(1 + d)) / Math.log(1 + MAX_DAYS);
}

export function dotRadius(sourceCount: number): number {
  return 10 + Math.min(6, Math.round(Math.sqrt(Math.max(0, sourceCount)) * 2));
}

export interface Sector {
  topic: string;
  /** Degrees, clockwise from the top. */
  start: number;
  end: number;
  count: number;
}

/** Degrees left free at the top, on both sides of the vertical: the ring captions sit there. */
export const CAPTION_GAP = 10;

/** One sector per topic in document order; a topic with one matter still gets room to be read. */
export function orbitSectors(items: OpenItem[]): Sector[] {
  const counts = new Map<string, number>();
  for (const item of items) counts.set(item.topic, (counts.get(item.topic) ?? 0) + 1);
  const weight = (count: number) => count + 2;
  const total = [...counts.values()].reduce((sum, count) => sum + weight(count), 0);
  const sectors: Sector[] = [];
  let start = -90 + CAPTION_GAP;
  for (const [topic, count] of counts) {
    const end = start + ((360 - 2 * CAPTION_GAP) * weight(count)) / total;
    sectors.push({ topic, start, end, count });
    start = end;
  }
  return sectors;
}

export interface Dot {
  number: number;
  x: number;
  y: number;
  r: number;
  days: number | null;
  state: OrbitState;
}

const rad = (deg: number) => (deg * Math.PI) / 180;

/**
 * Positions for the circles. `extraDays` shows the field after that many more silent days.
 * The radius is always the true one; circles that would overlap are moved apart along their
 * orbit, inside their own sector.
 */
export function layoutOrbit(
  items: OpenItem[],
  today: string,
  extraDays = 0,
  g: Geometry = GEOMETRY
): { sectors: Sector[]; dots: Dot[] } {
  const sectors = orbitSectors(items);
  const placed = items.map((item) => {
    const silent = silenceDays(item, today);
    const days = silent === null ? null : silent + extraDays;
    return {
      item,
      days,
      radius: days === null ? g.undated : orbitRadius(days, g),
      r: dotRadius(item.sourceCount),
      angle: 0,
      lo: 0,
      hi: 0,
    };
  });

  for (const sector of sectors) {
    const members = placed.filter((p) => p.item.topic === sector.topic).sort((a, b) => a.item.number - b.item.number);
    const span = sector.end - sector.start;
    const pad = Math.min(6, span * 0.12);
    members.forEach((p, i) => {
      p.lo = sector.start + pad;
      p.hi = sector.end - pad;
      // Golden-ratio steps keep neighbours by number apart without sorting by age.
      p.angle = members.length === 1 ? (p.lo + p.hi) / 2 : p.lo + ((i * 0.618034) % 1) * (p.hi - p.lo);
    });
  }

  for (let pass = 0; pass < 80; pass++) {
    let moved = false;
    for (let i = 0; i < placed.length; i++) {
      for (let j = i + 1; j < placed.length; j++) {
        const a = placed[i];
        const b = placed[j];
        const dx = a.radius * Math.cos(rad(a.angle)) - b.radius * Math.cos(rad(b.angle));
        const dy = a.radius * Math.sin(rad(a.angle)) - b.radius * Math.sin(rad(b.angle));
        const gap = a.r + b.r + 3 - Math.hypot(dx, dy);
        if (gap <= 0) continue;
        const push = (gap / ((a.radius + b.radius) / 2)) * (180 / Math.PI) * 0.5 + 0.2;
        const sign = a.angle === b.angle ? (a.item.number < b.item.number ? -1 : 1) : a.angle > b.angle ? 1 : -1;
        a.angle = Math.min(a.hi, Math.max(a.lo, a.angle + sign * push));
        b.angle = Math.min(b.hi, Math.max(b.lo, b.angle - sign * push));
        moved = true;
      }
    }
    if (!moved) break;
  }

  const dots = placed.map((p) => ({
    number: p.item.number,
    x: g.cx + p.radius * Math.cos(rad(p.angle)),
    y: g.cy + p.radius * Math.sin(rad(p.angle)),
    r: p.r,
    days: p.days,
    state: orbitState(p.days),
  }));
  return { sectors, dots };
}

/** An arc for a sector caption, drawn so the text reads left to right on both halves. */
export function captionArc(sector: Sector, g: Geometry = GEOMETRY): { d: string; length: number } {
  const mid = (sector.start + sector.end) / 2;
  const lower = Math.sin(rad(mid)) > 0.05;
  const radius = g.undated + (lower ? 33 : 22);
  const pad = Math.min(4, (sector.end - sector.start) * 0.1);
  const from = sector.start + pad;
  const to = sector.end - pad;
  const point = (deg: number) => `${(g.cx + radius * Math.cos(rad(deg))).toFixed(1)} ${(g.cy + radius * Math.sin(rad(deg))).toFixed(1)}`;
  const large = to - from > 180 ? 1 : 0;
  const d = lower
    ? `M ${point(to)} A ${radius} ${radius} 0 ${large} 0 ${point(from)}`
    : `M ${point(from)} A ${radius} ${radius} 0 ${large} 1 ${point(to)}`;
  return { d, length: rad(to - from) * radius };
}
