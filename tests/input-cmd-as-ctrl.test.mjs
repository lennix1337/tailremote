import test from 'node:test';
import assert from 'node:assert/strict';
import { cmdToCtrlCode, cmdToCtrlMods } from '../web/input-soft-keyboard.js';

test('left Cmd becomes Ctrl and right Cmd stays the Windows key', () => {
  assert.equal(cmdToCtrlCode('MetaLeft'), 'ControlLeft');
  assert.equal(cmdToCtrlCode('MetaRight'), 'MetaRight');
  assert.equal(cmdToCtrlCode('ControlLeft'), 'ControlLeft');
  assert.equal(cmdToCtrlMods(8 | 1, false), 2 | 1);
  assert.equal(cmdToCtrlMods(8, true), 8);
  assert.equal(cmdToCtrlMods(2, false), 2);
});
