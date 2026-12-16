import Foundation
import SkyCore

public enum TraceEventKind: String, Codable, Sendable {
    case sessionStarted
    case sessionEnded
    case transcript
    case screenCaptured
    case axCaptured
    case safetyDecision
    case actionExecuted
    case annotationShown
    case workerStep
    case emergencyStop
    case humanTakeover
    case error
}

public struct TraceEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var sessionID: String
    public var timestamp: Date
    public var kind: TraceEventKind
    public var latencyMs: Int?
    public var summary: String
    public var payloadJSON: String?
    public var snapshotFileName: String?

    public init(
        id: String = UUID().uuidString,
        sessionID: String,
        timestamp: Date = Date(),
        kind: TraceEventKind,
        latencyMs: Int? = nil,
        summary: String,
        payloadJSON: String? = nil,
        snapshotFileName: String? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.timestamp = timestamp
        self.kind = kind
        self.latencyMs = latencyMs
        self.summary = summary
        self.payloadJSON = payloadJSON
        self.snapshotFileName = snapshotFileName
    }
}

public struct TraceSessionSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String { sessionID }
    public var sessionID: String
    public var directoryURL: URL
    public var eventCount: Int
    public var startedAt: Date?
    public var lastEventAt: Date?

    public init(
        sessionID: String,
        directoryURL: URL,
        eventCount: Int,
        startedAt: Date?,
        lastEventAt: Date?
    ) {
        self.sessionID = sessionID
        self.directoryURL = directoryURL
        self.eventCount = eventCount
        self.startedAt = startedAt
        self.lastEventAt = lastEventAt
    }
}

/// Persists structured JSONL session traces and optional redacted AX / JPEG frame snapshots locally
/// for step-by-step replay inspection and offline model evaluation (`SkyEvalCLI`).
public actor TraceRecorder {
    public nonisolated let sessionID: String
    public nonisolated let sessionDirectory: URL
    private let eventsFileURL: URL
    private var snapshotCounter: Int = 0
    private let encoder: JSONEncoder

    public init(baseDirectory: URL, sessionID: String = TraceRecorder.makeSessionID()) throws {
        self.sessionID = sessionID
        self.sessionDirectory = baseDirectory.appendingPathComponent(sessionID, isDirectory: true)
        self.eventsFileURL = sessionDirectory.appendingPathComponent("events.jsonl")

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc

        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: eventsFileURL.path) {
            FileManager.default.createFile(atPath: eventsFileURL.path, contents: nil)
        }
    }

    public static func makeSessionID() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime]
        let stamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        return "session-\(stamp)-\(UUID().uuidString.prefix(6).lowercased())"
    }

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport.appendingPathComponent("SkyHarness/Traces", isDirectory: true)
    }

    @discardableResult
    public func record(
        kind: TraceEventKind,
        summary: String,
        latencyMs: Int? = nil,
        payloadJSON: String? = nil,
        snapshotFileName: String? = nil
    ) throws -> TraceEvent {
        let event = TraceEvent(
            sessionID: sessionID,
            kind: kind,
            latencyMs: latencyMs,
            summary: summary,
            payloadJSON: payloadJSON,
            snapshotFileName: snapshotFileName
        )
        let data = try encoder.encode(event)
        var line = data
        line.append(0x0A) // '\n'

        let handle = try FileHandle(forWritingTo: eventsFileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        return event
    }

    public func saveFrameSnapshot(_ jpegData: Data) throws -> String {
        snapshotCounter += 1
        let fileName = String(format: "frame-%04d.jpg", snapshotCounter)
        let target = sessionDirectory.appendingPathComponent(fileName)
        try jpegData.write(to: target, options: .atomic)
        return fileName
    }

    public func saveAXSnapshot(_ snapshot: AXWindowSnapshot) throws -> String {
        snapshotCounter += 1
        let fileName = String(format: "ax-%04d.json", snapshotCounter)
        let target = sessionDirectory.appendingPathComponent(fileName)
        let pretty = JSONEncoder()
        pretty.dateEncodingStrategy = .iso8601
        pretty.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try pretty.encode(snapshot)
        try data.write(to: target, options: .atomic)
        return fileName
    }
}

public enum TraceLoader {
    public static func loadEvents(from sessionDirectory: URL) throws -> [TraceEvent] {
        let eventsURL = sessionDirectory.appendingPathComponent("events.jsonl")
        let content = try String(contentsOf: eventsURL, encoding: .utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return try content
            .split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { line in
                try decoder.decode(TraceEvent.self, from: Data(line.utf8))
            }
    }

    public static func listSessions(in baseDirectory: URL) -> [TraceSessionSummary] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls.compactMap { url in
            let eventsURL = url.appendingPathComponent("events.jsonl")
            guard FileManager.default.fileExists(atPath: eventsURL.path),
                  let events = try? loadEvents(from: url) else {
                return nil
            }
            return TraceSessionSummary(
                sessionID: url.lastPathComponent,
                directoryURL: url,
                eventCount: events.count,
                startedAt: events.first?.timestamp,
                lastEventAt: events.last?.timestamp
            )
        }
        .sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
    }
}
