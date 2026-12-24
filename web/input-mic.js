// Sends this device's microphone to a host that can offer it to Windows apps.
const SAMPLE_RATE = 48000;
const PACKET_SAMPLES = 480;
const TYPE = 0x0b;

const WORKLET = `
registerProcessor('tailremote-mic', class extends AudioWorkletProcessor {
  constructor() {
    super();
    this.samples = new Float32Array(${PACKET_SAMPLES});
    this.used = 0;
  }
  process([input]) {
    for (const sample of input[0] || []) {
      this.samples[this.used++] = sample;
      if (this.used === this.samples.length) {
        this.port.postMessage(this.samples);
        this.used = 0;
      }
    }
    return true;
  }
});`;

export function micPacket(seq, samples) {
  const view = new DataView(new ArrayBuffer(3 + samples.length * 2));
  view.setUint8(0, TYPE);
  view.setUint16(1, seq, true);
  samples.forEach((sample, index) => {
    view.setInt16(3 + index * 2, Math.round(Math.max(-1, Math.min(1, sample)) * 32767), true);
  });
  return view.buffer;
}

// Off until asked for, and it stays on across reconnects. `onChange` hears about every switch, also one made by the system.
export function installMic({ send, onChange }) {
  let active = null;
  let seq = 0;

  function stop() {
    const capture = active;
    if (!capture) return;
    active = null;
    for (const track of capture.stream.getTracks()) track.stop();
    capture.context?.close();
    onChange();
  }

  async function start() {
    const stream = await navigator.mediaDevices.getUserMedia({
      audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
    });
    const capture = active = { stream, context: null };
    try {
      const context = capture.context = new AudioContext({ sampleRate: SAMPLE_RATE });
      const module = URL.createObjectURL(new Blob([WORKLET], { type: 'text/javascript' }));
      await context.audioWorklet.addModule(module).finally(() => URL.revokeObjectURL(module));
      const node = new AudioWorkletNode(context, 'tailremote-mic', { numberOfOutputs: 0, channelCount: 1, channelCountMode: 'explicit' });
      node.port.onmessage = ({ data }) => {
        if (active !== capture) return;
        seq = (seq + 1) & 0xffff;
        send(micPacket(seq, data));
      };
      context.createMediaStreamSource(stream).connect(node);
      await context.resume();
      stream.getAudioTracks()[0].addEventListener('ended', stop);
    } catch (error) {
      stop();
      throw error;
    }
    onChange();
  }

  return {
    get on() { return Boolean(active); },
    start,
    stop,
  };
}
