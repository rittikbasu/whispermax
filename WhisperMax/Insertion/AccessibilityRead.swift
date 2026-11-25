import ApplicationServices
import AppKit
import Carbon.HIToolbox

struct AccessibilityRead {
    struct Fingerprint {
        let count: Int
        let selection: NSRange?
        func differs(from before: Self) -> Bool {
            count != before.count || (selection != nil && before.selection != nil && selection != before.selection)
        }
    }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    private let deadline: ContinuousClock.Instant
    init(until deadline: ContinuousClock.Instant = .now + .milliseconds(300)) { self.deadline = deadline }

    func attribute(_ name: String, on element: AXUIElement) -> CFTypeRef? {
        guard ContinuousClock.now < deadline else { return nil }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    func element(_ name: String, on element: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, on: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    func focused(pid: pid_t) -> AXUIElement? {
        guard let field = element(kAXFocusedUIElementAttribute, on: AXUIElementCreateSystemWide())
                ?? element(kAXFocusedUIElementAttribute, on: AXUIElementCreateApplication(pid)) else { return nil }
        var fieldPID: pid_t = 0
        return AXUIElementGetPid(field, &fieldPID) == .success && fieldPID == pid ? field : nil
    }
    func isFocused(_ field: AXUIElement, in app: NSRunningApplication) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
            && focused(pid: app.processIdentifier).map { CFEqual($0, field) } == true
    }

    func textLike(_ field: AXUIElement, role: String?) -> Bool {
        var current = field, role = role, textAncestor = false
        for _ in 0...5 {
            if role == "AXWebArea" { return textAncestor }
            let text = Self.textRoles.contains(role ?? "") || attribute("AXEditable", on: current) as? Bool == true
                || Self.textRoles.contains(attribute(kAXSubroleAttribute, on: current) as? String ?? "")
                || editingAttributes(role).contains { settable($0, on: current) == true }
            if CFEqual(current, field), text { return true }
            textAncestor = textAncestor || text
            guard let parent = element(kAXParentAttribute, on: current) else { break }
            current = parent
            role = attribute(kAXRoleAttribute, on: current) as? String
        }
        return false
    }
    func confirmsNonText(_ field: AXUIElement, in app: NSRunningApplication, role: String) -> Bool {
        guard attribute(kAXRoleAttribute, on: field) as? String == role,
              attribute("AXEditable", on: field) as? Bool != true else { return false }
        return editingAttributes(role).allSatisfy { settable($0, on: field) == false }
            && element(kAXFocusedUIElementAttribute, on: AXUIElementCreateSystemWide()).map { CFEqual($0, field) } == true
            && NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier && !IsSecureEventInputEnabled()
    }

    func fingerprint(_ field: AXUIElement, in app: NSRunningApplication) -> Fingerprint? {
        guard permitsTextRead(field, in: app), isFocused(field, in: app),
              let count = attribute(kAXNumberOfCharactersAttribute, on: field) as? Int,
              (0...20_000).contains(count) else { return nil }
        var selection = CFRange()
        let valid = attribute(kAXSelectedTextRangeAttribute, on: field).map {
            CFGetTypeID($0) == AXValueGetTypeID()
                && AXValueGetValue(unsafeDowncast($0, to: AXValue.self), .cfRange, &selection)
                && (0...count).contains(selection.location) && (0...(count - selection.location)).contains(selection.length)
        } ?? false
        guard ContinuousClock.now < deadline, !IsSecureEventInputEnabled() else { return nil }
        return Fingerprint(count: count, selection: valid ? NSRange(location: selection.location, length: selection.length) : nil)
    }

    func text(in field: AXUIElement, app: NSRunningApplication, range: NSRange) -> String? {
        guard !IsSecureEventInputEnabled(), isFocused(field, in: app), ContinuousClock.now < deadline else { return nil }
        if range.length == 0 { return "" }
        var range = CFRange(location: range.location, length: range.length)
        var value: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                        parameter, &value) == .success,
              isFocused(field, in: app), ContinuousClock.now < deadline, !IsSecureEventInputEnabled(),
              let text = value as? String, text.utf16.count == range.length else { return nil }
        return text
    }

    private func permitsTextRead(_ field: AXUIElement, in app: NSRunningApplication) -> Bool {
        let identity = ((app.bundleIdentifier ?? "") + " " + (app.localizedName ?? "")).lowercased()
        guard !IsSecureEventInputEnabled(), ![
            "terminal", "iterm", "ghostty", "warp", "hyper", "kitty", "wezterm", "alacritty", "tabby", "rioterm", " rio",
            "1password", "bitwarden", "keychain", "com.apple.passwords", "keepass", "dashlane", "lastpass",
            "screensharing", "remote desktop", "remotedesktop", "com.microsoft.rdc", "windows app", "realvnc",
            "teamviewer", "anydesk", "rustdesk", "citrix", "vmware", "parallels", "virtualbox", "utmapp",
        ].contains(where: identity.contains),
              Self.textRoles.contains(attribute(kAXRoleAttribute, on: field) as? String ?? ""),
              editingAttributes(nil).contains(where: { settable($0, on: field) == true }) else { return false }
        var current = field
        for depth in 0...6 {
            guard attribute("AXProtectedContent", on: current) as? Bool != true else { return false }
            let metadata = [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXIdentifierAttribute, "AXDOMIdentifier"]
                .compactMap { attribute($0, on: current) as? String }
                + (attribute("AXDOMClassList", on: current) as? [String] ?? [])
            let identity = metadata.joined(separator: " ").lowercased()
            if ["secure", "password", "terminal", "xterm", "remote desktop", "remote session", "virtual machine"]
                .contains(where: identity.contains) { return false }
            guard depth < 6, let parent = element(kAXParentAttribute, on: current) else { break }
            current = parent
        }
        return ContinuousClock.now < deadline
    }

    private func editingAttributes(_ role: String?) -> [String] {
        switch role {
        case "AXSlider", "AXIncrementor", "AXScrollBar", "AXCheckBox", "AXRadioButton": [kAXSelectedTextAttribute]
        default: [kAXSelectedTextAttribute, kAXValueAttribute]
        }
    }
    private func settable(_ name: String, on field: AXUIElement) -> Bool? {
        guard ContinuousClock.now < deadline else { return nil }
        var writable = DarwinBoolean(false)
        switch AXUIElementIsAttributeSettable(field, name as CFString, &writable) {
        case .success: return writable.boolValue
        case .attributeUnsupported: return false
        default: return nil
        }
    }
}
