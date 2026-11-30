import Carbon.HIToolbox
import Foundation

/// Global keyboard shortcut actions supported by Ledge.
nonisolated enum LedgeShortcutAction: UInt32, CaseIterable, Identifiable, Sendable {
    case nextTab = 1
    case previousTab = 2
    case groupFrontmostTwo = 3
    case detachActiveTab = 4
    case ungroupActiveGroup = 5

    var id: UInt32 { rawValue }

    var title: String {
        switch self {
        case .nextTab:
            "Next Tab in Group"
        case .previousTab:
            "Previous Tab in Group"
        case .groupFrontmostTwo:
            "Group Frontmost Windows"
        case .detachActiveTab:
            "Detach Active Tab"
        case .ungroupActiveGroup:
            "Ungroup Active Group"
        }
    }

    var defaultBinding: ShortcutBinding {
        switch self {
        case .nextTab:
            ShortcutBinding(
                keyCode: UInt32(kVK_RightArrow),
                carbonModifiers: UInt32(controlKey | optionKey),
                keyDisplay: "⌃⌥→"
            )
        case .previousTab:
            ShortcutBinding(
                keyCode: UInt32(kVK_LeftArrow),
                carbonModifiers: UInt32(controlKey | optionKey),
                keyDisplay: "⌃⌥←"
            )
        case .groupFrontmostTwo:
            ShortcutBinding(
                keyCode: UInt32(kVK_ANSI_G),
                carbonModifiers: UInt32(controlKey | optionKey),
                keyDisplay: "⌃⌥G"
            )
        case .detachActiveTab:
            ShortcutBinding(
                keyCode: UInt32(kVK_ANSI_D),
                carbonModifiers: UInt32(controlKey | optionKey),
                keyDisplay: "⌃⌥D"
            )
        case .ungroupActiveGroup:
            ShortcutBinding(
                keyCode: UInt32(kVK_ANSI_U),
                carbonModifiers: UInt32(controlKey | optionKey),
                keyDisplay: "⌃⌥U"
            )
        }
    }
}

/// Carbon virtual key code and modifier combination for a registered global hotkey.
nonisolated struct ShortcutBinding: Equatable, Sendable {
    let keyCode: UInt32
    let carbonModifiers: UInt32
    let keyDisplay: String
}

/// Sendable context bridged into the Carbon `EventHandlerUPP` callback.
private nonisolated final class HotKeyCallbackContext: Sendable {
    let continuation: AsyncStream<LedgeShortcutAction>.Continuation

    init(continuation: AsyncStream<LedgeShortcutAction>.Continuation) {
        self.continuation = continuation
    }
}

/// C-compatible Carbon event handler invoked when any registered Ledge global hotkey fires.
private nonisolated func ledgeHotKeyEventHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else {
        return OSStatus(eventNotHandledErr)
    }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )

    guard status == noErr,
          hotKeyID.signature == HotKeyManager.signature,
          let action = LedgeShortcutAction(rawValue: hotKeyID.id) else {
        return OSStatus(eventNotHandledErr)
    }

    let context = Unmanaged<HotKeyCallbackContext>.fromOpaque(userData).takeUnretainedValue()
    context.continuation.yield(action)
    return noErr
}

/// Registers system-wide macOS shortcuts via Carbon `RegisterEventHotKey` (requiring no
/// Input Monitoring permission and never intercepting normal keystrokes).
@MainActor
final class HotKeyManager {
    /// Four-character signature `'LDGE'` identifying Ledge hotkeys.
    nonisolated static let signature: OSType = 0x4C444745

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var callbackContext: HotKeyCallbackContext?
    private var continuation: AsyncStream<LedgeShortcutAction>.Continuation?
    private(set) var isRunning = false

    func start() -> AsyncStream<LedgeShortcutAction> {
        stop()

        let (stream, continuation) = AsyncStream<LedgeShortcutAction>.makeStream(
            bufferingPolicy: .bufferingNewest(32)
        )
        let context = HotKeyCallbackContext(continuation: continuation)
        self.continuation = continuation
        self.callbackContext = context

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            ledgeHotKeyEventHandler,
            1,
            &eventSpec,
            Unmanaged.passUnretained(context).toOpaque(),
            &eventHandlerRef
        )

        guard installStatus == noErr else {
            stop()
            return stream
        }

        for action in LedgeShortcutAction.allCases {
            let binding = action.defaultBinding
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            var ref: EventHotKeyRef?
            let registerStatus = RegisterEventHotKey(
                binding.keyCode,
                binding.carbonModifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if registerStatus == noErr, let ref {
                hotKeyRefs.append(ref)
            }
        }

        isRunning = true
        return stream
    }

    func stop() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()

        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }

        continuation?.finish()
        continuation = nil
        callbackContext = nil
        isRunning = false
    }
}
