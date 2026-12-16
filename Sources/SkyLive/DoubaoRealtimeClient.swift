import Foundation
import SkyCore
import zlib

public enum DoubaoRealtimeError: Error, LocalizedError, Sendable {
    case missingAppID
    case missingAccessToken
    case invalidEndpointURL(String)
    case handshakeFailed(String)
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .missingAppID:
            return "缺少火山语音 App ID。请在「模型与设置 → 实时语音」填写火山语音 App ID。"
        case .missingAccessToken:
            return "缺少豆包实时语音 Token（VOLC_SPEECH_ACCESS_KEY）。请在「模型与设置 → API 密钥」保存或配置环境变量。"
        case .invalidEndpointURL(let raw):
            return "无效的豆包实时语音 WebSocket 地址: \(raw)"
        case .handshakeFailed(let detail):
            return "豆包实时语音握手失败: \(detail)"
        case .notConnected:
            return "豆包实时语音尚未连接。"
        }
    }
}

/// Event codes defined by Volcengine OpenSpeech v3 Realtime Dialogue binary protocol
/// (`wss://openspeech.bytedance.com/api/v3/realtime/dialogue`).
public enum DoubaoEventCode: Int32, Sendable {
    // Client -> Server
    case startConnection = 1
    case finishConnection = 2
    case startSession = 100
    case finishSession = 102
    case taskRequest = 200
    case sayHello = 300
    case chatTTSText = 500
    case chatTextQuery = 501

    // Server -> Client
    case connectionStarted = 50
    case connectionFailed = 51
    case connectionFinished = 52
    case sessionStarted = 150
    case sessionFinished = 152
    case sessionFailed = 153
    case ttsSentenceStart = 350
    case ttsSentenceEnd = 351
    case ttsResponse = 352
    case ttsEnded = 359
    case asrInfo = 450
    case asrResponse = 451
    case asrEnded = 459
    case chatResponse = 550
    case chatEnded = 559
}

public struct DoubaoDecodedFrame: Sendable, Equatable {
    public var messageType: UInt8
    public var eventCode: Int32?
    public var sessionOrConnectID: String?
    public var errorCode: UInt32?
    public var payload: Data

    public init(
        messageType: UInt8,
        eventCode: Int32? = nil,
        sessionOrConnectID: String? = nil,
        errorCode: UInt32? = nil,
        payload: Data = Data()
    ) {
        self.messageType = messageType
        self.eventCode = eventCode
        self.sessionOrConnectID = sessionOrConnectID
        self.errorCode = errorCode
        self.payload = payload
    }
}

/// Pure, unit-testable ByteDance OpenSpeech v3 Binary Framing Protocol codec.
public enum DoubaoBinaryProtocol {
    public static let protocolVersion: UInt8 = 0x1
    public static let headerSizeWords: UInt8 = 0x1
    public static let msgTypeClientFull: UInt8 = 0x1
    public static let msgTypeClientAudio: UInt8 = 0x2
    public static let msgTypeServerFull: UInt8 = 0x9
    public static let msgTypeServerAudio: UInt8 = 0xB
    public static let msgTypeServerError: UInt8 = 0xF

    public static let flagWithEvent: UInt8 = 0x4
    public static let serializationNone: UInt8 = 0x0
    public static let serializationJSON: UInt8 = 0x1
    public static let compressionNone: UInt8 = 0x0
    public static let compressionGzip: UInt8 = 0x1

    public static let defaultResourceID = "volc.speech.dialog"
    public static let defaultAppKey = "PlgvMymc7f3tQnJ6"

    public static func buildHeader(
        messageType: UInt8,
        flags: UInt8 = flagWithEvent,
        serialization: UInt8 = serializationJSON,
        compression: UInt8 = compressionNone
    ) -> Data {
        let b0 = (protocolVersion << 4) | (headerSizeWords & 0x0F)
        let b1 = (messageType << 4) | (flags & 0x0F)
        let b2 = (serialization << 4) | (compression & 0x0F)
        let b3: UInt8 = 0x00
        return Data([b0, b1, b2, b3])
    }

