from __future__ import annotations

import array
import collections
import math
import sys
import threading
import time
from collections.abc import Callable

from ..core.models import AudioMonitoringMode


def compute_pcm16_rms(pcm16_bytes: bytes) -> float:
    """Computes normalized [0.0, 1.0] RMS energy of little-endian signed 16-bit PCM bytes
    using pure stdlib `array` (Python 3.11–3.14 compatible, zero C extension dependencies)."""
    usable_len = len(pcm16_bytes) - (len(pcm16_bytes) % 2)
    if usable_len <= 0:
        return 0.0
    samples = array.array("h")
    samples.frombytes(pcm16_bytes[:usable_len])
    if sys.byteorder != "little":
        samples.byteswap()
    if not samples:
        return 0.0
    mean_sq = sum(s * s for s in samples) / float(len(samples))
    return min(1.0, math.sqrt(mean_sq) / 32768.0)


class AdaptiveEchoGate:
    """Pure Python acoustic echo gate for Windows speaker playback:
    - `HEADSET` mode: full-duplex pass-through with zero attenuation
    - `SPEAKER` mode: while AI speech is playing (plus a 250ms acoustic hangover window),
      raises the mic transmission floor dynamically relative to output RMS so speaker echo
      cannot self-trigger barge-in, while loud close-mic human speech can still interrupt."""

    def __init__(
        self,
        mode: AudioMonitoringMode = AudioMonitoringMode.SPEAKER,
        echo_ratio: float = 1.75,
        min_barge_in_rms: float = 0.08,
        hangover_seconds: float = 0.25,
    ) -> None:
        self.mode = mode
        self.echo_ratio = max(1.0, float(echo_ratio))
        self.min_barge_in_rms = max(0.01, float(min_barge_in_rms))
        self.hangover_seconds = max(0.0, float(hangover_seconds))
        self._smoothed_output_rms: float = 0.0
        self._last_playback_ts: float = -1e9

    def observe_output_chunk(self, pcm16_bytes: bytes, timestamp: float) -> None:
        rms = compute_pcm16_rms(pcm16_bytes)
        self._smoothed_output_rms = 0.65 * self._smoothed_output_rms + 0.35 * rms
        if rms > 0.004:
            self._last_playback_ts = timestamp

    def should_transmit_input(
        self,
        mic_pcm16_bytes: bytes,
        timestamp: float,
        is_output_playing: bool,
    ) -> bool:
        if self.mode == AudioMonitoringMode.HEADSET:
            return True

        in_hangover = (timestamp - self._last_playback_ts) <= self.hangover_seconds
        if not is_output_playing and not in_hangover:
            self._smoothed_output_rms *= 0.8
            return True

        mic_rms = compute_pcm16_rms(mic_pcm16_bytes)
        dynamic_threshold = min(0.85, max(self.min_barge_in_rms, self._smoothed_output_rms * self.echo_ratio))
        return mic_rms >= dynamic_threshold

    def reset(self) -> None:
        self._smoothed_output_rms = 0.0
        self._last_playback_ts = -1e9


