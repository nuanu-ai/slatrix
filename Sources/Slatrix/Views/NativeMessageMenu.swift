import AppKit
import SwiftUI

struct MessageMenuCommand: Identifiable {
    static let copyTextID = "copy-text"
    let id: String
    let title: String
    var isEnabled: Bool
    var isDestructive: Bool
    var isSeparator: Bool
    var perform: () -> Void

    init(
        id: String, title: String = "", isEnabled: Bool = true, isDestructive: Bool = false, isSeparator: Bool = false,
        perform: @escaping () -> Void = {}
    ) {
        self.id = id
        self.title = title
        self.isEnabled = isEnabled
        self.isDestructive = isDestructive
        self.isSeparator = isSeparator
        self.perform = perform
    }
}

struct NativeMessageMenuCommands: View {
    let commands: [MessageMenuCommand]

    var body: some View {
        ForEach(commands) { command in
            if command.isSeparator {
                Divider()
            } else {
                Button(command.title, role: command.isDestructive ? .destructive : nil, action: command.perform)
                    .disabled(!command.isEnabled)
            }
        }
    }
}

@MainActor final class NativeMessageMenuAction: NSObject {
    private let command: MessageMenuCommand
    init(_ command: MessageMenuCommand) { self.command = command }
    @objc func invoke(_ sender: Any?) { if command.isEnabled && !command.isSeparator { command.perform() } }
}

@MainActor enum NativeMessageMenu {
    /// Active text selection inside `scope`, from the window's focused text view (or `scope` itself when unhosted).
    static func selectedText(in scope: NSView) -> String? {
        let active: NSTextView? =
            if let window = scope.window {
                (window.firstResponder as? NSTextView).flatMap { $0.isDescendant(of: scope) ? $0 : nil }
            } else {
                scope as? NSTextView
            }
        guard let textView = active else { return nil }
        let range = textView.selectedRange()
        let text = textView.string as NSString
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= text.length else { return nil }
        let copied = (textView as? MessageTextView)?.copyableText(for: range) ?? text.substring(with: range)
        return copied.isEmpty ? nil : copied
    }

    /// Offers `Copy` at the top for an active selection and hides the whole-message `Copy text` action.
    static func commands(_ base: [MessageMenuCommand], selection: String?) -> [MessageMenuCommand] {
        guard let selection, !selection.isEmpty else { return base }
        var items = base.filter { $0.id != MessageMenuCommand.copyTextID }
        let copy = MessageMenuCommand(id: "native-copy-selection", title: "Copy") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(selection, forType: .string)
        }
        if !items.isEmpty {
            items.insert(MessageMenuCommand(id: "native-copy-separator", isSeparator: true), at: 0)
        }
        items.insert(copy, at: 0)
        return items
    }

    static func make(commands: [MessageMenuCommand]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.allowsContextMenuPlugIns = false
        for command in commands {
            if command.isSeparator {
                menu.addItem(.separator())
                continue
            }
            let target = NativeMessageMenuAction(command)
            let item = NSMenuItem(
                title: command.title, action: #selector(NativeMessageMenuAction.invoke(_:)), keyEquivalent: "")
            item.target = target
            item.identifier = NSUserInterfaceItemIdentifier(command.id)
            // NSMenuItem's target is weak; each item retains its own immutable action snapshot.
            item.representedObject = target
            item.isEnabled = command.isEnabled
            if command.isDestructive {
                item.attributedTitle = NSAttributedString(
                    string: command.title, attributes: [.foregroundColor: NSColor.systemRed])
            }
            menu.addItem(item)
        }
        return menu
    }
}
