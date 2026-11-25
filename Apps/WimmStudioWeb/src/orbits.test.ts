import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { OpenItem } from './openItemsTypes.ts';
import {
  CAPTION_GAP,
  GEOMETRY,
  daysBetween,
  dotRadius,
  lastMentionDay,
  layoutOrbit,
  orbitRadius,
  orbitSectors,
  orbitState,
  silenceDays,
} from './orbits.ts';

const TODAY = '2026-11-25';
const item = (number: number, topic: string, lastSourceDay?: string, extra: Partial<OpenItem> = {}): OpenItem => ({
  number,
  blockId: number,
  topic,
  text: `Дело ${number}`,
  sourceCount: 1,
  lastSourceDay,
  ...extra,
});

test('age is counted in whole days from the newest source', () => {
  assert.equal(daysBetween('2026-11-13', TODAY), 12);
  assert.equal(daysBetween('2025-11-25', TODAY), 365);
  assert.equal(silenceDays(item(1, 'Ведомства', '2026-11-13'), TODAY), 12);
  assert.equal(silenceDays(item(1, 'Ведомства', '2026-11-27'), TODAY), 0);
  assert.equal(silenceDays(item(1, 'Ведомства'), TODAY), null);
});

test('«ещё открыто» counts as a fresh mention, the other answers do not', () => {
  const answered = (answer: OpenItem['answer']) => item(1, 'Деньги', '2026-10-01', { answer, answeredAt: '2026-11-24T12:00:00Z' });
  assert.equal(lastMentionDay(answered('open')), '2026-11-24');
  assert.equal(lastMentionDay(answered('done')), '2026-10-01');
  assert.equal(lastMentionDay(answered('drop')), '2026-10-01');
  // An older answer never hides a newer source.
  assert.equal(lastMentionDay(item(1, 'Деньги', '2026-11-25', { answer: 'open', answeredAt: '2026-11-20T12:00:00Z' })), '2026-11-25');
  // An answer dates a paragraph whose sources have no date.
  assert.equal(silenceDays(item(1, 'Деньги', undefined, { answer: 'open', answeredAt: '2026-11-24T12:00:00Z' }), TODAY), 1);
});

test('states follow the three-day and two-week borders', () => {
  assert.equal(orbitState(0), 'fresh');
  assert.equal(orbitState(3), 'fresh');
  assert.equal(orbitState(4), 'quiet');
  assert.equal(orbitState(14), 'quiet');
  assert.equal(orbitState(15), 'forgotten');
  assert.equal(orbitState(null), 'undated');
});

test('the radius grows with silence and stays inside the outer orbit', () => {
  assert.equal(orbitRadius(0), GEOMETRY.inner);
  let previous = orbitRadius(0);
  for (const days of [1, 3, 14, 60, 200, 450]) {
    const r = orbitRadius(days);
    assert.ok(r > previous, `${days} days`);
    previous = r;
  }
  assert.equal(orbitRadius(450), GEOMETRY.outer);
  assert.equal(orbitRadius(5000), GEOMETRY.outer);
  assert.ok(dotRadius(0) < dotRadius(4) && dotRadius(400) <= 16);
});

test('sectors follow document order and fill the circle', () => {
  const sectors = orbitSectors([item(1, 'Ведомства'), item(2, 'Деньги'), item(3, 'Ведомства'), item(4, 'Семья')]);
  assert.deepEqual(sectors.map((s) => [s.topic, s.count]), [['Ведомства', 2], ['Деньги', 1], ['Семья', 1]]);
  // The top of the circle is left to the ring captions.
  assert.equal(sectors[0].start, -90 + CAPTION_GAP);
  assert.ok(Math.abs(sectors.at(-1)!.end - (270 - CAPTION_GAP)) < 1e-9);
  assert.ok(sectors[0].end - sectors[0].start > sectors[1].end - sectors[1].start);
});

test('circles keep their true distance and do not overlap in a crowded sector', () => {
  // Twelve matters mentioned on the same day share one orbit.
  const items = [
    ...Array.from({ length: 12 }, (_, i) => item(i + 1, 'Ведомства', '2026-11-20')),
    ...Array.from({ length: 6 }, (_, i) => item(i + 20, 'Деньги', '2026-11-20')),
    item(40, 'Семья'),
  ];
  const { dots, sectors } = layoutOrbit(items, TODAY);
  assert.equal(dots.length, items.length);
  for (const dot of dots) {
    const distance = Math.hypot(dot.x - GEOMETRY.cx, dot.y - GEOMETRY.cy);
    const expected = dot.days === null ? GEOMETRY.undated : orbitRadius(dot.days);
    assert.ok(Math.abs(distance - expected) < 1e-6, `D${dot.number} sits on its orbit`);
    const sector = sectors.find((s) => s.topic === items.find((i) => i.number === dot.number)!.topic)!;
    const angle = ((Math.atan2(dot.y - GEOMETRY.cy, dot.x - GEOMETRY.cx) * 180) / Math.PI + 450) % 360 - 90;
    assert.ok(angle >= sector.start - 1e-6 && angle <= sector.end + 1e-6, `D${dot.number} stays in its sector`);
  }
  for (let i = 0; i < dots.length; i++) {
    for (let j = i + 1; j < dots.length; j++) {
      const gap = Math.hypot(dots[i].x - dots[j].x, dots[i].y - dots[j].y) - dots[i].r - dots[j].r;
      assert.ok(gap > 0, `D${dots[i].number} and D${dots[j].number} overlap by ${-gap}`);
    }
  }
  assert.equal(dots.find((d) => d.number === 40)!.state, 'undated');
});

test('more silent days move every dated matter outward', () => {
  const items = [item(1, 'Ведомства', '2026-11-24'), item(2, 'Деньги', '2026-11-10'), item(3, 'Семья')];
  const now = layoutOrbit(items, TODAY);
  const later = layoutOrbit(items, TODAY, 20);
  const distance = (dots: typeof now.dots, n: number) => {
    const dot = dots.find((d) => d.number === n)!;
    return Math.hypot(dot.x - GEOMETRY.cx, dot.y - GEOMETRY.cy);
  };
  assert.ok(distance(later.dots, 1) > distance(now.dots, 1));
  assert.ok(distance(later.dots, 2) > distance(now.dots, 2));
  assert.equal(distance(later.dots, 3), distance(now.dots, 3));
  assert.equal(later.dots.find((d) => d.number === 1)!.state, 'forgotten');
});
