import test from 'node:test';
import assert from 'node:assert/strict';
import { pickHostMode } from '../web/display-mode.js';

const sizes = (...list) => list.map(([width, height]) => ({ width, height }));
const laptop = { width: 3024, height: 1964 };

test('an ultrawide host takes the largest mode shaped like this screen', () => {
  const modes = sizes([3440, 1440], [2560, 1440], [1920, 1440], [1920, 1200], [1920, 1080], [1680, 1050], [1280, 800]);
  assert.deepEqual(pickHostMode(modes, laptop), { width: 1920, height: 1200 });
});

test('a host that already fits, or offers nothing better, keeps its mode', () => {
  assert.equal(pickHostMode(sizes([1920, 1080], [1680, 1050]), laptop), null);
  assert.equal(pickHostMode(sizes([3440, 1440], [2560, 1080], [800, 600]), laptop), null);
  assert.equal(pickHostMode([], laptop), null);
});
