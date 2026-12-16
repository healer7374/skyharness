import AppKit
import Carbon.HIToolbox
import Foundation

/// Registers global macOS hotkeys for SkyHarness:
/// - `Control + Space`: Toggle continuous live voice session
/// - Hold Right `Option`: Push-to-Talk speech turn
@MainActor
public final class GlobalHotkeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var rightOptionHeld = false

    public var onToggleSession: (@MainActor () -> Void)?
    public var onPushToTalkChanged: (@MainActor (Bool) -> Void)?

    public init() {}

    public func start() {
        stop()
        registerControlSpaceHotKey()
        installRightOptionMonitors()
    }

    public func stop() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
            self.globalFlagsMonitor = nil
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
            self.localFlagsMonitor = nil
        }
        rightOptionHeld = false
    }

    private func registerControlSpaceHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()

        let handler: EventHandlerUPP = { _, _, userData in
            guard let userData else { return OSStatus(noErr) }
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                manager.onToggleSession?()
            }
            return OSStatus(noErr)
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            handler,
            1,
            &eventType,
            selfPointer,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x534B_5948), id: 1) // 'SKYH'
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(controlKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private func installRightOptionMonitors() {
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard event.keyCode == UInt16(kVK_RightOption) else { return }
        let optionDown = event.modifierFlags.contains(.option)
        if optionDown != rightOptionHeld {
            rightOptionHeld = optionDown
            onPushToTalkChanged?(optionDown)
        }
    }
}
