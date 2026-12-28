// Run with node --test shell/tests/*.test.cjs. No browser or model needed.
// Unit tests for shared shell/ui/format.js helpers.
const assert = require('node:assert/strict');
const { test } = require('node:test');
const fmt = require('../ui/format.js');

test('bytes: decimal units with singular 1 byte and safe non-finite handling', () => {
  assert.equal(fmt.bytes(0), '0 bytes');
  assert.equal(fmt.bytes(-12), '0 bytes');
  assert.equal(fmt.bytes(NaN), '0 bytes');
  assert.equal(fmt.bytes(1), '1 byte');
  assert.equal(fmt.bytes(2), '2 bytes');
  assert.equal(fmt.bytes(999), '999 bytes');
  assert.equal(fmt.bytes(1000), '1 KB');
  assert.equal(fmt.bytes(2400), '2 KB');
  assert.equal(fmt.bytes(2_100_000), '2.1 MB');
  assert.equal(fmt.bytes(15_400_000), '15 MB');
  assert.equal(fmt.bytes(3_400_000_000), '3.4 GB');
});

test('roughDuration, fmtDuration, and fmtLatency: consistent spaced units', () => {
  assert.equal(fmt.roughDuration(45), '45 s');
  assert.equal(fmt.roughDuration(180), '3 min');
  assert.equal(fmt.roughDuration(7200), '2.0 h');

  assert.equal(fmt.fmtDuration(0), '0 s');
  assert.equal(fmt.fmtDuration(42), '42 s');
  assert.equal(fmt.fmtDuration(60), '1 min');
  assert.equal(fmt.fmtDuration(125), '2 min 5 s');
  assert.equal(fmt.fmtDuration(3600), '1 h');
  assert.equal(fmt.fmtDuration(5400), '1 h 30 min');

  assert.equal(fmt.fmtLatency(null), '-');
  assert.equal(fmt.fmtLatency(NaN), '-');
  assert.equal(fmt.fmtLatency(0), '< 1 ms');
  assert.equal(fmt.fmtLatency(0.4), '< 1 ms');
  assert.equal(fmt.fmtLatency(28), '28 ms');
  assert.equal(fmt.fmtLatency(1250), '1.25 s');
});

test('fmtPauseClock: consistent wording, prefix toggle, and locale clock', () => {
  const now = Date.UTC(2026, 11, 26, 12, 0, 0);
  assert.equal(fmt.fmtPauseClock(0, now), null);
  assert.equal(fmt.fmtPauseClock(now / 1000 - 5, now), 'Resuming soon');
  assert.equal(fmt.fmtPauseClock(now / 1000 - 5, now, { prefix: false }), 'resuming soon');
  assert.equal(fmt.fmtPauseClock(now / 1000 + 24 * 60, now), 'Paused · resumes in 24 min');
  assert.equal(fmt.fmtPauseClock(now / 1000 + 24 * 60, now, { prefix: false }), 'resumes in 24 min');
  assert.match(fmt.fmtPauseClock(now / 1000 + 120 * 60, now), /^Paused · resumes at \d{1,2}:\d{2}(\s?[AP]M)?$/i);
});

test('fmtShortDate: parses YYYY-MM-DD at local midnight to avoid UTC off-by-one shift', () => {
  const expected = new Date(2026, 11, 26).toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: 'numeric' });
  assert.equal(fmt.fmtShortDate('2026-12-26'), expected);
  assert.equal(fmt.fmtShortDate(0), '');
  assert.equal(fmt.fmtShortDate(''), '');
  assert.equal(fmt.fmtShortDate('not-a-date'), 'not-a-date');
});

test('fmtCompactCount: uppercase K/M suffixes', () => {
  assert.equal(fmt.fmtCompactCount(42), '42');
  assert.equal(fmt.fmtCompactCount(12_340), '12.3K');
  assert.equal(fmt.fmtCompactCount(2_500_000), '2.5M');
});

test('clock24, fmtScheduleClock, and fmtScheduleHours', () => {
  assert.equal(fmt.clock24(60), '01:00');
  assert.equal(fmt.clock24(1140), '19:00');
  assert.match(fmt.fmtScheduleHours(60, 420), /–/);
});

test('splitHotkey and humanizeError', () => {
  assert.deepEqual(fmt.splitHotkey('Ctrl+Shift++'), ['Ctrl', 'Shift', '+']);
  assert.deepEqual(fmt.splitHotkey('⇧⌘Space'), ['⇧', '⌘', 'Space']);
  assert.equal(fmt.humanizeError('search-service crashed unexpectedly'), 'Search stopped unexpectedly. Click Retry to restart it.');
  assert.equal(fmt.humanizeError('Error: EACCES permission denied'), 'Access was denied. Check folder or file permissions and try again.');
  assert.equal(fmt.humanizeError('ENOSPC: no space left on device'), 'Your disk is full. Free up space and try again.');
  assert.equal(fmt.humanizeError('Request timed out'), 'DigUp took too long to respond. Try again in a moment.');
  assert.equal(fmt.humanizeError('Custom detail'), 'Custom detail');
});
