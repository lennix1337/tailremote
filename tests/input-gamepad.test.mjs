import test from 'node:test';
import assert from 'node:assert/strict';
import { decodeHostMessage, inputSender } from '../web/input-sender.js';
import { installGamepad, padReport } from '../web/input-gamepad.js';

const pad = (pressed, axes, triggers = [0, 0]) => ({
  buttons: Array.from({ length: 17 }, (_, i) => ({ pressed: pressed.includes(i), value: i === 6 ? triggers[0] : i === 7 ? triggers[1] : 0 })),
  axes,
});

test('a standard pad becomes an XInput report', () => {
  const view = new DataView(padReport(pad([0, 9, 12, 16], [1, 1, -1, -0.5], [1, 0.5])));
  assert.equal(view.getUint16(0, true), 0x1000 | 0x0010 | 0x0001 | 0x0400);
  assert.deepEqual([view.getUint8(2), view.getUint8(3)], [255, 128]);
  assert.deepEqual([4, 6, 8, 10].map((at) => view.getInt16(at, true)), [32767, -32767, -32767, 16384]);
});

test('only the newest pad state waits for a busy channel', () => {
  const frames = [];
  const channel = { readyState: 'open', bufferedAmount: 5, send: (data) => frames.push([...new Uint8Array(data)]) };
  const send = inputSender(channel);
  send({ type: 'gamepad', connected: true, report: padReport(pad([0], [0, 0, 0, 0])) });
  send({ type: 'gamepad', connected: true, report: padReport(pad([1], [0, 0, 0, 0])) });
  assert.equal(frames.length, 0);
  channel.bufferedAmount = 0;
  channel.onbufferedamountlow();
  assert.deepEqual(frames, [[0x0a, 1, 0x00, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]]);
});

test('a host rumble message reaches the controller, and zero stops it', (t) => {
  const calls = [];
  const vibrationActuator = {
    playEffect: async (type, effect) => calls.push([type, effect.strongMagnitude, effect.weakMagnitude]),
    reset: async () => calls.push(['reset']),
  };
  const connected = { ...pad([], [0, 0, 0, 0]), connected: true, mapping: 'standard', vibrationActuator };
  globalThis.window = { addEventListener() {} };
  globalThis.document = { hasFocus: () => true };
  Object.defineProperty(navigator, 'getGamepads', { configurable: true, value: () => [connected] });
  t.mock.timers.enable({ apis: ['setInterval'] });
  const { rumble } = installGamepad({ send: () => true, isSupported: () => true });
  for (const bytes of [[0x4a, 255, 0], [0x4a, 0, 0]]) {
    const message = decodeHostMessage(new Uint8Array(bytes));
    rumble(message.strong, message.weak);
  }
  assert.deepEqual(calls, [['dual-rumble', 1, 0], ['reset']]);
});

test('controller input keeps the display awake until the controller leaves', async (t) => {
  const events = [];
  const connected = { ...pad([0], [0, 0, 0, 0]), connected: true, mapping: 'standard' };
  let pads = [connected];
  globalThis.window = { addEventListener() {} };
  globalThis.document = { hasFocus: () => true };
  Object.defineProperty(navigator, 'getGamepads', { configurable: true, value: () => pads });
  const lock = { addEventListener() {}, release: async () => events.push('released') };
  Object.defineProperty(navigator, 'wakeLock', { configurable: true, value: { request: async (type) => (events.push(type), lock) } });
  t.after(() => delete navigator.wakeLock);
  t.mock.timers.enable({ apis: ['setInterval'] });
  installGamepad({ send: () => true, isSupported: () => true });
  t.mock.timers.tick(24);
  assert.deepEqual(events, ['screen']);
  pads = [];
  t.mock.timers.tick(8);
  await new Promise(setImmediate);
  assert.deepEqual(events, ['screen', 'released']);
});
