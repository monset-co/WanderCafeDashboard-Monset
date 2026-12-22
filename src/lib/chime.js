// The new-order bell, made with Web Audio (no sound file). Browsers keep a page silent until someone taps
// or types on it, so every tap also makes sure sound is on; useSoundReady() says whether it is.
import { useSyncExternalStore } from 'react'

const Ctx = window.AudioContext ?? window.webkitAudioContext
const ctx = Ctx ? new Ctx() : null
const listeners = new Set()

if (ctx) {
  // iPhone and iPad: play even with the silent switch on, like a video would.
  if (navigator.audioSession) navigator.audioSession.type = 'playback'
  const wake = () => ctx.state !== 'running' && ctx.resume().catch(() => {})
  // Kept for good: the device can pause sound again (a call, the screen locking).
  for (const e of ['pointerup', 'click', 'keydown']) addEventListener(e, wake, { capture: true, passive: true })
  document.addEventListener('visibilitychange', () => document.visibilityState === 'visible' && wake())
  ctx.addEventListener('statechange', () => listeners.forEach((fn) => fn()))
}

export const useSoundReady = () => useSyncExternalStore((fn) => (listeners.add(fn), () => listeners.delete(fn)), () => ctx?.state === 'running')

// One "ding-dong", twice. The compressor lets it be loud without crackling.
export function chime() {
  if (ctx?.state !== 'running') return
  const out = ctx.createDynamicsCompressor()
  out.connect(ctx.destination)
  for (const [at, freq] of [[0, 1175], [0.22, 880], [0.75, 1175], [0.97, 880]]) {
    for (const [overtone, level] of [[1, 0.7], [2, 0.3], [3, 0.12]]) {
      const osc = ctx.createOscillator()
      const gain = ctx.createGain()
      const t = ctx.currentTime + at
      osc.frequency.value = freq * overtone
      gain.gain.setValueAtTime(0.0001, t)
      gain.gain.exponentialRampToValueAtTime(level, t + 0.01)
      gain.gain.exponentialRampToValueAtTime(0.0001, t + 0.9)
      osc.connect(gain).connect(out)
      osc.start(t)
      osc.stop(t + 0.95)
    }
  }
}
