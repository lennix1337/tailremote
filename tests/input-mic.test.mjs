import test from 'node:test';
import assert from 'node:assert/strict';
import { micPacket } from '../web/input-mic.js';

test('a packet carries its type, order and clamped 16-bit samples', () => {
  const view = new DataView(micPacket(0x1234, new Float32Array([0, 1, -1, 2, -2])));
  assert.equal(view.byteLength, 13);
  assert.equal(view.getUint8(0), 0x0b);
  assert.equal(view.getUint16(1, true), 0x1234);
  assert.deepEqual([0, 1, 2, 3, 4].map((i) => view.getInt16(3 + i * 2, true)), [0, 32767, -32767, 32767, -32767]);
});
