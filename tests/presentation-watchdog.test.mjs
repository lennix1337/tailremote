import test from 'node:test';
import assert from 'node:assert/strict';
import { createPresentationWatchdog } from '../web/presentation-watchdog.js';

const CHECK_MS = 3000;
// The host repeats an unchanged screen every 250 ms, after six faster frames when motion stops.
const STILL_FRAMES_PER_CHECK = 16;
const MOTION_FRAMES_PER_CHECK = 90;

function setup(t) {
  t.mock.timers.enable({ apis: ['setInterval'] });
  const env = { decoded: 0, present: null, rebinds: 0, reconnects: 0 };
  const video = {
    paused: false,
    srcObject: {},
    requestVideoFrameCallback(callback) { env.present = callback; return 1; },
    cancelVideoFrameCallback() { env.present = null; },
  };
  const watchdog = createPresentationWatchdog({
    video,
    isSessionActive: () => true,
    readDiag: async () => ({ framesDecoded: env.decoded }),
    onRequestKeyframe: () => { env.rebinds++; },
    onReconnect: () => { env.reconnects++; },
    checkIntervalMs: CHECK_MS,
    getVisibilityState: () => 'visible',
    scheduleFrame: (callback) => { callback(); return 1; },
    cancelFrame() {},
  });
  watchdog.start();
  env.check = async (frames, { presented = false } = {}) => {
    env.decoded += frames;
    if (presented) env.present();
    t.mock.timers.tick(CHECK_MS);
    await new Promise((resolve) => setImmediate(resolve));
  };
  t.after(() => watchdog.stop());
  return env;
}

test('an unchanged screen whose repeated frames are not presented keeps its connection', async (t) => {
  const env = setup(t);
  await env.check(MOTION_FRAMES_PER_CHECK, { presented: true });
  for (let i = 0; i < 10; i++) await env.check(STILL_FRAMES_PER_CHECK);
  assert.deepEqual([env.rebinds, env.reconnects], [0, 0]);
});

test('moving video that is never presented is rebound, then reconnected', async (t) => {
  const env = setup(t);
  await env.check(MOTION_FRAMES_PER_CHECK, { presented: true });
  await env.check(MOTION_FRAMES_PER_CHECK);
  assert.deepEqual([env.rebinds, env.reconnects], [1, 0]);
  await env.check(MOTION_FRAMES_PER_CHECK);
  assert.deepEqual([env.rebinds, env.reconnects], [1, 1]);
});
