from __future__ import annotations

import collections
import threading
from collections.abc import Callable


class VoiceAudioPipeline:
    """Bidirectional PCM16 audio I/O for Windows (`sounddevice`):
    - Microphone capture: 16kHz mono Int16 PCM chunks -> Gemini Live
    - AI speech playback: 24kHz mono Int16 PCM buffer with instant `flush_playback()` on barge-in"""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._input_muted = False
        self._running = False
        self._in_stream = None
        self._out_stream = None
        self._play_chunks: collections.deque[bytearray] = collections.deque()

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
            self._play_chunks.clear()

        def input_callback(indata: bytes, _frames: int, _time_info: object, _status: object) -> None:
            with self._lock:
                if self._input_muted:
                    return
            on_input_pcm16(bytes(indata))

        def output_callback(outdata: bytearray, frames: int, _time_info: object, _status: object) -> None:
            needed = frames * 2  # 16-bit mono = 2 bytes per frame
            written = 0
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
            if written < needed:
                outdata[written:needed] = b"\x00" * (needed - written)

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

    def stop(self) -> None:
        with self._lock:
            if not self._running:
                return
            self._running = False
            self._play_chunks.clear()
        if self._in_stream is not None:
            self._in_stream.stop()
            self._in_stream.close()
            self._in_stream = None
        if self._out_stream is not None:
            self._out_stream.stop()
            self._out_stream.close()
            self._out_stream = None
