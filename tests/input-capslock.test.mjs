import test from 'node:test';
import assert from 'node:assert/strict';

const listeners = {};
const node = () => ({ addEventListener() {}, removeEventListener() {}, style: {}, classList: { add() {}, remove() {}, toggle() {} } });
Object.defineProperty(globalThis, 'navigator', { value: { platform: 'MacIntel', userAgent: 'Macintosh' }, configurable: true });
globalThis.window = node();
globalThis.document = { addEventListener() {}, getElementById: () => null };

const { installInput } = await import('../web/input.js');

const stage = { ...node(), addEventListener: (type, fn) => { listeners[type] = fn; }, contains: () => false };
const sent = [];
installInput({
  stage,
  zoom: { frame: null, viewport: null },
  touchViewer: false,
  touchCursor: node(),
  softKeyboard: node(),
  send: (event) => { sent.push(event); },
  cancelPending() {},
  mode: () => 'desktop',
  getHost: () => ({ platform: 'windows' }),
});

function press(type, code, capsOn) {
  sent.length = 0;
  listeners[type]({
    type, code, key: code, repeat: false, location: 0,
    shiftKey: false, ctrlKey: false, altKey: false, metaKey: false,
    getModifierState: (name) => name === 'CapsLock' && capsOn,
    preventDefault() {},
  });
  return sent.map((e) => [e.action, e.code, e.modifiers]);
}

test('a Mac reports Caps Lock on as keydown only and off as keyup only; both toggle the host', () => {
  assert.deepEqual(press('keydown', 'CapsLock', true), [['down', 'CapsLock', 48], ['up', 'CapsLock', 48]]);
  assert.deepEqual(press('keyup', 'CapsLock', false), [['down', 'CapsLock', 32], ['up', 'CapsLock', 32]]);
});

test('letters from a Mac carry its Caps Lock state so the host can match it', () => {
  assert.deepEqual(press('keydown', 'KeyA', true), [['down', 'KeyA', 48]]);
  press('keyup', 'KeyA', true);
  assert.deepEqual(press('keydown', 'KeyA', false), [['down', 'KeyA', 32]]);
});
