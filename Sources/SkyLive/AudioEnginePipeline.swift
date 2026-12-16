import AVFoundation
import Foundation

public enum AudioPipelineError: Error, LocalizedError, Sendable {
    case microphonePermissionDenied
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone permission is required for live voice control."
        case .engineStartFailed(let detail):
            return "Failed to start AVAudioEngine: \(detail)"
        }
    }
}

/// Manages bidirectional microphone capture (16kHz PCM16 mono) and AI voice playback
/// (24kHz PCM16 mono from Gemini Live) with macOS hardware Voice Processing Acoustic
/// Echo Cancellation (AEC) so users can barge in mid-sentence.
public final class VoiceAudioPipeline: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let playbackFormat: AVAudioFormat
    private let lock = NSLock()
    private var isRunning = false
    private var inputMuted = false
    private var pendingPlaybackBuffers = 0
    private var playbackGeneration = 0
    private var onPlaybackIdle: (@Sendable () -> Void)?
    private var onAudioLevel: (@Sendable (Float) -> Void)?
    private var lastLevelEmitTime: TimeInterval = 0

    public init() {
        self.playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        )!
    }

    public func setOnPlaybackIdle(_ callback: (@Sendable () -> Void)?) {
        lock.lock()
        onPlaybackIdle = callback
        lock.unlock()
    }

    /// Receives normalized `[0.0, 1.0]` live microphone / speaker audio amplitude (~24Hz throttled)
    /// to drive the Aurora breathing waveform; emits zero callbacks while stopped.
    public func setOnAudioLevel(_ callback: (@Sendable (Float) -> Void)?) {
        lock.lock()
        onAudioLevel = callback
        lock.unlock()
    }

    public static func hasMicrophonePermission() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public static func requestMicrophonePermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    public func setInputMuted(_ muted: Bool) {
        lock.lock()
        inputMuted = muted
        lock.unlock()
    }

    /// Starts microphone input capture with Voice Processing AEC enabled and readies the
    /// output playback node. Emits mono 16kHz PCM16 little-endian audio chunks.
    public func start(
        initiallyMuted: Bool = false,
        onInputPCM16: @escaping @Sendable (Data) -> Void
    ) throws {
        guard Self.hasMicrophonePermission() else {
            throw AudioPipelineError.microphonePermissionDenied
        }

        lock.lock()
        defer { lock.unlock() }
        guard !isRunning else { return }
        inputMuted = initiallyMuted

        let inputNode = engine.inputNode
        try inputNode.setVoiceProcessingEnabled(true)

        if !engine.attachedNodes.contains(playerNode) {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: playbackFormat)
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ),
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AudioPipelineError.engineStartFailed("Could not initialize 16kHz PCM16 audio converter.")
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1600, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.lock()
            let muted = self.inputMuted
            self.lock.unlock()
            if muted { return }

            let ratio = targetFormat.sampleRate / inputFormat.sampleRate
            let frameCapacity = AVAudioFrameCount(max(Double(buffer.frameLength) * ratio, 1))
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else {
                return
            }

            var error: NSError?
            var consumed = false
            converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            if error == nil, let channelData = outBuffer.int16ChannelData {
                let sampleCount = Int(outBuffer.frameLength)
                let byteCount = sampleCount * MemoryLayout<Int16>.size
                let data = Data(bytes: channelData[0], count: byteCount)
                self.emitAudioLevelIfDue(samples: channelData[0], count: sampleCount)
                onInputPCM16(data)
            }
        }

        do {
            try engine.start()
            playerNode.play()
            isRunning = true
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AudioPipelineError.engineStartFailed(error.localizedDescription)
        }
    }

    /// Schedules a 24kHz little-endian mono PCM16 chunk received from Gemini Live for playback.
    public func enqueueOutputPCM24k(_ pcm16Data: Data) {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return }

        lock.lock()
        let running = isRunning
        lock.unlock()
        guard running else { return }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: playbackFormat,
            frameCapacity: AVAudioFrameCount(sampleCount)
        ),
        let floatChannel = buffer.floatChannelData?[0] else {
            return
        }

        buffer.frameLength = AVAudioFrameCount(sampleCount)
        pcm16Data.withUnsafeBytes { rawBuffer in
            let int16Ptr = rawBuffer.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            var sumSq: Float = 0
            for i in 0..<sampleCount {
                let v = Float(Int16(littleEndian: int16Ptr[i])) * scale
                floatChannel[i] = v
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Float(max(sampleCount, 1)))
            self.emitNormalizedLevelIfDue(min(1.0, rms * 3.2))
        }

        lock.lock()
        if !playerNode.isPlaying {
            playerNode.play()
        }
        pendingPlaybackBuffers += 1
        let gen = playbackGeneration
        playerNode.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            var idleCallback: (@Sendable () -> Void)?
            self.lock.lock()
            if self.playbackGeneration == gen, self.pendingPlaybackBuffers > 0 {
                self.pendingPlaybackBuffers -= 1
                if self.pendingPlaybackBuffers == 0 {
                    idleCallback = self.onPlaybackIdle
                }
            }
            self.lock.unlock()
            idleCallback?()
        }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard isRunning else { return }
        playbackGeneration += 1
        pendingPlaybackBuffers = 0
        engine.inputNode.removeTap(onBus: 0)
        playerNode.stop()
        engine.stop()
        isRunning = false
    }

    /// Immediately flushes queued AI speech buffers on voice barge-in or emergency stop.
    public func flushPlayback() {
        lock.lock()
        defer { lock.unlock() }
        guard isRunning else { return }
        playbackGeneration += 1
        pendingPlaybackBuffers = 0
        playerNode.stop()
        playerNode.play()
    }

    private func emitAudioLevelIfDue(samples: UnsafePointer<Int16>, count: Int) {
        guard count > 0 else { return }
        var sumSq: Float = 0
        let scale: Float = 1.0 / 32768.0
        for i in 0..<count {
            let v = Float(samples[i]) * scale
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Float(count))
        // Perceptually boosted amplitude curve so conversational speech drives clear bar heights.
        let boosted = min(1.0, pow(rms * 4.5, 0.75))
        emitNormalizedLevelIfDue(boosted)
    }

    private func emitNormalizedLevelIfDue(_ level: Float) {
        let now = ProcessInfo.processInfo.systemUptime
        var cb: (@Sendable (Float) -> Void)?
        lock.lock()
        if (now - lastLevelEmitTime) >= 0.042 {
            lastLevelEmitTime = now
            cb = onAudioLevel
        }
        lock.unlock()
        cb?(level)
    }
}
