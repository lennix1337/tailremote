const CHECK_MS = 1000;
const PROBE_TIMEOUT_MS = 2000;

// Notices a restarted host sooner than ICE does. A host repeats even a still picture several times a second, so a second
// without packets means trouble; only a host that answers 404 for the session has really dropped it.
export function createSessionGoneCheck({
  isActive,
  getSessionId,
  readDiag,
  onGone,
  fetchImpl = (...args) => fetch(...args),
  isVisible = () => document.visibilityState === 'visible',
}) {
  let timer = null;
  let lastPackets = null;

  const isGone = async () => {
    try {
      const response = await fetchImpl('/api/sessions/' + encodeURIComponent(getSessionId()) + '/stats', {
        cache: 'no-store',
        signal: AbortSignal.timeout(PROBE_TIMEOUT_MS),
      });
      return response.status === 404;
    } catch {
      return false;
    }
  };

  const check = async () => {
    if (!isActive()) return;
    if (!isVisible() || !getSessionId()) {
      lastPackets = null;
      return;
    }
    const packets = (await readDiag())?.packetsReceived;
    const silent = Number.isFinite(packets) && packets === lastPackets;
    lastPackets = packets;
    if (silent && await isGone() && timer !== null && isActive()) {
      stop();
      onGone();
    }
  };

  const schedule = () => {
    const id = timer = setTimeout(async () => {
      await check();
      if (timer === id) schedule();
    }, CHECK_MS);
  };

  const stop = () => {
    clearTimeout(timer);
    timer = null;
  };

  return {
    start() {
      stop();
      lastPackets = null;
      schedule();
    },
    stop,
  };
}
