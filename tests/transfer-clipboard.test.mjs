import test from 'node:test';
import assert from 'node:assert/strict';
import { decodeHostMessage } from '../web/input-sender.js';
import { installClipboard } from '../web/transfer-clipboard.js';

const PNG = 'image/png';
const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

class FakeClipboardItem {
  constructor(parts) {
    this.parts = parts;
    this.types = Object.keys(parts);
  }

  async getType(type) {
    return this.parts[type];
  }
}

function define(name, value) {
  Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
}

// The local clipboard, the host's HTTP routes and the toast are the module's only effects, so each is a recorded fake.
function setup({ focused = true, background = false, respond, refuseWrites = false } = {}) {
  const env = { focused, refuseWrites, local: null, texts: [], writes: [], fetches: [], uploads: [], toasts: [], session: { id: 'one' } };
  define('window', { addEventListener() {} });
  define('document', { hidden: false, hasFocus: () => env.focused, addEventListener() {}, getElementById: () => null });
  define('ClipboardItem', FakeClipboardItem);
  define('navigator', {
    clipboard: {
      writesInBackground: background,
      read: async () => (env.local ? [new FakeClipboardItem({ [PNG]: env.local })] : []),
      readText: async () => '',
      writeText: async (text) => { env.texts.push(text); },
      write: async ([item]) => {
        const blob = await item.getType(PNG);
        if (env.refuseWrites) throw new Error('refused');
        env.local = blob;
        env.writes.push(blob);
      },
    },
  });
  define('fetch', async (path, options = {}) => {
    env.fetches.push([options.method || 'GET', path, options.body]);
    if (path === '/api/clipboard/image') return respond(options);
    return new Response('{}', { status: 200 });
  });
  define('XMLHttpRequest', class {
    constructor() {
      this.upload = {};
      this.headers = {};
    }

    open() {}

    setRequestHeader(name, value) {
      this.headers[name] = value;
    }

    send(body) {
      env.uploads.push({ headers: this.headers, body });
      this.status = 200;
      this.responseText = JSON.stringify({ name: 'image.png', path: 'stored/image.png' });
      queueMicrotask(() => this.onload());
    }
  });
  env.clipboard = installClipboard({
    getCurrent: () => env.session,
    getHostName: () => 'PC',
    showTransferToast: (text, options = {}) => env.toasts.push({ text, ...options }),
    hideTransferToast() {},
  });
  return env;
}

const image = (bytes) => new Response(new Blob([new Uint8Array(bytes)], { type: PNG }), { status: 200, headers: { 'Content-Type': PNG } });
const bytesOf = async (blob) => [...new Uint8Array(await blob.arrayBuffer())];

test('the rich clipboard frame says whether the host can export the image', () => {
  assert.deepEqual(decodeHostMessage(new Uint8Array([0x15, 1])), { type: 'clipboard-rich', image: true });
  assert.deepEqual(decodeHostMessage(new Uint8Array([0x15])), { type: 'clipboard-rich' });
});

test('an image copied on the host reaches the local clipboard and is not sent back on paste', async () => {
  const env = setup({ respond: () => image([1, 2, 3]) });
  await env.clipboard.handleRemoteMessage({ type: 'clipboard-rich', image: true });
  assert.equal(env.writes.length, 1);
  assert.deepEqual(await bytesOf(env.writes[0]), [1, 2, 3]);
  assert.equal(env.toasts.length, 0);

  assert.equal(await env.clipboard.syncClipboardBeforePaste(undefined), true);
  assert.equal(env.uploads.length, 0);

  // A screenshot taken without leaving the viewer replaces the host's image.
  env.local = new Blob([new Uint8Array([9, 9])], { type: PNG });
  assert.equal(await env.clipboard.syncClipboardBeforePaste(undefined), true);
  assert.equal(env.uploads.length, 1);
});

test('a host that cannot export the image is not asked for it', async () => {
  const env = setup({ respond: () => image([1]) });
  await env.clipboard.handleRemoteMessage({ type: 'clipboard-rich' });
  assert.deepEqual(env.fetches, []);
  assert.equal(env.writes.length, 0);
});

test('an unfocused viewer offers the image instead of fetching it', async () => {
  const env = setup({ focused: false, respond: () => image([4]) });
  await env.clipboard.handleRemoteMessage({ type: 'clipboard-rich', image: true });
  assert.equal(env.fetches.length, 0);
  assert.equal(env.toasts.length, 1);
  env.toasts[0].onAction();
  for (let i = 0; i < 20 && !env.writes.length; i++) await flush();
  assert.deepEqual(await bytesOf(env.writes[0]), [4]);
});

test('text copied on the host while the viewer is unfocused is written only where the app allows it', async () => {
  const browser = setup({ focused: false });
  await browser.clipboard.handleRemoteMessage({ type: 'clipboard-text', text: 'copied' });
  await new Promise((resolve) => setTimeout(resolve, 60));
  assert.deepEqual(browser.texts, []);
  assert.equal(browser.toasts.length, 1);

  const app = setup({ focused: false, background: true });
  await app.clipboard.handleRemoteMessage({ type: 'clipboard-text', text: 'copied' });
  await new Promise((resolve) => setTimeout(resolve, 60));
  assert.deepEqual(app.texts, ['copied']);
  assert.equal(app.toasts.length, 0);
});

test('an image copied on the host while the app viewer is unfocused is written', async () => {
  const env = setup({ focused: false, background: true, respond: () => image([4]) });
  await env.clipboard.handleRemoteMessage({ type: 'clipboard-rich', image: true });
  assert.deepEqual(await bytesOf(env.writes[0]), [4]);
  assert.equal(env.toasts.length, 0);
});

test('host failures and refused writes are shown', async () => {
  const failed = setup({ respond: () => new Response(JSON.stringify({ error: 'Clipboard image is too large.' }), { status: 413 }) });
  await failed.clipboard.handleRemoteMessage({ type: 'clipboard-rich', image: true });
  assert.deepEqual(failed.toasts.map((toast) => toast.text), ['Clipboard image is too large.']);
  assert.equal(failed.writes.length, 0);

  const refused = setup({ refuseWrites: true, respond: () => image([5]) });
  await refused.clipboard.handleRemoteMessage({ type: 'clipboard-rich', image: true });
  assert.equal(refused.toasts.length, 1);
  assert.equal(typeof refused.toasts[0].onAction, 'function');
});

test('an image superseded while it downloads never overwrites the local clipboard', async () => {
  let release;
  const env = setup({ respond: () => new Promise((resolve) => { release = () => resolve(image([6])); }) });
  const pending = env.clipboard.handleRemoteMessage({ type: 'clipboard-rich', image: true });
  await flush();
  await env.clipboard.handleRemoteMessage({ type: 'clipboard-rich' });
  release();
  await pending;
  assert.equal(env.writes.length, 0);
  assert.equal(env.toasts.length, 0);
});

test('an image copied locally is uploaded to the host clipboard on paste', async () => {
  const env = setup();
  env.local = new Blob([new Uint8Array([7, 8])], { type: PNG });
  assert.equal(await env.clipboard.syncClipboardBeforePaste(undefined), true);
  assert.equal(env.uploads.length, 1);
  assert.equal(env.uploads[0].headers['X-Destination'], 'clipboard');
  assert.deepEqual(await bytesOf(env.uploads[0].body), [7, 8]);
  assert.deepEqual(env.fetches, [['POST', '/api/clipboard', JSON.stringify({ files: ['stored/image.png'] })]]);
});
