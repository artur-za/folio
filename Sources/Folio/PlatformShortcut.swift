import Carbon
import Combine

enum OverlayShortcut: String, CaseIterable, Identifiable {
    case optionSpace, controlOptionSpace, shiftOptionSpace, controlShiftSpace
    var id: Self { self }

    var label: String {
        switch self {
        case .optionSpace: return "⌥ Space"
        case .controlOptionSpace: return "⌃⌥ Space"
        case .shiftOptionSpace: return "⇧⌥ Space"
        case .controlShiftSpace: return "⌃⇧ Space"
        }
    }

    fileprivate var modifiers: UInt32 {
        switch self {
        case .optionSpace: return UInt32(optionKey)
        case .controlOptionSpace: return UInt32(controlKey | optionKey)
        case .shiftOptionSpace: return UInt32(shiftKey | optionKey)
        case .controlShiftSpace: return UInt32(controlKey | shiftKey)
        }
    }
}

@MainActor
final class PlatformHotKey {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let signature: OSType = 0x464F4C49 // FOLI
    var onPress: (() -> Void)?

    /// Register the replacement first. An occupied shortcut must leave the working one intact.
    func register(_ shortcut: OverlayShortcut) -> Bool {
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &id)
                return MainActor.assumeIsolated {
                    let keys = Unmanaged<PlatformHotKey>.fromOpaque(userData).takeUnretainedValue()
                    guard result == noErr, id.signature == keys.signature, id.id == 1 else {
                        return OSStatus(eventNotHandledErr)
                    }
                    keys.onPress?()
                    return noErr
                }
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else { return false }
        }
        let id = EventHotKeyID(signature: signature, id: 1)
        var replacement: EventHotKeyRef?
        guard RegisterEventHotKey(UInt32(kVK_Space), shortcut.modifiers, id, GetApplicationEventTarget(),
                                  OptionBits(kEventHotKeyExclusive), &replacement) == noErr else { return false }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = replacement
        return true
    }

    func stop() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
    }
}
