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
    `AdaptiveEchoGate` (speaker/headset toggle) and `on_playback_idle` callback."""

    def __init__(self, monitoring_mode: AudioMonitoringMode = AudioMonitoringMode.SPEAKER) -> None:
        self._lock = threading.Lock()
        self._input_muted = False
        self._running = False
        self._was_playing = False
        self._in_stream = None
        self._out_stream = None
        self._play_chunks: collections.deque[bytearray] = collections.deque()
        self._echo_gate = AdaptiveEchoGate(mode=monitoring_mode)
        self._on_playback_idle: Callable[[], None] | None = None
        self._on_audio_level: Callable[[float], None] | None = None
        self._last_level_emit_ts: float = 0.0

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

    def start(
        self,
        on_input_pcm16: Callable[[bytes], None],
        initially_muted: bool = False,
    ) -> None:
        import sounddevice as sd  # type: ignore[import-not-found]

        with self._lock:
            if self._running:
                return
            self._input_muted = initially_muted
            self._was_playing = False
            self._play_chunks.clear()
            self._echo_gate.reset()

        def input_callback(indata: bytes, _frames: int, _time_info: object, _status: object) -> None:
            raw = bytes(indata)
            now = time.monotonic()
            with self._lock:
                if self._input_muted:
                    self._emit_level_if_due(0.0, now)
                    on_input_pcm16(b"\x00" * len(raw))
                    return
                is_playing = bool(self._play_chunks)
                allowed = self._echo_gate.should_transmit_input(raw, timestamp=now, is_output_playing=is_playing)
            if allowed:
                rms = compute_pcm16_rms(raw)
                boosted = min(1.0, (rms * 4.5) ** 0.75)
                self._emit_level_if_due(boosted, now)
                on_input_pcm16(raw)
            else:
                on_input_pcm16(b"\x00" * len(raw))

        def output_callback(outdata: bytearray, frames: int, _time_info: object, _status: object) -> None:
            needed = frames * 2  # 16-bit mono = 2 bytes per frame
            written = 0
            idle_cb: Callable[[], None] | None = None
            now = time.monotonic()
            with self._lock:
                while written < needed and self._play_chunks:
                    head = self._play_chunks[0]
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
                    self._emit_level_if_due(min(1.0, compute_pcm16_rms(chunk) * 3.2), now)
                elif self._was_playing:
                    self._was_playing = False
                    idle_cb = self._on_playback_idle

            if written < needed:
                outdata[written:needed] = b"\x00" * (needed - written)

            if idle_cb is not None:
                idle_cb()

        self._in_stream = sd.RawInputStream(
            samplerate=16_000,
            channels=1,
            dtype="int16",
            blocksize=1600,
            callback=input_callback,
        )
        self._out_stream = sd.RawOutputStream(
            samplerate=24_000,
            channels=1,
            dtype="int16",
            blocksize=2400,
            callback=output_callback,
        )
        self._in_stream.start()
        self._out_stream.start()
        with self._lock:
            self._running = True

    def enqueue_output_pcm24k(self, pcm16_data: bytes) -> None:
        if not pcm16_data:
            return
        with self._lock:
            if not self._running:
                return
            self._play_chunks.append(bytearray(pcm16_data))

    def flush_playback(self) -> None:
        with self._lock:
            self._play_chunks.clear()
            self._was_playing = False

    def _emit_level_if_due(self, level: float, now: float) -> None:
        cb: Callable[[float], None] | None = None
        with self._lock:
            if (now - self._last_level_emit_ts) >= 0.042:
                self._last_level_emit_ts = now
                cb = self._on_audio_level
        if cb is not None:
            cb(level)

    def stop(self) -> None:
        with self._lock:
            if not self._running:
                return
            self._running = False
            self._was_playing = False
            self._play_chunks.clear()
            self._echo_gate.reset()
        if self._in_stream is not None:
            self._in_stream.stop()
            self._in_stream.close()
            self._in_stream = None
        if self._out_stream is not None:
            self._out_stream.stop()
            self._out_stream.close()
            self._out_stream = None
