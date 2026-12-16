import AVFoundation
import Foundation
import SkyCore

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

public enum AudioEchoProtectionKind: String, Sendable {
    case hardwareVPIO
    case softwareAdaptiveGate
}

/// Pure-Swift adaptive acoustic echo gate engaged automatically whenever macOS hardware
/// `VoiceProcessingIO` cannot initialize (e.g. multi-mic arrays / virtual audio devices -> `-10875`).
public struct SwiftAdaptiveEchoGate: Sendable {
    public var mode: AudioMonitoringMode
    public var echoRatio: Float
    public var minBargeInRMS: Float
    public var hangoverSeconds: TimeInterval

    private var smoothedOutputRMS: Float = 0.0
    private var lastPlaybackTimestamp: TimeInterval = -1e9

    public init(
        mode: AudioMonitoringMode = .speaker,
        echoRatio: Float = 1.75,
        minBargeInRMS: Float = 0.08,
        hangoverSeconds: TimeInterval = 0.25
    ) {
        self.mode = mode
        self.echoRatio = max(1.0, echoRatio)
        self.minBargeInRMS = max(0.01, minBargeInRMS)
        self.hangoverSeconds = max(0.0, hangoverSeconds)
    }

    public mutating func observeOutputRMS(_ rms: Float, at timestamp: TimeInterval) {
        smoothedOutputRMS = 0.65 * smoothedOutputRMS + 0.35 * rms
        if rms > 0.004 {
            lastPlaybackTimestamp = timestamp
        }
    }

    public mutating func shouldTransmitInput(
        micRMS: Float,
        at timestamp: TimeInterval,
        isOutputPlaying: Bool
    ) -> Bool {
        if mode == .headset {
            return true
        }
        let inHangover = (timestamp - lastPlaybackTimestamp) <= hangoverSeconds
        if !isOutputPlaying && !inHangover {
            smoothedOutputRMS *= 0.8
            return true
        }
        let threshold = min(0.85, max(minBargeInRMS, smoothedOutputRMS * echoRatio))
        return micRMS >= threshold
    }

    public mutating func reset() {
        smoothedOutputRMS = 0.0
        lastPlaybackTimestamp = -1e9
    }
}

