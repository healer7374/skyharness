import Foundation
import SkyCore

public enum DispatchedLiveCommand: Sendable, Equatable {
    case controlAction(ControlAction)
    case dispatchTask(goal: String)
    case steerTask(instruction: String)
    case cancelTask
    case confirmPendingAction(approved: Bool)
}

public enum ToolDispatchError: Error, LocalizedError, Sendable {
    case unknownTool(String)
    case invalidArguments(String)

    public var errorDescription: String? {
        switch self {
        case .unknownTool(let name):
            return "Unknown live tool '\(name)'."
        case .invalidArguments(let detail):
            return "Invalid live tool arguments: \(detail)"
        }
    }
}

/// Converts JSON function calls from `RealtimeSessionProvider` into typed Fast/Slow commands.
public enum FastPathToolDispatcher {
    public static func parse(_ toolCall: RealtimeToolCall) throws -> DispatchedLiveCommand {
        let rawData = Data(toolCall.argumentsJSON.utf8)
        let args = (try? JSONSerialization.jsonObject(with: rawData) as? [String: Any]) ?? [:]

        switch toolCall.name {
        case "highlight_region":
            guard let x = number(args["x"]),
                  let y = number(args["y"]),
                  let width = number(args["width"]),
                  let height = number(args["height"]) else {
                throw ToolDispatchError.invalidArguments("highlight_region requires x, y, width, height.")
            }
            let item = AnnotationItem(
                rect: NormalizedRect(x: x, y: y, width: width, height: height),
                style: .highlight,
                label: args["label"] as? String,
                colorHex: "#38BDF8",
                ttlSeconds: 5.0
            )
            return .controlAction(.annotate(item))

        case "draw_arrow":
            guard let fromX = number(args["from_x"]),
                  let fromY = number(args["from_y"]),
                  let toX = number(args["to_x"]),
                  let toY = number(args["to_y"]) else {
                throw ToolDispatchError.invalidArguments("draw_arrow requires from_x, from_y, to_x, to_y.")
            }
            let item = AnnotationItem(
                rect: NormalizedRect(x: max(0, toX - 20), y: max(0, toY - 20), width: 40, height: 40),
                style: .arrow(from: NormalizedPoint(x: fromX, y: fromY)),
                label: args["label"] as? String,
                colorHex: "#34D399",
                ttlSeconds: 5.0
            )
            return .controlAction(.annotate(item))

        case "clear_annotations":
            return .controlAction(.clearAnnotations)

        case "click_point":
            guard let x = number(args["x"]), let y = number(args["y"]) else {
                throw ToolDispatchError.invalidArguments("click_point requires x and y.")
            }
            let button = (args["button"] as? String).flatMap(MouseButton.init(rawValue:)) ?? .left
            let clickCount = integer(args["click_count"]) ?? 1
            let hint = args["target_hint"] as? String
            return .controlAction(.click(
                point: NormalizedPoint(x: x, y: y),
                button: button,
                clickCount: max(1, clickCount),
                targetHint: hint
            ))

        case "click_element":
            guard let elementID = args["element_id"] as? String, !elementID.isEmpty else {
                throw ToolDispatchError.invalidArguments("click_element requires element_id.")
            }
            let fallback: NormalizedPoint? = if let x = number(args["x"]), let y = number(args["y"]) {
                NormalizedPoint(x: x, y: y)
            } else {
                nil
            }
            return .controlAction(.clickElement(
                elementID: elementID,
                fallbackPoint: fallback,
                targetHint: args["target_hint"] as? String
            ))

        case "type_text":
            guard let text = args["text"] as? String else {
                throw ToolDispatchError.invalidArguments("type_text requires text.")
            }
            return .controlAction(.typeText(
                text: text,
                useClipboard: true,
                targetHint: args["target_hint"] as? String
            ))

        case "key_combo":
            guard let key = args["key"] as? String, !key.isEmpty else {
                throw ToolDispatchError.invalidArguments("key_combo requires key.")
            }
            let rawMods = (args["modifiers"] as? [String]) ?? []
            let modifiers = rawMods.compactMap { KeyModifier(rawValue: $0.lowercased()) }
            return .controlAction(.keyCombo(
                key: key,
                modifiers: modifiers,
                targetHint: args["target_hint"] as? String
            ))

        case "scroll":
            guard let deltaY = integer(args["delta_y"]) else {
                throw ToolDispatchError.invalidArguments("scroll requires delta_y.")
            }
            let deltaX = integer(args["delta_x"]) ?? 0
            let point: NormalizedPoint? = if let x = number(args["x"]), let y = number(args["y"]) {
                NormalizedPoint(x: x, y: y)
            } else {
                nil
            }
            return .controlAction(.scroll(point: point, deltaX: deltaX, deltaY: deltaY))

        case "open_app":
            guard let name = args["name"] as? String, !name.isEmpty else {
                throw ToolDispatchError.invalidArguments("open_app requires name.")
            }
            return .controlAction(.openApp(nameOrBundleID: name))

        case "dispatch_task":
            guard let goal = args["goal"] as? String, !goal.isEmpty else {
                throw ToolDispatchError.invalidArguments("dispatch_task requires goal.")
            }
            return .dispatchTask(goal: goal)

        case "steer_task":
            guard let instruction = args["instruction"] as? String, !instruction.isEmpty else {
                throw ToolDispatchError.invalidArguments("steer_task requires instruction.")
            }
            return .steerTask(instruction: instruction)

        case "cancel_task":
            return .cancelTask

        case "confirm_pending_action":
            guard let approved = args["approved"] as? Bool else {
                throw ToolDispatchError.invalidArguments("confirm_pending_action requires boolean approved.")
            }
            return .confirmPendingAction(approved: approved)

        default:
            throw ToolDispatchError.unknownTool(toolCall.name)
        }
    }

    private static func number(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        return nil
    }

    private static func integer(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let d = raw as? Double { return Int(d.rounded()) }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }
}
