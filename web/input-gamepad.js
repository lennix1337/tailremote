// Sends the first controller to hosts that can present it to their games.
const POLL_MS = 8;
// Repeats an unchanged state, because the host may still be plugging its virtual pad in when the first one arrives.
const REPEAT_MS = 100;
// macOS does not count a controller as activity, so without this the display sleeps in the middle of a game.
const AWAKE_MS = 5 * 60 * 1000;
const WAKE_RETRY_MS = 30 * 1000;
// XInput bits in the order of the Gamepad API's standard buttons; 0 marks the analog triggers.
const BUTTON_BITS = [
  0x1000, 0x2000, 0x4000, 0x8000, 0x0100, 0x0200, 0, 0, 0x0020, 0x0010, 0x0040, 0x0080, 0x0001, 0x0002, 0x0004, 0x0008, 0x0400,
];

export function padReport(pad) {
  const view = new DataView(new ArrayBuffer(12));
  if (!pad) return view.buffer;
  let bits = 0;
  BUTTON_BITS.forEach((bit, index) => {
    if (pad.buttons[index]?.pressed) bits |= bit;
  });
  view.setUint16(0, bits, true);
  view.setUint8(2, Math.round((pad.buttons[6]?.value || 0) * 255));
  view.setUint8(3, Math.round((pad.buttons[7]?.value || 0) * 255));
  // Down is positive in the browser and negative in XInput.
  [1, -1, 1, -1].forEach((sign, index) => {
    const value = Math.max(-1, Math.min(1, pad.axes[index] || 0));
    view.setInt16(4 + index * 2, Math.round(sign * value * 32767), true);
  });
  return view.buffer;
}

export function installGamepad({ send, isSupported }) {
  let timer = 0;
  let last = '';
  let lastSentAt = 0;
  let awake = null;
  let inputAt = 0;
  function keepAwake() {
    awake ??= navigator.wakeLock?.request('screen').then(
      (lock) => {
        lock.addEventListener('release', () => { awake = null; });
        return lock;
      },
      () => { setTimeout(() => { awake = null; }, WAKE_RETRY_MS); },
    );
  }
  const allowSleep = () => awake?.then((lock) => lock?.release());
  const current = () => [...navigator.getGamepads()].find((pad) => pad?.connected && pad.mapping === 'standard');

  function poll() {
    const pad = current();
    if (!pad) {
      clearInterval(timer);
      timer = 0;
      last = '';
      allowSleep();
      send({ type: 'gamepad', connected: false, report: padReport(null) });
      return;
    }
    if (!isSupported()) return;
    const report = padReport(document.hasFocus() ? pad : null);
    const key = new Uint8Array(report).join();
    const now = performance.now();
    if (key !== last && document.hasFocus()) {
      inputAt = now;
      keepAwake();
    } else if (now - inputAt > AWAKE_MS) allowSleep();
    if (key === last && now - lastSentAt < REPEAT_MS) return;
    if (send({ type: 'gamepad', connected: true, report }) === false) return;
    last = key;
    lastSentAt = now;
  }
  function start() {
    if (!timer && current()) timer = setInterval(poll, POLL_MS);
  }
  window.addEventListener('gamepadconnected', start);
  start();

  return {
    // A game's rumble lasts until it changes. The browser needs an end, which also stops it if the session drops.
    rumble(strong, weak) {
      const actuator = current()?.vibrationActuator;
      const done = strong || weak
        ? actuator?.playEffect?.('dual-rumble', { duration: 5000, strongMagnitude: strong, weakMagnitude: weak })
        : actuator?.reset?.();
      done?.catch?.(() => {});
    },
  };
}
