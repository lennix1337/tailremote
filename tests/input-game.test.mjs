import test from 'node:test';
import assert from 'node:assert/strict';
import { inputSender } from '../web/input-sender.js';
import { installGameMouse } from '../web/input-game.js';

function relative(data) {
  const view = new DataView(data);
  return { tag: view.getUint8(0), button: view.getUint8(1), down: view.getUint8(2), dx: view.getInt16(3, true), dy: view.getInt16(5, true) };
}

test('relative movement adds up while the channel is busy and is sent whole', () => {
  const frames = [];
  const channel = { readyState: 'open', bufferedAmount: 0, send: (data) => frames.push(relative(data.slice(0))) };
  const send = inputSender(channel);
  send({ type: 'relative', dx: -3, dy: 4 });
  channel.bufferedAmount = 7;
  send({ type: 'relative', dx: 10, dy: 0 });
  send({ type: 'relative', dx: 5, dy: -2 });
  assert.equal(frames.length, 1);
  channel.bufferedAmount = 0;
  channel.onbufferedamountlow();
  send({ type: 'relative', button: 0, down: true });
  assert.deepEqual(frames, [
    { tag: 12, button: 255, down: 0, dx: -3, dy: 4 },
    { tag: 12, button: 255, down: 0, dx: 15, dy: -2 },
    { tag: 12, button: 0, down: 1, dx: 0, dy: 0 },
  ]);
});

test('the pointer is locked only in game mode while the host hides its cursor', () => {
  const sent = [];
  const stage = Object.assign(new EventTarget(), {
    requestPointerLock() { document.pointerLockElement = stage; document.dispatchEvent(new Event('pointerlockchange')); },
  });
  globalThis.window = new EventTarget();
  globalThis.document = Object.assign(new EventTarget(), {
    pointerLockElement: null,
    exitPointerLock() { this.pointerLockElement = null; this.dispatchEvent(new Event('pointerlockchange')); },
  });
  const fire = (type, props) => {
    const event = Object.assign(new Event(type, { cancelable: true }), props);
    window.dispatchEvent(event);
    return event.defaultPrevented;
  };
  const storage = { getItem: () => null, setItem() {} };
  const mouse = installGameMouse({ stage, send: (event) => sent.push(event), storage });

  mouse.setCursorShape('none');
  assert.equal(document.pointerLockElement, null);
  assert.equal(fire('mousemove', { movementX: 1, movementY: 1 }), false);
  mouse.setEnabled(true);
  assert.equal(document.pointerLockElement, stage);
  assert.equal(fire('mousemove', { movementX: 6, movementY: -1 }), true);
  fire('mousedown', { button: 0 });
  mouse.setCursorShape('default');
  assert.equal(document.pointerLockElement, null);
  assert.deepEqual(sent, [
    { type: 'relative', dx: 6, dy: -1 },
    { type: 'relative', button: 0, down: true },
    { type: 'relative', button: 0, down: false },
  ]);
  delete globalThis.window;
  delete globalThis.document;
});