class VoiceAudioPipeline:
    """Bidirectional PCM16 audio I/O for Windows (`sounddevice`) with pure-Python
    `AdaptiveEchoGate` (speaker/headset toggle), generation-guarded playback flushing,
    and deadlock-free lock discipline (`self._lock` never wraps blocking stream I/O or callbacks)."""

    STALE_PLAYBACK_HEAL_SECONDS: float = 0.5

    def __init__(self, monitoring_mode: AudioMonitoringMode = AudioMonitoringMode.SPEAKER) -> None:
        self._lock = threading.Lock()
        self._input_muted = False
        self._running = False
        self._was_playing = False
        self._playback_generation: int = 0
        self._last_playback_enqueue_ts: float = -1e9
        self._last_output_callback_ts: float = -1e9
        self._in_stream = None
        self._out_stream = None
        self._play_chunks: collections.deque[tuple[int, bytearray]] = collections.deque()
        self._echo_gate = AdaptiveEchoGate(mode=monitoring_mode)
        self._on_playback_idle: Callable[[], None] | None = None
        self._on_audio_level: Callable[[float], None] | None = None
        self._last_level_emit_ts: float = 0.0

    @property
    def playback_generation(self) -> int:
        with self._lock:
            return self._playback_generation

    def set_monitoring_mode(self, mode: AudioMonitoringMode) -> None:
        with self._lock:
            self._echo_gate.mode = mode

    def set_on_playback_idle(self, callback: Callable[[], None] | None) -> None:
        with self._lock:
            self._on_playback_idle = callback

    def set_on_audio_level(self, callback: Callable[[float], None] | None) -> None:
        with self._lock:
            self._on_audio_level = callback

    def set_input_muted(self, muted: bool) -> None:
        with self._lock:
            self._input_muted = muted

    def _take_level_callback_locked(self, now: float) -> Callable[[float], None] | None:
        """Must be called while holding `self._lock`; returns the callback without invoking it."""
        if (now - self._last_level_emit_ts) >= 0.042:
            self._last_level_emit_ts = now
            return self._on_audio_level
        return None

    @staticmethod
    def _close_stream_unlocked(stream: object | None) -> None:
        if stream is None:
            return
        try:
            stream.stop()  # type: ignore[attr-defined]
        except Exception:
            pass
        try:
            stream.close()  # type: ignore[attr-defined]
        except Exception:
            pass

    def start(
        self,
        on_input_pcm16: Callable[[bytes], None],
        initially_muted: bool = False,
    ) -> None:
        import sounddevice as sd  # type: ignore[import-not-found]

        now_init = time.monotonic()
        with self._lock:
            if self._running:
                return
            self._input_muted = initially_muted
            self._was_playing = False
            self._playback_generation += 1
            self._last_playback_enqueue_ts = -1e9
            self._last_output_callback_ts = now_init
            self._play_chunks.clear()
            self._echo_gate.reset()
            stale_in = self._in_stream
            stale_out = self._out_stream
            self._in_stream = None
            self._out_stream = None

        # Never call blocking sounddevice stream teardown while holding self._lock
        self._close_stream_unlocked(stale_in)
        self._close_stream_unlocked(stale_out)

        def input_callback(indata: bytes, _frames: int, _time_info: object, _status: object) -> None:
            raw = bytes(indata)
            now = time.monotonic()
            level_cb: Callable[[float], None] | None = None
            level_val = 0.0
            out_stream_ref = self._out_stream
            out_active = True if out_stream_ref is None else bool(getattr(out_stream_ref, "active", True))

            with self._lock:
                if not self._running:
                    return
                if self._input_muted:
                    level_cb = self._take_level_callback_locked(now)
                    muted = True
                    allowed = False
                else:
                    muted = False
                    if self._play_chunks:
                        last_activity = max(self._last_playback_enqueue_ts, self._last_output_callback_ts)
                        if (not out_active) or ((now - last_activity) > self.STALE_PLAYBACK_HEAL_SECONDS):
                            self._play_chunks.clear()
                            self._was_playing = False
                    is_playing = bool(self._play_chunks)
                    allowed = self._echo_gate.should_transmit_input(raw, timestamp=now, is_output_playing=is_playing)
                    if allowed:
                        level_cb = self._take_level_callback_locked(now)

            if muted:
                if level_cb is not None:
                    level_cb(0.0)
                on_input_pcm16(b"\x00" * len(raw))
                return

            if allowed:
                rms = compute_pcm16_rms(raw)
                level_val = min(1.0, (rms * 4.5) ** 0.75)
                if level_cb is not None:
                    level_cb(level_val)
                on_input_pcm16(raw)
            else:
                on_input_pcm16(b"\x00" * len(raw))

        def output_callback(outdata: bytearray, frames: int, _time_info: object, _status: object) -> None:
            needed = frames * 2  # 16-bit mono = 2 bytes per frame
            written = 0
            idle_cb: Callable[[], None] | None = None
            level_cb: Callable[[float], None] | None = None
            level_val = 0.0
            now = time.monotonic()

            with self._lock:
                self._last_output_callback_ts = now
                cur_gen = self._playback_generation
                while written < needed and self._play_chunks:
                    chunk_gen, head = self._play_chunks[0]
                    if chunk_gen != cur_gen:
                        self._play_chunks.popleft()
                        continue
                    take = min(needed - written, len(head))
                    outdata[written : written + take] = head[:take]
                    written += take
                    if take == len(head):
                        self._play_chunks.popleft()
                    else:
                        del head[:take]

                if written > 0:
                    self._was_playing = True
                    chunk = bytes(outdata[:written])
                    self._echo_gate.observe_output_chunk(chunk, timestamp=now)
                    level_cb = self._take_level_callback_locked(now)
                    if level_cb is not None:
                        level_val = min(1.0, compute_pcm16_rms(chunk) * 3.2)
                elif self._was_playing:
                    self._was_playing = False
                    idle_cb = self._on_playback_idle

            if written < needed:
                outdata[written:needed] = b"\x00" * (needed - written)

            if level_cb is not None:
                level_cb(level_val)
            if idle_cb is not None:
                idle_cb()

        in_stream = sd.RawInputStream(
            samplerate=16_000,
            channels=1,
            dtype="int16",
            blocksize=1600,
            callback=input_callback,
        )
        out_stream = sd.RawOutputStream(
            samplerate=24_000,
            channels=1,
            dtype="int16",
            blocksize=2400,
            callback=output_callback,
        )
        with self._lock:
            self._in_stream = in_stream
            self._out_stream = out_stream
            self._running = True

        # Start streams OUTSIDE self._lock so PortAudio callback threads cannot deadlock on self._lock
        try:
            in_stream.start()
            out_stream.start()
        except Exception:
            with self._lock:
                self._running = False
                self._in_stream = None
                self._out_stream = None
            self._close_stream_unlocked(in_stream)
            self._close_stream_unlocked(out_stream)
            raise

    def enqueue_output_pcm24k(self, pcm16_data: bytes, generation: int | None = None) -> None:
        if not pcm16_data:
            return
        now = time.monotonic()
        with self._lock:
            if not self._running:
                return
            if generation is not None and generation != self._playback_generation:
                return
            self._last_playback_enqueue_ts = now
            self._play_chunks.append((self._playback_generation, bytearray(pcm16_data)))

    def flush_playback(self) -> None:
        with self._lock:
            self._playback_generation += 1
            self._play_chunks.clear()
            self._was_playing = False
            self._echo_gate.reset()

    def stop(self) -> None:
        with self._lock:
            if not self._running and self._in_stream is None and self._out_stream is None:
                return
            self._running = False
            self._was_playing = False
            self._playback_generation += 1
            self._play_chunks.clear()
            self._echo_gate.reset()
            in_stream = self._in_stream
            out_stream = self._out_stream
            self._in_stream = None
            self._out_stream = None

        # Stop and close streams OUTSIDE self._lock to eliminate AB-BA callback lock inversion
        self._close_stream_unlocked(in_stream)
        self._close_stream_unlocked(out_stream)
