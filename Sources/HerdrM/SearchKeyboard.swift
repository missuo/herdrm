import Carbon
import Foundation

/// A keyboard the user can type with, as macOS lists it (U.S., Russian, …).
struct KeyboardLayout: Identifiable, Equatable {
    /// The input source id, e.g. `com.apple.keylayout.US`.
    let id: String
    let name: String
}

/// The system's keyboards. A seam so the switching can be tested without
/// changing the real keyboard.
protocol KeyboardInputSources {
    func currentID() -> String?
    /// Whether the switch happened.
    func select(_ id: String) -> Bool
}

/// Settings → Appearance → Force Keyboard. While ⌘K is open the chosen
/// keyboard is active, so the search is typed on it whatever the user was
/// typing in; closing ⌘K puts their keyboard back. Off, nothing switches.
enum SearchKeyboard {
    static let enabledKey = "search.forceKeyboard"
    static let layoutKey = "search.forceKeyboardLayout"

    /// Switches to the chosen keyboard when the option is on. Returns the keyboard to go back to, or nil when nothing changed.
    static func engage(
        defaults: UserDefaults = .standard,
        sources: KeyboardInputSources = SystemKeyboardInputSources()
    ) -> String? {
        guard defaults.bool(forKey: enabledKey),
              let target = defaults.string(forKey: layoutKey), !target.isEmpty,
              let current = sources.currentID(), current != target,
              sources.select(target)
        else { return nil }
        return current
    }

    static func release(_ restore: String?, sources: KeyboardInputSources = SystemKeyboardInputSources()) {
        guard let restore else { return }
        _ = sources.select(restore)
    }

    /// The dropdown's entries: the installed keyboards. A chosen keyboard that
    /// has since been removed stays listed, so the picker still shows what is stored.
    static func choices(installed: [KeyboardLayout], selected: String) -> [KeyboardLayout] {
        var choices = installed
        if !selected.isEmpty, !installed.contains(where: { $0.id == selected }) {
            choices.append(KeyboardLayout(id: selected, name: selected))
        }
        return choices
    }

    /// What the dropdown starts on: U.S., the keyboard ⌘K is meant to be typed
    /// on, or the first keyboard when there is none.
    static func defaultLayoutID(installed: [KeyboardLayout]) -> String? {
        installed.first { $0.id == "com.apple.keylayout.US" }?.id ?? installed.first?.id
    }
}

struct SystemKeyboardInputSources: KeyboardInputSources {
    /// The keyboards in the user's input menu, in the order macOS lists them.
    static func installed() -> [KeyboardLayout] {
        let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource]
        else { return [] }
        return list.compactMap { source in
            guard property(source, kTISPropertyInputSourceIsSelectCapable) as? Bool == true,
                  let id = property(source, kTISPropertyInputSourceID) as? String,
                  let name = property(source, kTISPropertyLocalizedName) as? String
            else { return nil }
            return KeyboardLayout(id: id, name: name)
        }
    }

    func currentID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return Self.property(source, kTISPropertyInputSourceID) as? String
    }

    func select(_ id: String) -> Bool {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
              let source = list.first
        else { return false }
        return TISSelectInputSource(source) == noErr
    }

    private static func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
    }
}
