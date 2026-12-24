import test from 'node:test';
import assert from 'node:assert/strict';
import { createSessionGoneCheck } from '../web/session-gone.js';

function setup(t, { respond, visible = true } = {}) {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const env = { packets: 0, probes: [], gone: 0, active: true, visible };
  const check = createSessionGoneCheck({
    isActive: () => env.active,
    getSessionId: () => 'a b',
    readDiag: async () => ({ packetsReceived: env.packets }),
    onGone: () => { env.gone++; },
    fetchImpl: async (path) => { env.probes.push(path); return respond(); },
    isVisible: () => env.visible,
  });
  check.start();
  env.second = async (packets) => {
    env.packets += packets;
    t.mock.timers.tick(1000);
    await new Promise((resolve) => setImmediate(resolve));
  };
  t.after(() => check.stop());
  return env;
}

test('a host that forgot the session is noticed after one silent second', async (t) => {
  const env = setup(t, { respond: () => ({ status: 404 }) });
  await env.second(4);
  await env.second(4);
  assert.deepEqual(env.probes, []);
  await env.second(0);
  assert.deepEqual(env.probes, ['/api/sessions/a%20b/stats']);
  assert.equal(env.gone, 1);
  await env.second(0);
  assert.equal(env.gone, 1);
});

test('a network drop keeps the session until the host answers', async (t) => {
  let restarted = false;
  const env = setup(t, { respond: () => { if (!restarted) throw new TypeError('offline'); return { status: 404 }; } });
  await env.second(4);
  await env.second(0);
  await env.second(0);
  assert.equal(env.gone, 0);
  restarted = true;
  await env.second(0);
  assert.equal(env.gone, 1);
});

test('a live session survives silence, and a hidden page asks nothing', async (t) => {
  const env = setup(t, { respond: () => ({ status: 200 }) });
  await env.second(4);
  await env.second(0);
  assert.equal(env.probes.length, 1);
  env.visible = false;
  await env.second(0);
  await env.second(0);
  assert.equal(env.probes.length, 1);
  assert.equal(env.gone, 0);
});