/// Manages bidirectional microphone capture (16kHz PCM16 mono) and AI voice playback
/// (24kHz PCM16 mono from Gemini Live). Automatically handles multi-channel MacBook mic arrays
/// (e.g. 3-ch 48kHz) and seamlessly falls back from hardware Voice Processing (`-10875`) to
/// standard `AVAudioEngine` + `SwiftAdaptiveEchoGate`.
public final class VoiceAudioPipeline: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private let playbackFormat: AVAudioFormat
    private let lock = NSLock()

    private var isRunning = false
    private var inputMuted = false
    private var pendingPlaybackBuffers = 0
    private var playbackGeneration: UInt64 = 0
    private var lastPlaybackEnqueueAt: CFAbsoluteTime = 0
    private var configChangeObserver: NSObjectProtocol?
    private var hardwareVPIOUnavailable = false
    private var activeEchoProtection: AudioEchoProtectionKind = .hardwareVPIO
    private var echoGate = SwiftAdaptiveEchoGate(mode: .speaker)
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

    public var currentPlaybackGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return playbackGeneration
    }

    public var currentPendingPlaybackBuffers: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingPlaybackBuffers
    }

    public func setMonitoringMode(_ mode: AudioMonitoringMode) {
        lock.lock()
        echoGate.mode = mode
        lock.unlock()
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

    /// Starts bidirectional audio capture & playback. Tries macOS hardware Voice Processing first;
    /// if CoreAudio returns `-10875` (`kAudioUnitErr_FailedInitialization`) or any VPIO error,
    /// seamlessly rebuilds a clean standard `AVAudioEngine` paired with `SwiftAdaptiveEchoGate`.
    @discardableResult
    public func start(
        initiallyMuted: Bool = false,
        monitoringMode: AudioMonitoringMode = .speaker,
        onInputPCM16: @escaping @Sendable (Data) -> Void
    ) throws -> AudioEchoProtectionKind {
        guard Self.hasMicrophonePermission() else {
            throw AudioPipelineError.microphonePermissionDenied
        }

        lock.lock()
        if isRunning {
            let active = activeEchoProtection
            lock.unlock()
            return active
        }
        inputMuted = initiallyMuted
        echoGate.mode = monitoringMode
        echoGate.reset()
        let vpioAllowed = !hardwareVPIOUnavailable
        let oldObserver = configChangeObserver
        configChangeObserver = nil
        lock.unlock()

        if let oldObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }

        // Multi-channel MacBook mic arrays (e.g. 3-ch MacBook Air) and previously failed VPIO
        // devices trigger CoreAudio -10875 on subsequent starts; skip VPIO directly on those devices.
        let shouldAttemptVPIO = vpioAllowed && Self.isHardwareVPIOLikelySupported()

        if shouldAttemptVPIO {
            do {
                let (freshEngine, freshPlayer) = try buildAndStartEngine(
                    enableVoiceProcessing: true,
                    onInputPCM16: onInputPCM16
                )
                installRunningEngine(
                    freshEngine: freshEngine,
                    freshPlayer: freshPlayer,
                    protection: .hardwareVPIO
                )
                return .hardwareVPIO
            } catch {
                lock.lock()
                hardwareVPIOUnavailable = true
                lock.unlock()
                // Allow coreaudiod a brief moment to release the failed VPIO aggregate unit.
                Thread.sleep(forTimeInterval: 0.15)
            }
        }

        do {
            let (freshEngine, freshPlayer) = try buildAndStartEngine(
                enableVoiceProcessing: false,
                onInputPCM16: onInputPCM16
            )
            installRunningEngine(
                freshEngine: freshEngine,
                freshPlayer: freshPlayer,
                protection: .softwareAdaptiveGate
            )
            return .softwareAdaptiveGate
        } catch let fallbackError {
            throw AudioPipelineError.engineStartFailed(fallbackError.localizedDescription)
        }
    }

    private func installRunningEngine(
        freshEngine: AVAudioEngine,
        freshPlayer: AVAudioPlayerNode,
        protection: AudioEchoProtectionKind
    ) {
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: freshEngine,
            queue: nil
        ) { [weak self, weak freshEngine] _ in
            guard let self, let freshEngine else { return }
            self.handleConfigurationChange(for: freshEngine)
        }

        lock.lock()
        let previousEngine = self.engine
        let previousPlayer = self.playerNode
        let previousObserver = self.configChangeObserver
        self.engine = freshEngine
        self.playerNode = freshPlayer
        self.configChangeObserver = observer
        self.activeEchoProtection = protection
        self.playbackGeneration &+= 1
        self.pendingPlaybackBuffers = 0
        self.lastPlaybackEnqueueAt = 0
        self.isRunning = true
        lock.unlock()

        if let previousObserver {
            NotificationCenter.default.removeObserver(previousObserver)
        }
        if previousEngine !== freshEngine {
            Self.teardownEngineUnlocked(engine: previousEngine, player: previousPlayer)
        }
    }

    private func handleConfigurationChange(for targetEngine: AVAudioEngine) {
        var idleCallback: (@Sendable () -> Void)?
        lock.lock()
        let shouldRestart = isRunning && (self.engine === targetEngine)
        if shouldRestart {
            if pendingPlaybackBuffers > 0 {
                idleCallback = onPlaybackIdle
            }
            playbackGeneration &+= 1
            pendingPlaybackBuffers = 0
            lastPlaybackEnqueueAt = 0
            echoGate.reset()
        }
        lock.unlock()

        idleCallback?()
        if shouldRestart && !targetEngine.isRunning {
            targetEngine.prepare()
            try? targetEngine.start()
        }
    }

    private static func teardownEngineUnlocked(engine: AVAudioEngine, player: AVAudioPlayerNode) {
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        engine.reset()
    }

    private static func isHardwareVPIOLikelySupported() -> Bool {
        let probe = AVAudioEngine()
        let chCount = probe.inputNode.outputFormat(forBus: 0).channelCount
        // Apple's macOS AUVPIO commonly fails kAUInitialize (-10875) on >2-channel mic arrays.
        return chCount >= 1 && chCount <= 2
    }

    private func buildAndStartEngine(
        enableVoiceProcessing: Bool,
        onInputPCM16: @escaping @Sendable (Data) -> Void
    ) throws -> (AVAudioEngine, AVAudioPlayerNode) {
        let freshEngine = AVAudioEngine()
        let freshPlayer = AVAudioPlayerNode()
        var started = false
        defer {
            if !started {
                Self.teardownEngineUnlocked(engine: freshEngine, player: freshPlayer)
            }
        }

        let inputNode = freshEngine.inputNode
        if enableVoiceProcessing {
            try inputNode.setVoiceProcessingEnabled(true)
        }

        freshEngine.attach(freshPlayer)
        freshEngine.connect(freshPlayer, to: freshEngine.mainMixerNode, format: playbackFormat)

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AudioPipelineError.engineStartFailed("Audio input device reported invalid format (\(hwFormat)).")
        }

        guard let monoSourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwFormat.sampleRate,
            channels: 1,
            interleaved: false
        ),
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ),
        let converter = AVAudioConverter(from: monoSourceFormat, to: targetFormat) else {
            throw AudioPipelineError.engineStartFailed("Could not initialize mono 16kHz PCM16 audio converter.")
        }

        let useSoftwareGate = !enableVoiceProcessing
        inputNode.removeTap(onBus: 0)
        // Pass `format: nil` so CoreAudio always uses the device's native bus format (e.g. 3-ch 48kHz on MacBook Air).
        inputNode.installTap(onBus: 0, bufferSize: 1600, format: nil) { [weak self, weak freshPlayer] buffer, _ in
            guard let self else { return }
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0 else { return }

            let nodePlaying = freshPlayer?.isPlaying ?? false
            let now = ProcessInfo.processInfo.systemUptime
            let wallNow = CFAbsoluteTimeGetCurrent()
            var healedIdleCallback: (@Sendable () -> Void)?

            self.lock.lock()
            if !nodePlaying && self.pendingPlaybackBuffers > 0 && (wallNow - self.lastPlaybackEnqueueAt) > 0.5 {
                self.pendingPlaybackBuffers = 0
                healedIdleCallback = self.onPlaybackIdle
            }
            let muted = self.inputMuted
            let isPlaying = self.pendingPlaybackBuffers > 0
            self.lock.unlock()

            healedIdleCallback?()

            let ratio = targetFormat.sampleRate / monoSourceFormat.sampleRate
            let approxOutSamples = max(Int((Double(frameCount) * ratio).rounded()), 160)
            let approxOutBytes = approxOutSamples * MemoryLayout<Int16>.size

            // In Push-to-Talk standby, transmit zero-filled 16kHz silence frames so realtime
            // servers (e.g. Doubao DialogAudioIdleTimeoutError 52000042) never drop idle streams.
            if muted {
                self.emitNormalizedLevelIfDue(0.0)
                onInputPCM16(Data(count: approxOutBytes))
                return
            }

            // Downmix arbitrary N-channel Float32 hardware input (1ch / 2ch / 3ch MacBook Air / etc.) to mono Float32.
            guard let srcChannels = buffer.floatChannelData,
                  let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoSourceFormat, frameCapacity: buffer.frameLength),
                  let monoDest = monoBuffer.floatChannelData?[0] else {
                return
            }
            monoBuffer.frameLength = buffer.frameLength
            let channelCount = max(Int(buffer.format.channelCount), 1)
            let invCh = 1.0 / Float(channelCount)
            var sumSq: Float = 0
            for i in 0..<frameCount {
                var sum: Float = 0
                for ch in 0..<channelCount {
                    sum += srcChannels[ch][i]
                }
                let sample = sum * invCh
                monoDest[i] = sample
                sumSq += sample * sample
            }

            let micRMS = sqrt(sumSq / Float(frameCount))

            if useSoftwareGate {
                self.lock.lock()
                let allow = self.echoGate.shouldTransmitInput(micRMS: micRMS, at: now, isOutputPlaying: isPlaying)
                self.lock.unlock()
                if !allow {
                    // Suppress speaker echo while keeping upstream 16kHz PCM heartbeat alive with silence.
                    onInputPCM16(Data(count: approxOutBytes))
                    return
                }
            }

            let frameCapacity = AVAudioFrameCount(max(Double(frameCount) * ratio + 16.0, 16.0))
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else {
                return
            }

            var convError: NSError?
            var consumed = false
            converter.convert(to: outBuffer, error: &convError) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return monoBuffer
            }

            if convError == nil, outBuffer.frameLength > 0, let channelData = outBuffer.int16ChannelData {
                let sampleCount = Int(outBuffer.frameLength)
                let byteCount = sampleCount * MemoryLayout<Int16>.size
                let data = Data(bytes: channelData[0], count: byteCount)
                let boosted = min(1.0, pow(micRMS * 4.5, 0.75))
                self.emitNormalizedLevelIfDue(boosted)
                onInputPCM16(data)
            }
        }

        freshEngine.prepare()
        try freshEngine.start()
        freshPlayer.play()
        started = true
        return (freshEngine, freshPlayer)
    }

    /// Schedules a 24kHz little-endian mono PCM16 chunk received from the realtime voice model for playback.
    public func enqueueOutputPCM24k(_ pcm16Data: Data) {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: playbackFormat,
            frameCapacity: AVAudioFrameCount(sampleCount)
        ),
        let floatChannel = buffer.floatChannelData?[0] else {
            return
        }

        buffer.frameLength = AVAudioFrameCount(sampleCount)
        var outRMS: Float = 0
        pcm16Data.withUnsafeBytes { rawBuffer in
            let int16Ptr = rawBuffer.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            var sumSq: Float = 0
            for i in 0..<sampleCount {
                let v = Float(Int16(littleEndian: int16Ptr[i])) * scale
                floatChannel[i] = v
                sumSq += v * v
            }
            outRMS = sqrt(sumSq / Float(max(sampleCount, 1)))
        }

        let now = ProcessInfo.processInfo.systemUptime
        let wallNow = CFAbsoluteTimeGetCurrent()
        emitNormalizedLevelIfDue(min(1.0, outRMS * 3.2))

        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        echoGate.observeOutputRMS(outRMS, at: now)
        pendingPlaybackBuffers += 1
        lastPlaybackEnqueueAt = wallNow
        let gen = playbackGeneration
        let activeEngine = engine
        let player = playerNode
        lock.unlock()

        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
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
        if activeEngine.isRunning && !player.isPlaying {
            player.play()
        }
    }

    public func stop() {
        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        isRunning = false
        playbackGeneration &+= 1
        pendingPlaybackBuffers = 0
        lastPlaybackEnqueueAt = 0
        echoGate.reset()
        let engineToStop = engine
        let playerToStop = playerNode
        let obsToRemove = configChangeObserver
        configChangeObserver = nil
        lock.unlock()

        if let obsToRemove {
            NotificationCenter.default.removeObserver(obsToRemove)
        }
        Self.teardownEngineUnlocked(engine: engineToStop, player: playerToStop)
    }

    /// Immediately flushes queued AI speech buffers on voice barge-in, worker steering, or emergency stop.
    /// Never holds `self.lock` across `playerNode.stop()` so CoreAudio completion callbacks cannot deadlock.
    public func flushPlayback() {
        lock.lock()
        playbackGeneration &+= 1
        pendingPlaybackBuffers = 0
        lastPlaybackEnqueueAt = 0
        let running = isRunning
        let player = playerNode
        lock.unlock()

        if running {
            player.stop()
        }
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
