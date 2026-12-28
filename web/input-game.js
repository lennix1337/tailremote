// Relative mouse for games. While the host hides its cursor, as games do to turn the camera, the pointer is
// locked and only its movement is sent. When the cursor returns, as in a menu, normal positioning does too.
const STORAGE_KEY = 'tailremote.gameMouse';

export function installGameMouse({ stage, send, storage }) {
  let enabled = false;
  try {
    enabled = (storage ?? localStorage).getItem(STORAGE_KEY) === '1';
  } catch {}
  let cursorHidden = false;
  const held = new Set();
  const locked = () => document.pointerLockElement === stage;

  function lock() {
    if (!enabled || !cursorHidden || locked()) return;
    // Refused without a recent click when the user pressed Esc; the next click on the stage asks again.
    stage.requestPointerLock?.()?.catch?.(() => {});
  }
  function unlock() {
    if (locked()) document.exitPointerLock();
  }
  function releaseButtons() {
    for (const button of held) send({ type: 'relative', button, down: false });
    held.clear();
  }

  document.addEventListener('pointerlockchange', () => {
    if (!locked()) releaseButtons();
  });
  window.addEventListener('blur', releaseButtons);

  // Capturing on window runs before the absolute mouse handlers, which must not see these events.
  function capture(type, handler) {
    window.addEventListener(type, (event) => {
      if (!locked()) return;
      event.preventDefault();
      event.stopImmediatePropagation();
      handler(event);
    }, { capture: true, passive: false });
  }
  capture('mousemove', (event) => {
    if (event.movementX || event.movementY) send({ type: 'relative', dx: event.movementX, dy: event.movementY });
  });
  capture('mousedown', (event) => {
    if (event.button > 4) return;
    held.add(event.button);
    send({ type: 'relative', button: event.button, down: true });
  });
  capture('mouseup', (event) => {
    // The button may have gone down before the lock, so its release is always sent; the host ignores spare ones.
    if (event.button > 4) return;
    held.delete(event.button);
    send({ type: 'relative', button: event.button, down: false });
  });
  capture('wheel', (event) => {
    const unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? stage.clientHeight : 1;
    send({ type: 'wheel', dx: event.deltaX * unit, dy: event.deltaY * unit });
  });
  stage.addEventListener('mousedown', lock);

  return {
    get enabled() {
      return enabled;
    },
    setEnabled(value) {
      enabled = Boolean(value);
      try {
        (storage ?? localStorage).setItem(STORAGE_KEY, enabled ? '1' : '0');
      } catch {}
      if (enabled) lock();
      else unlock();
    },
    setCursorShape(shape) {
      cursorHidden = shape === 'none';
      if (cursorHidden) lock();
      else unlock();
    },
  };
}
