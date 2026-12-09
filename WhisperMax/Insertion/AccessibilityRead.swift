import ApplicationServices
import AppKit
import Carbon.HIToolbox

final class AccessibilityRead {
    typealias Fingerprint = (count: Int?, selection: NSRange?)
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    private let deadline: ContinuousClock.Instant
    private(set) var error: AXError = .success
    private(set) var operation: String?
    private(set) var step = "value"
    init(until deadline: ContinuousClock.Instant = .now + .milliseconds(300)) { self.deadline = deadline }

    func attribute(_ name: String, on element: AXUIElement) -> CFTypeRef? {
        operation = name
        guard ContinuousClock.now < deadline else { error = .cannotComplete; return nil }
        var value: CFTypeRef?
        error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return error == .success ? value : nil
    }
    func element(_ name: String, on element: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, on: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    func focused(pid: pid_t) -> AXUIElement? {
        guard let field = element(kAXFocusedUIElementAttribute, on: AXUIElementCreateSystemWide())
                ?? element(kAXFocusedUIElementAttribute, on: AXUIElementCreateApplication(pid)) else { return nil }
        var fieldPID: pid_t = 0
        operation = "getPID"
        error = AXUIElementGetPid(field, &fieldPID)
        return error == .success && fieldPID == pid ? field : nil
    }
    func focused(in app: NSRunningApplication) -> AXUIElement? {
        guard !IsSecureEventInputEnabled(), NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
        return focused(pid: app.processIdentifier)
    }
    func isFocused(_ field: AXUIElement, in app: NSRunningApplication) -> Bool { focused(in: app) == field }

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
        guard isFocused(field, in: app) else { return nil }
        let count = (attribute(kAXNumberOfCharactersAttribute, on: field) as? Int).flatMap { (0...20_000).contains($0) ? $0 : nil }
        let selection = selection(in: field)
        guard ContinuousClock.now < deadline, !IsSecureEventInputEnabled(), count != nil || selection != nil else { return nil }
        return (count, selection)
    }

    func selection(in field: AXUIElement) -> NSRange? {
        var selection = CFRange()
        guard let value = attribute(kAXSelectedTextRangeAttribute, on: field), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &selection),
              (0...20_000).contains(selection.location), (0...(20_000 - selection.location)).contains(selection.length) else { return nil }
        return NSRange(location: selection.location, length: selection.length)
    }

    static func fullText(_ value: String?, count: Int?, verify: ((String) -> Bool)?, range: () -> String?) -> String? {
        if let value, value.utf16.count <= 20_000, count == nil || value.utf16.count == count || verify?(value) == true { return value }
        return range()
    }

    func value(in field: AXUIElement, app: NSRunningApplication, verify: ((String) -> Bool)?) -> String? {
        guard isFocused(field, in: app) else { step = "walk"; return nil }
        let value = attribute(kAXValueAttribute, on: field) as? String
        let count = attribute(kAXNumberOfCharactersAttribute, on: field) as? Int
        step = value == nil && count == nil ? "count" : "value"
        guard let text = Self.fullText(value, count: count, verify: verify, range: {
            guard let count, (0...20_000).contains(count), count != 0 || value?.isEmpty != false else { return nil }
            return self.text(in: field, app: app, range: NSRange(location: 0, length: count))
        }), isFocused(field, in: app), ContinuousClock.now < deadline else { return nil }
        return text
    }

    func text(in field: AXUIElement, app: NSRunningApplication, range: NSRange) -> String? {
        guard !IsSecureEventInputEnabled(), isFocused(field, in: app), ContinuousClock.now < deadline else { return nil }
        if range.length == 0 { return "" }
        var range = CFRange(location: range.location, length: range.length)
        var value: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        operation = kAXStringForRangeParameterizedAttribute
        error = AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value)
        guard error == .success, let text = value as? String, text.utf16.count == range.length,
              isFocused(field, in: app), ContinuousClock.now < deadline else { return nil }
        return text
    }

    func permitsTextRead(_ field: AXUIElement, in app: NSRunningApplication) -> Bool {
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
        ["AXSlider", "AXIncrementor", "AXScrollBar", "AXCheckBox", "AXRadioButton"].contains(role ?? "")
            ? [kAXSelectedTextAttribute] : [kAXSelectedTextAttribute, kAXValueAttribute]
    }
    private func settable(_ name: String, on field: AXUIElement) -> Bool? {
        operation = "isSettable:\(name)"
        guard ContinuousClock.now < deadline else { error = .cannotComplete; return nil }
        var writable = DarwinBoolean(false)
        error = AXUIElementIsAttributeSettable(field, name as CFString, &writable)
        return error == .success ? writable.boolValue : (error == .attributeUnsupported ? false : nil)
    }
}
