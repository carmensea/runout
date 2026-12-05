import { describe, expect, it } from 'vitest';
import { realFormatter, specimenFormatter } from './format';

describe('realFormatter', () => {
  it('rounds and groups counts', () => {
    expect(realFormatter.count(1_234_567.4)).toBe('1,234,567');
    expect(realFormatter.count(1_234_567.5)).toBe('1,234,568');
  });

  it('formats percentages with default and requested precision', () => {
    expect(realFormatter.percent(0.126)).toBe('13%');
    expect(realFormatter.percent(0.126, 1)).toBe('12.6%');
    expect(realFormatter.percent(0.126, 3)).toBe('12.600%');
  });

  it('formats dates, years, and short and long month names', () => {
    expect(realFormatter.date('2026-12-05T18:20:41Z')).toBe('2026-12-05');
    expect(realFormatter.monthShort('2026-01')).toBe('Jan 2026');
    expect(realFormatter.monthLong('2026-12')).toBe('December 2026');
    expect(realFormatter.yearMonth('2026-12-05')).toBe('2026-12');
    expect(realFormatter.year('2026-12')).toBe('2026');
  });

  it('formats times and date-times in the requested time zone', () => {
    const instant = '2026-07-15T02:30:00Z';

    expect(realFormatter.time(instant, 'UTC')).toBe('02:30');
    expect(realFormatter.dateTime(instant, 'UTC')).toBe('2026-07-15 02:30');
    expect(realFormatter.time(instant, 'America/New_York')).toBe('22:30');
    expect(realFormatter.dateTime(instant, 'America/New_York')).toBe('2026-07-14 22:30');
  });
});

describe('specimenFormatter', () => {
  it('replaces count and percentage digits with zeros', () => {
    expect(specimenFormatter.count(1_234_567.5)).toBe('0,000,000');
    expect(specimenFormatter.percent(0.126)).toBe('00%');
    expect(specimenFormatter.percent(0.126, 3)).toBe('00.000%');
  });

  it('returns placeholders for every date and time shape', () => {
    expect(specimenFormatter.date('2026-12-05')).toBe('YYYY-MM-DD');
    expect(specimenFormatter.monthShort('2026-12')).toBe('MMM YYYY');
    expect(specimenFormatter.monthLong('2026-12')).toBe('MMMM YYYY');
    expect(specimenFormatter.yearMonth('2026-12')).toBe('YYYY-MM');
    expect(specimenFormatter.year('2026')).toBe('YYYY');
    expect(specimenFormatter.time('2026-07-15T02:30:00Z', 'UTC')).toBe('HH:MM');
    expect(specimenFormatter.dateTime('2026-07-15T02:30:00Z', 'UTC')).toBe('YYYY-MM-DD HH:MM');
  });
});
