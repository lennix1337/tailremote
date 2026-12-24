import { localizeError, t } from './i18n.js';

export const CLIPBOARD_IMAGE_TIMEOUT_MS = 60000;

export const canWriteClipboardImage = () =>
  typeof ClipboardItem === 'function' && typeof navigator.clipboard?.write === 'function';

export async function fetchClipboardImage(signal) {
  let response;
  try {
    response = await fetch('/api/clipboard/image', { cache: 'no-store', signal });
    if (response.ok) return await response.blob();
  } catch (err) {
    if (err instanceof TypeError) throw new Error(t('transfer.networkError'), { cause: err });
    throw err;
  }
  // A proxy in front of the host can answer with a body that is not JSON.
  const data = await response.json().catch(() => ({}));
  throw new Error(localizeError(data.error, data.code, response.status));
}

// The blob stays a promise because Safari accepts a write only while the user's click is being handled.
export const writeClipboardImage = (blob) => navigator.clipboard.write([new ClipboardItem({ 'image/png': blob })]);