    public static func encodeClientFullRequest(
        event: DoubaoEventCode,
        sessionID: String? = nil,
        payloadData: Data = Data("{}".utf8)
    ) -> Data {
        var frame = buildHeader(
            messageType: msgTypeClientFull,
            flags: flagWithEvent,
            serialization: serializationJSON,
            compression: compressionNone
        )
        appendBigEndian(event.rawValue, to: &frame)
        if let sessionID, !sessionID.isEmpty,
           event != .startConnection && event != .finishConnection {
            let idBytes = Data(sessionID.utf8)
            appendBigEndian(UInt32(idBytes.count), to: &frame)
            frame.append(idBytes)
        }
        appendBigEndian(UInt32(payloadData.count), to: &frame)
        frame.append(payloadData)
        return frame
    }

    public static func encodeClientAudioRequest(
        sessionID: String,
        pcm16Data: Data,
        event: DoubaoEventCode = .taskRequest
    ) -> Data {
        var frame = buildHeader(
            messageType: msgTypeClientAudio,
            flags: flagWithEvent,
            serialization: serializationNone,
            compression: compressionNone
        )
        appendBigEndian(event.rawValue, to: &frame)
        let idBytes = Data(sessionID.utf8)
        appendBigEndian(UInt32(idBytes.count), to: &frame)
        frame.append(idBytes)
        appendBigEndian(UInt32(pcm16Data.count), to: &frame)
        frame.append(pcm16Data)
        return frame
    }

    public static func decodeServerFrame(_ data: Data) -> DoubaoDecodedFrame? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data)
        let headerSize = max(4, Int(bytes[0] & 0x0F) * 4)
        guard bytes.count >= headerSize else { return nil }

        let msgType = bytes[1] >> 4
        let flags = bytes[1] & 0x0F
        let compression = bytes[2] & 0x0F

        var offset = headerSize

        if msgType == msgTypeServerError {
            guard offset + 8 <= bytes.count else { return nil }
            let errCode = readUInt32BE(bytes, at: offset)
            offset += 4
            let payloadLen = Int(readUInt32BE(bytes, at: offset))
            offset += 4
            let end = min(bytes.count, offset + payloadLen)
            var payload = Data(bytes[offset..<end])
            if compression == compressionGzip, let unzipped = gunzip(payload) {
                payload = unzipped
            }
            return DoubaoDecodedFrame(messageType: msgType, errorCode: errCode, payload: payload)
        }

        var eventCode: Int32?
        if (flags & flagWithEvent) != 0 {
            guard offset + 4 <= bytes.count else { return nil }
            eventCode = Int32(bitPattern: readUInt32BE(bytes, at: offset))
            offset += 4
        }

        var idString: String?
        var payload = Data()

        if offset + 4 <= bytes.count {
            let firstLen = Int(readUInt32BE(bytes, at: offset))
            let afterFirst = offset + 4 + firstLen
            // Check whether [idLen][id][payloadLen][payload] layout matches exact remaining length.
            if afterFirst + 4 <= bytes.count {
                let secondLen = Int(readUInt32BE(bytes, at: afterFirst))
                if afterFirst + 4 + secondLen <= bytes.count {
                    idString = String(bytes: bytes[(offset + 4)..<afterFirst], encoding: .utf8)
                    let payloadStart = afterFirst + 4
                    payload = Data(bytes[payloadStart..<(payloadStart + secondLen)])
                } else {
                    let end = min(bytes.count, afterFirst)
                    payload = Data(bytes[(offset + 4)..<end])
                }
            } else {
                let end = min(bytes.count, afterFirst)
                payload = Data(bytes[(offset + 4)..<end])
            }
        }

        if compression == compressionGzip, !payload.isEmpty, let unzipped = gunzip(payload) {
            payload = unzipped
        }

        return DoubaoDecodedFrame(
            messageType: msgType,
            eventCode: eventCode,
            sessionOrConnectID: idString,
            errorCode: nil,
            payload: payload
        )
    }

    public static func gzip(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        var output = Data(count: max(64, data.count + 64))
        let result: Int32 = data.withUnsafeBytes { rawIn in
            guard let inPtr = rawIn.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: inPtr)
            stream.avail_in = uInt(data.count)
            var status: Int32 = Z_OK
            while status == Z_OK {
                if Int(stream.total_out) >= output.count {
                    output.count += max(1024, data.count)
                }
                let totalOut = Int(stream.total_out)
                let availOut = output.count - totalOut
                output.withUnsafeMutableBytes { rawOut in
                    guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else { return }
                    stream.next_out = outPtr.advanced(by: totalOut)
                    stream.avail_out = uInt(availOut)
                    status = deflate(&stream, Z_FINISH)
                }
            }
            return status
        }
        guard result == Z_STREAM_END else { return nil }
        output.count = Int(stream.total_out)
        return output
    }

    public static func gunzip(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            15 + 32,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data(count: max(256, data.count * 2))
        let result: Int32 = data.withUnsafeBytes { rawIn in
            guard let inPtr = rawIn.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: inPtr)
            stream.avail_in = uInt(data.count)
            var status: Int32 = Z_OK
            while status == Z_OK {
                if Int(stream.total_out) >= output.count {
                    output.count += max(4096, data.count)
                }
                let totalOut = Int(stream.total_out)
                let availOut = output.count - totalOut
                output.withUnsafeMutableBytes { rawOut in
                    guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else { return }
                    stream.next_out = outPtr.advanced(by: totalOut)
                    stream.avail_out = uInt(availOut)
                    status = inflate(&stream, Z_NO_FLUSH)
                }
            }
            return status
        }
        guard result == Z_STREAM_END || result == Z_OK else { return nil }
        output.count = Int(stream.total_out)
        return output
    }

    private static func appendBigEndian(_ value: Int32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }
}

