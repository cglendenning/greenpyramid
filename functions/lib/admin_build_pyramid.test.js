import test from 'node:test';
import assert from 'node:assert/strict';
import { buildAdminMetrics } from './admin_metrics.js';

const now = new Date('2026-10-29T12:00:00Z');
const at = (iso) => ({ toDate: () => new Date(iso) });
const event = (uidHash, eventName, iso = '2026-10-29T10:00:00Z') =>
  ({ uidHash, eventName, occurredAt: at(iso) });

test('D-165: Build my pyramid counts every tap but deduplicates users', () => {
  const result = buildAdminMetrics({
    telemetry: [
      event('a', 'setup_begin'),
      event('a', 'build_pyramid_tap'),
      event('a', 'build_pyramid_tap', '2026-10-29T10:05:00Z'),
      event('a', 'setup_complete'),
      event('b', 'setup_begin'),
      event('b', 'build_pyramid_tap'),
      event('c', 'setup_begin'),
      event('d', 'setup_begin'),
    ],
    now,
  });
  assert.equal(result.buildPyramid.taps, 3);
  assert.equal(result.buildPyramid.uniqueUsers, 2);
  // 2 of the 4 people who started setup pressed Build.
  assert.equal(result.buildPyramid.startToBuildRate, 0.5);
  // 1 of the 2 people who pressed Build finished setup.
  assert.equal(result.buildPyramid.buildToCompleteRate, 0.5);
});

test('D-165: with no taps the Build my pyramid rates are zero, not NaN', () => {
  const result = buildAdminMetrics({ telemetry: [event('a', 'setup_begin')], now });
  assert.deepEqual(result.buildPyramid, {
    taps: 0, uniqueUsers: 0, startToBuildRate: 0, buildToCompleteRate: 0,
  });
});

test('D-165: setup completion recorded in the account still counts as completed after a tap', () => {
  const result = buildAdminMetrics({
    accounts: [{ uidHash: 'a', setupCompletedAt: at('2026-10-29T10:10:00Z') }],
    telemetry: [event('a', 'setup_begin'), event('a', 'build_pyramid_tap')],
    now,
  });
  assert.equal(result.buildPyramid.buildToCompleteRate, 1);
});
