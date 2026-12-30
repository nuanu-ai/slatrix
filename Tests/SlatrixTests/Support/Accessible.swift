import AppKit

/// What VoiceOver reaches in `view` whose label or title contains `text`. Needs `VoiceOver.listen()` first.
@MainActor func accessible(_ text: String, in view: NSView) -> [AnyObject] {
    view.layoutSubtreeIfNeeded()
    func walk(_ element: AnyObject) -> [AnyObject] {
        [element] + (element.accessibilityChildren?() ?? []).map { $0 as AnyObject }.flatMap(walk)
    }
    return walk(view).filter { labelled($0, text) }
}

@MainActor private func accessibilityText(_ element: AnyObject, _ selector: Selector) -> String? {
    guard let object = element as? NSObject, object.responds(to: selector),
        let value = object.perform(selector)?.takeUnretainedValue()
    else { return nil }
    if let string = value as? String { return string }
    if let attributed = value as? NSAttributedString { return attributed.string }
    return nil
}

/// How many lines of text VoiceOver reads in `view` that say `text`. A line has no label: it is its own value.
@MainActor func lines(reading text: String, in view: NSView) -> Int {
    view.layoutSubtreeIfNeeded()
    func walk(_ element: AnyObject) -> Int {
        let line =
            (element.accessibilityRole?() ?? nil) == .staticText
            && accessibilityText(element, #selector(NSAccessibilityProtocol.accessibilityValue))?.contains(text) == true
        return (line ? 1 : 0) + (element.accessibilityChildren?() ?? []).map { walk($0 as AnyObject) }.reduce(0, +)
    }
    return walk(view)
}

/// A switch has no label of its own: VoiceOver reads the text that titles it.
@MainActor private func labelled(_ element: AnyObject, _ text: String) -> Bool {
    // Asked only of what answers: a table's row, for one, knows no such thing and raises an exception.
    let titled = #selector(NSAccessibilityProtocol.accessibilityTitleUIElement)
    let titling = (element as? NSObject).flatMap {
        $0.responds(to: titled) ? $0.perform(titled)?.takeUnretainedValue() : nil
    }
    return [
        accessibilityText(element, #selector(NSAccessibilityProtocol.accessibilityLabel)),
        accessibilityText(element, #selector(NSAccessibilityProtocol.accessibilityTitle)),
        titling.flatMap { accessibilityText($0, #selector(NSAccessibilityProtocol.accessibilityValue)) },
    ].contains { $0?.contains(text) == true }
}

/// The roles from `view` down to the first element VoiceOver reaches whose label or title contains `text`, nil if none.
@MainActor func accessibilityPath(to text: String, in view: NSView) -> [String]? {
    view.layoutSubtreeIfNeeded()
    func path(_ element: AnyObject) -> [String]? {
        let role = (element.accessibilityRole?() ?? nil)?.rawValue ?? "-"
        if labelled(element, text) { return [role] }
        for child in element.accessibilityChildren?() ?? [] {
            if let rest = path(child as AnyObject) { return [role] + rest }
        }
        return nil
    }
    return path(view)
}

/// SwiftUI builds its accessibility tree only once an assistive app such as VoiceOver asks for it. Tests in parallel
/// share the one switch, so it stays on until the last that listened is done.
@MainActor enum VoiceOver {
    private static var listeners = 0
    private static let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")

    static func listen() {
        listeners += 1
        if listeners == 1 { NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced) }
    }

    static func done() {
        listeners -= 1
        if listeners == 0 { NSApp.accessibilitySetValue(false, forAttribute: enhanced) }
    }
}