/// Front-end `RealtimeSessionProvider` backed by ByteDance Volcengine Doubao End-to-End
/// Realtime Voice Dialogue API (`wss://openspeech.bytedance.com/api/v3/realtime/dialogue`).
/// Supports 16kHz PCM16 voice upload, 24kHz PCM16 speech output, instant barge-in (`ASRInfo`),
/// live Chinese ASR/Chat transcripts, and automatic reconnection with exponential backoff.
public actor DoubaoRealtimeClient: RealtimeSessionProvider {
    public nonisolated let providerKind: ProviderKind = .doubao
    public nonisolated let supportsNativeVision: Bool = false
    public nonisolated let events: AsyncStream<RealtimeSessionEvent>

    private let endpoint: ProviderEndpointConfig
    private let credentialStore: CredentialStore
    private let backoffPolicy: ReconnectBackoffPolicy
    private let continuation: AsyncStream<RealtimeSessionEvent>.Continuation

    private var urlSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var activeSystemInstruction: String = ""
    private var activeAppID: String = ""
    private var activeAccessToken: String = ""
    private var sessionID: String = UUID().uuidString
    private var isSessionReady = false
    private var userInitiatedDisconnect = false
    private var consecutiveReconnects = 0
    private var latestASRUtterance: String = ""
    private var asrEmittedFinalForTurn: Bool = false
    private var lastDirectTTSText: String = ""
    private var directTTSSentAt: CFAbsoluteTime = 0
    private var directTTSPlaybackStarted: Bool = false

    public init(
        endpoint: ProviderEndpointConfig = ProviderEndpointConfig(
            kind: .doubao,
            baseURL: ProviderEndpointConfig.defaultDoubaoRealtimeURL,
            model: "volc.speech.dialog",
            appID: nil,
            speaker: ProviderEndpointConfig.defaultDoubaoSpeaker
        ),
        credentialStore: CredentialStore = KeychainCredentialStore(),
        backoffPolicy: ReconnectBackoffPolicy = ReconnectBackoffPolicy()
    ) {
        self.endpoint = endpoint
        self.credentialStore = credentialStore
        self.backoffPolicy = backoffPolicy
        var captured: AsyncStream<RealtimeSessionEvent>.Continuation!
        self.events = AsyncStream { continuation in
            captured = continuation
        }
        self.continuation = captured
    }

    public func currentConsecutiveReconnects() -> Int {
        consecutiveReconnects
    }

    public func currentLastDirectTTSText() -> String {
        lastDirectTTSText
    }

    public func simulateReconnectAttemptCount(_ count: Int) {
        consecutiveReconnects = max(0, count)
    }

    public func recordDirectTTSText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        lastDirectTTSText = trimmed
        directTTSSentAt = CFAbsoluteTimeGetCurrent()
        directTTSPlaybackStarted = false
    }

    @discardableResult
    public func ingestServerFrame(_ frame: DoubaoDecodedFrame) -> String? {
        handleDecodedFrame(frame)
    }

    public func connect(systemInstruction: String) async throws {
        let appID = (endpoint.appID ?? ProcessInfo.processInfo.environment["VOLC_SPEECH_APP_ID"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token = credentialStore.secret(
            forAccount: CredentialAccount.doubaoSpeechAccessToken,
            envVar: CredentialAccount.doubaoSpeechEnvVar
        ), !token.isEmpty else {
            throw DoubaoRealtimeError.missingAccessToken
        }

        receiveTask?.cancel()
        receiveTask = nil
        closeSocketOnly(cancelCode: .goingAway)

        self.activeSystemInstruction = systemInstruction
        self.activeAppID = appID
        self.activeAccessToken = token
        self.userInitiatedDisconnect = false
        self.consecutiveReconnects = 0
        _ = try await openSocketAndHandshake(spawnReceiveTask: true)
    }

    public func disconnect() async {
        userInitiatedDisconnect = true
        isSessionReady = false
        if let ws = webSocketTask {
            let finishSession = DoubaoBinaryProtocol.encodeClientFullRequest(
                event: .finishSession,
                sessionID: sessionID
            )
            let finishConn = DoubaoBinaryProtocol.encodeClientFullRequest(event: .finishConnection)
            try? await ws.send(.data(finishSession))
            try? await ws.send(.data(finishConn))
        }
        receiveTask?.cancel()
        receiveTask = nil
        closeSocketOnly(cancelCode: .normalClosure)
        continuation.yield(.disconnected(reason: "Client disconnected"))
    }

    /// Tears down only the current WebSocket, ping timer, and backing `URLSession` without
    /// cancelling `receiveTask`, so reconnects triggered inside `receiveLoop` never self-cancel.
    private func closeSocketOnly(cancelCode: URLSessionWebSocketTask.CloseCode = .goingAway) {
        isSessionReady = false
        pingTask?.cancel()
        pingTask = nil
        webSocketTask?.cancel(with: cancelCode, reason: nil)
        webSocketTask = nil
        urlSession?.finishTasksAndInvalidate()
        urlSession = nil
        lastDirectTTSText = ""
        directTTSPlaybackStarted = false
    }

    public func sendAudioPCM(_ pcm16Data: Data) async throws {
        guard let ws = webSocketTask, isSessionReady, !pcm16Data.isEmpty else { return }
        let frame = DoubaoBinaryProtocol.encodeClientAudioRequest(
            sessionID: sessionID,
            pcm16Data: pcm16Data
        )
        try await ws.send(.data(frame))
    }

    public func sendVideoFrameJPEG(_ jpegData: Data) async throws {
        // Doubao Realtime Dialogue is audio-native; screen vision is routed via Doubao Ark Vision Worker.
    }

    public func sendTextTurn(_ text: String) async throws {
        guard let ws = webSocketTask, isSessionReady else { return }
        let payload = try JSONSerialization.data(withJSONObject: ["content": text])
        let frame = DoubaoBinaryProtocol.encodeClientFullRequest(
            event: .chatTextQuery,
            sessionID: sessionID,
            payloadData: payload
        )
        try await ws.send(.data(frame))
    }

    /// Synthesizes an exact assistant response via Volcengine `ChatTTSText (500)` without triggering
    /// a redundant LLM guess, used after Vision Worker screen inspection or desktop execution.
    public func speakAssistantText(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ws = webSocketTask, isSessionReady, !trimmed.isEmpty else { return }
        recordDirectTTSText(trimmed)
        let startPayload = try JSONSerialization.data(withJSONObject: [
            "start": true,
            "end": false,
            "content": trimmed,
        ])
        let endPayload = try JSONSerialization.data(withJSONObject: [
            "start": false,
            "end": true,
            "content": "",
        ])
        let startFrame = DoubaoBinaryProtocol.encodeClientFullRequest(
            event: .chatTTSText,
            sessionID: sessionID,
            payloadData: startPayload
        )
        let endFrame = DoubaoBinaryProtocol.encodeClientFullRequest(
            event: .chatTTSText,
            sessionID: sessionID,
            payloadData: endPayload
        )
        try await ws.send(.data(startFrame))
        try await ws.send(.data(endFrame))
        continuation.yield(.outputTranscript(trimmed, isFinal: true))
    }

    public func updateSystemContext(_ instruction: String) async {
        self.activeSystemInstruction = instruction
    }

    public func sendToolResponse(_ response: RealtimeToolResponse) async throws {
        // Tool execution updates are relayed via `sendTextTurn`.
    }

    // MARK: - Handshake & Receive Loop

    @discardableResult
    private func openSocketAndHandshake(spawnReceiveTask: Bool) async throws -> URLSessionWebSocketTask {
        closeSocketOnly(cancelCode: .goingAway)
        sessionID = UUID().uuidString
        latestASRUtterance = ""
        asrEmittedFinalForTurn = false

        let rawURL = (endpoint.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProviderEndpointConfig.defaultDoubaoRealtimeURL
        guard let url = URL(string: rawURL) else {
            throw DoubaoRealtimeError.invalidEndpointURL(rawURL)
        }

        let resourceID = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? DoubaoBinaryProtocol.defaultResourceID
            : (endpoint.model.contains("volc.") ? endpoint.model : DoubaoBinaryProtocol.defaultResourceID)

        // Support both Volcengine legacy Access Token (`X-Api-Access-Key` + `X-Api-App-ID`)
        // and the new 2025/2026 Speech Console unified API Key (`x-api-key`).
        var headerStrategies: [[String: String]] = []
        if !activeAppID.isEmpty {
            headerStrategies.append([
                "X-Api-App-ID": activeAppID,
                "X-Api-Access-Key": activeAccessToken,
                "X-Api-Resource-Id": resourceID,
                "X-Api-App-Key": DoubaoBinaryProtocol.defaultAppKey,
            ])
            headerStrategies.append([
                "X-Api-App-ID": activeAppID,
                "x-api-key": activeAccessToken,
                "X-Api-Resource-Id": resourceID,
                "X-Api-App-Key": DoubaoBinaryProtocol.defaultAppKey,
            ])
        }
        headerStrategies.append([
            "x-api-key": activeAccessToken,
            "X-Api-Resource-Id": resourceID,
            "X-Api-App-Key": DoubaoBinaryProtocol.defaultAppKey,
        ])
        headerStrategies.append([
            "x-api-key": activeAccessToken,
            "X-Api-Resource-Id": resourceID,
        ])

        var connectedSession: URLSession?
        var connectedTask: URLSessionWebSocketTask?
        var lastError: Error?

        for (strategyIdx, baseHeaders) in headerStrategies.enumerated() {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15.0
            for (k, v) in baseHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
            request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Connect-Id")

            let session = URLSession(configuration: .default)
            let task = session.webSocketTask(with: request)
            self.urlSession = session
            self.webSocketTask = task
            task.resume()

            // Step 1: StartConnection (event=1) -> expect ConnectionStarted (event=50)
            let startConnFrame = DoubaoBinaryProtocol.encodeClientFullRequest(event: .startConnection)
            do {
                try await task.send(.data(startConnFrame))
                let connReply = try await receiveBinaryData(from: task)
                guard let connFrame = DoubaoBinaryProtocol.decodeServerFrame(connReply) else {
                    throw DoubaoRealtimeError.handshakeFailed("无法解析 StartConnection 响应帧。")
                }
                if connFrame.messageType == DoubaoBinaryProtocol.msgTypeServerError
                    || connFrame.eventCode == DoubaoEventCode.connectionFailed.rawValue {
                    let detail = String(data: connFrame.payload, encoding: .utf8) ?? "code=\(connFrame.errorCode ?? 0)"
                    throw DoubaoRealtimeError.handshakeFailed(detail)
                }
                connectedSession = session
                connectedTask = task
                break
            } catch {
                task.cancel(with: .goingAway, reason: nil)
                session.finishTasksAndInvalidate()
                if self.webSocketTask === task { self.webSocketTask = nil }
                if self.urlSession === session { self.urlSession = nil }
                if let http = task.response as? HTTPURLResponse {
                    let apiStatus = http.value(forHTTPHeaderField: "X-Api-Status-Code") ?? ""
                    let apiMsg = http.value(forHTTPHeaderField: "X-Api-Message") ?? ""
                    let logID = http.value(forHTTPHeaderField: "X-Tt-Logid") ?? ""
                    var detailParts: [String] = ["HTTP \(http.statusCode)"]
                    if !apiStatus.isEmpty { detailParts.append("code=\(apiStatus)") }
                    if !apiMsg.isEmpty { detailParts.append(apiMsg) }
                    if !logID.isEmpty { detailParts.append("logid=\(logID)") }
                    lastError = DoubaoRealtimeError.handshakeFailed(detailParts.joined(separator: " | "))
                    if (http.statusCode == 401 || http.statusCode == 403) && strategyIdx + 1 < headerStrategies.count {
                        continue
                    }
                    throw lastError!
                }
                lastError = DoubaoRealtimeError.handshakeFailed(error.localizedDescription)
                throw lastError!
            }
        }

        guard let task = connectedTask, let session = connectedSession else {
            throw lastError ?? DoubaoRealtimeError.handshakeFailed("无法连接豆包实时语音服务端。")
        }

        // Step 2: StartSession (event=100) -> expect SessionStarted (event=150)
        do {
            let startSessionPayload = try buildStartSessionPayload(systemInstruction: activeSystemInstruction)
            let startSessionFrame = DoubaoBinaryProtocol.encodeClientFullRequest(
                event: .startSession,
                sessionID: sessionID,
                payloadData: startSessionPayload
            )
            try await task.send(.data(startSessionFrame))
            let sessReply = try await receiveBinaryData(from: task)
            guard let sessFrame = DoubaoBinaryProtocol.decodeServerFrame(sessReply) else {
                throw DoubaoRealtimeError.handshakeFailed("无法解析 StartSession 响应帧。")
            }
            if sessFrame.messageType == DoubaoBinaryProtocol.msgTypeServerError
                || sessFrame.eventCode == DoubaoEventCode.sessionFailed.rawValue {
                let detail = String(data: sessFrame.payload, encoding: .utf8) ?? "code=\(sessFrame.errorCode ?? 0)"
                throw DoubaoRealtimeError.handshakeFailed(detail)
            }
        } catch {
            task.cancel(with: .goingAway, reason: nil)
            session.finishTasksAndInvalidate()
            if self.webSocketTask === task { self.webSocketTask = nil }
            if self.urlSession === session { self.urlSession = nil }
            throw error
        }

        isSessionReady = true
        continuation.yield(.connected)
        pingTask = Task { [weak task] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let task else { break }
                task.sendPing { _ in }
            }
        }
        if spawnReceiveTask {
            receiveTask = Task { [weak self] in
                await self?.receiveLoop(initialTask: task)
            }
        }
        return task
    }

    private func receiveBinaryData(from task: URLSessionWebSocketTask) async throws -> Data {
        let msg = try await task.receive()
        switch msg {
        case .data(let d): return d
        case .string(let s): return Data(s.utf8)
        @unknown default: return Data()
        }
    }

    private func receiveLoop(initialTask: URLSessionWebSocketTask) async {
        var currentTask = initialTask
        while !Task.isCancelled && !userInitiatedDisconnect {
            do {
                let raw = try await receiveBinaryData(from: currentTask)
                guard let frame = DoubaoBinaryProtocol.decodeServerFrame(raw) else { continue }
                if let reconnectReason = handleDecodedFrame(frame) {
                    guard !Task.isCancelled && !userInitiatedDisconnect,
                          let newTask = await attemptReconnect(reason: reconnectReason) else {
                        return
                    }
                    currentTask = newTask
                }
            } catch {
                if Task.isCancelled || userInitiatedDisconnect { return }
                let msg = error.localizedDescription
                if ReconnectBackoffPolicy.isNonRetryableError(msg) {
                    closeSocketOnly(cancelCode: .goingAway)
                    continuation.yield(.error("豆包语音鉴权失败: \(msg)"))
                    continuation.yield(.disconnected(reason: msg))
                    return
                }
                guard let newTask = await attemptReconnect(reason: msg) else {
                    return
                }
                currentTask = newTask
            }
        }
    }

    /// Returns a non-nil reason string when the server terminated the active dialog session
    /// (e.g. `52000042 DialogAudioIdleTimeoutError` or `sessionFailed`), triggering seamless recovery.
    private func handleDecodedFrame(_ frame: DoubaoDecodedFrame) -> String? {
        if frame.messageType == DoubaoBinaryProtocol.msgTypeServerError {
            let detail = String(data: frame.payload, encoding: .utf8) ?? "errorCode=\(frame.errorCode ?? 0)"
            if ReconnectBackoffPolicy.isNonRetryableError(detail) {
                continuation.yield(.error("豆包语音鉴权错误: \(detail)"))
                return nil
            }
            return "Server session reset (\(detail))"
        }

        let event = frame.eventCode.flatMap(DoubaoEventCode.init(rawValue:))

        if frame.messageType == DoubaoBinaryProtocol.msgTypeServerAudio || event == .ttsResponse {
            if !frame.payload.isEmpty {
                consecutiveReconnects = 0
                continuation.yield(.audioOutputPCM(frame.payload))
            }
            return nil
        }

        guard let event else { return nil }

        switch event {
        case .asrInfo:
            consecutiveReconnects = 0
            latestASRUtterance = ""
            asrEmittedFinalForTurn = false
            lastDirectTTSText = ""
            directTTSPlaybackStarted = false
            continuation.yield(.interrupted)

        case .asrResponse:
            consecutiveReconnects = 0
            if let root = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
               let results = root["results"] as? [[String: Any]],
               let first = results.first,
               let text = first["text"] as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let isInterim = (first["is_interim"] as? Bool) ?? true
                if !trimmed.isEmpty {
                    latestASRUtterance = trimmed
                }
                if !isInterim, !latestASRUtterance.isEmpty {
                    asrEmittedFinalForTurn = true
                    continuation.yield(.inputTranscript(latestASRUtterance, isFinal: true))
                    latestASRUtterance = ""
                }
            }

        case .asrEnded:
            if !asrEmittedFinalForTurn, !latestASRUtterance.isEmpty {
                continuation.yield(.inputTranscript(latestASRUtterance, isFinal: true))
            }
            latestASRUtterance = ""
            asrEmittedFinalForTurn = false

        case .ttsSentenceStart:
            if !lastDirectTTSText.isEmpty {
                if let root = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any] {
                    let ttsType = root["tts_type"] as? String
                    let sentenceText = (root["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if ttsType == "chat_tts_text"
                        || (!sentenceText.isEmpty && (lastDirectTTSText.contains(sentenceText) || sentenceText.contains(lastDirectTTSText))) {
                        directTTSPlaybackStarted = true
                    } else if sentenceText.isEmpty && (CFAbsoluteTimeGetCurrent() - directTTSSentAt) >= 0.05 {
                        directTTSPlaybackStarted = true
                    }
                } else if (CFAbsoluteTimeGetCurrent() - directTTSSentAt) >= 0.05 {
                    directTTSPlaybackStarted = true
                }
            }

        case .chatResponse:
            consecutiveReconnects = 0
            if let root = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
               let content = root["content"] as? String, !content.isEmpty {
                if !lastDirectTTSText.isEmpty
                    && (lastDirectTTSText.contains(content) || content.contains(lastDirectTTSText)) {
                    break
                }
                continuation.yield(.outputTranscript(content, isFinal: false))
            }

        case .chatEnded:
            // Never clear `lastDirectTTSText` on `.chatEnded`: `ChatTTSText (500)` ends on its own
            // `.ttsEnded (359)`, whereas a prior LLM turn's trailing `.chatEnded` often arrives
            // right after `speakAssistantText(...)` was sent.
            if lastDirectTTSText.isEmpty || directTTSPlaybackStarted {
                continuation.yield(.turnCompleted)
            }

        case .ttsEnded:
            let elapsed = CFAbsoluteTimeGetCurrent() - directTTSSentAt
            if !lastDirectTTSText.isEmpty && !directTTSPlaybackStarted && elapsed <= 2.5 {
                // Ignore trailing `.ttsEnded` from a superseded prior turn before our direct TTS started.
                break
            }
            lastDirectTTSText = ""
            directTTSPlaybackStarted = false
            continuation.yield(.turnCompleted)

        case .sessionFailed, .connectionFailed, .sessionFinished, .connectionFinished:
            if !userInitiatedDisconnect {
                let detail = String(data: frame.payload, encoding: .utf8) ?? "\(event)"
                return "Session closed (\(detail))"
            }

        default:
            break
        }
        return nil
    }

    private func attemptReconnect(reason: String) async -> URLSessionWebSocketTask? {
        guard !userInitiatedDisconnect else { return nil }
        closeSocketOnly(cancelCode: .goingAway)

        while !Task.isCancelled && !userInitiatedDisconnect {
            consecutiveReconnects += 1
            guard let delay = backoffPolicy.delay(forAttempt: consecutiveReconnects) else {
                continuation.yield(.error("豆包语音重连失败（已达上限）: \(reason)"))
                continuation.yield(.disconnected(reason: reason))
                return nil
            }
            continuation.yield(.reconnecting(attempt: consecutiveReconnects, delaySeconds: delay))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled && !userInitiatedDisconnect else { return nil }
            do {
                return try await openSocketAndHandshake(spawnReceiveTask: false)
            } catch {
                let msg = error.localizedDescription
                if ReconnectBackoffPolicy.isNonRetryableError(msg) {
                    closeSocketOnly(cancelCode: .goingAway)
                    continuation.yield(.error("豆包语音鉴权失败: \(msg)"))
                    continuation.yield(.disconnected(reason: msg))
                    return nil
                }
            }
        }
        return nil
    }

    public nonisolated func buildStartSessionPayload(systemInstruction: String) throws -> Data {
        let speakerName = (endpoint.speaker?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProviderEndpointConfig.defaultDoubaoSpeaker
        let roleWithScreenGuard = """
        \(systemInstruction)
        【重要规则】你已接入 SkyHarness 实时屏幕感知与豆包视觉操作引擎，绝对禁止对用户说“我看不到你的屏幕”或“我是纯语音助手”。如果系统注入了当前桌面窗口摘要，可直接据此自然回答桌面概况。
        """
        let payload: [String: Any] = [
            "asr": [
                "extra": [
                    "end_smooth_window_ms": 1200,
                ],
            ],
            "tts": [
                "speaker": speakerName,
                "audio_config": [
                    "channel": 1,
                    "format": "pcm_s16le",
                    "sample_rate": 24_000,
                ],
            ],
            "dialog": [
                "bot_name": "SkyHarness",
                "system_role": roleWithScreenGuard,
                "speaking_style": "语气自然简洁，像专业桌面助手一样直接回应。",
                "extra": [
                    "strict_audit": false,
                    "input_mod": "audio",
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }
}

/// Factory returning the active `RealtimeSessionProvider` (Gemini Live or Doubao Realtime Voice).
public enum RealtimeSessionFactory {
    public static func makeProvider(
        config: ProviderEndpointConfig,
        credentialStore: CredentialStore = KeychainCredentialStore()
    ) -> any RealtimeSessionProvider {
        switch config.kind {
        case .doubao:
            return DoubaoRealtimeClient(endpoint: config, credentialStore: credentialStore)
        default:
            return GeminiLiveClient(endpoint: config, credentialStore: credentialStore)
        }
    }
}
