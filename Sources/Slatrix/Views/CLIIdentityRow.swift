import SwiftUI

struct CLIIdentityRow: View {
    let alias: String
    @Binding var editing: Bool
    let validation: (String) -> String?
    @Binding var error: String?
    let commit: (String) -> Bool
    @State private var draft = ""
    @State private var ownedError: String?
    @FocusState private var focused: Bool
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    var body: some View {
        let label = Text("CLI identity").font(m.font(.body, .semibold))
        VStack(alignment: .leading, spacing: m.sp4) {
            if editing {
                let field = TextField("CLI identity", text: $draft)
                    .labelsHidden().textFieldStyle(.field).accessibilityLabel("CLI identity")
                    .focused($focused).onSubmit(save).onExitCommand(perform: cancel)
                let buttons = HStack(spacing: m.sp8) {
                    Button("Cancel", action: cancel).buttonStyle(.secondary)
                        .accessibilityLabel("Cancel editing identity").keyboardShortcut(.cancelAction)
                    Button("Save", action: save).buttonStyle(.primary)
                        .accessibilityLabel("Save Identity").disabled(validation(draft) != nil)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: m.sp8) {
                        label.fixedSize()
                        field.frame(minWidth: m(140))
                        buttons.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: m.sp8) {
                        HStack(spacing: m.sp8) {
                            label.fixedSize()
                            field
                        }
                        buttons.fixedSize()
                    }
                }.onAppear {
                    draft = alias
                    focused = true
                }
            } else {
                let value = Text(alias.isEmpty ? "Same as username" : alias).foregroundStyle(
                    alias.isEmpty ? colors.textSecondary : colors.textPrimary)
                let edit = Button("Edit") { editing = true }
                    .buttonStyle(.textLink).accessibilityLabel("Edit CLI identity")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: m.sp8) {
                        label.fixedSize()
                        value.fixedSize()
                        Spacer(minLength: 0)
                        edit.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: m.sp4) {
                        HStack(spacing: m.sp8) {
                            label.fixedSize()
                            Spacer(minLength: 0)
                            edit.fixedSize()
                        }
                        value.fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !alias.isEmpty, let reason = validation(alias) {
                    Text(reason).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                } else if !alias.isEmpty {
                    Text("--as \(alias)").font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                }
            }
        }
        .font(m.font(.body))
        .onChange(of: draft) { _, value in
            guard editing else { return }
            if let message = validation(value) {
                error = message
                ownedError = message
            } else {
                clearError()
            }
        }
    }

    private func clearError() {
        if let owned = ownedError, error == owned { error = nil }
        ownedError = nil
    }

    private func cancel() {
        guard editing else { return }
        clearError()
        editing = false
        draft = alias
        focused = false
    }

    private func save() {
        guard editing, validation(draft) == nil else { return }
        let before = error
        if commit(draft) {
            clearError()
            editing = false
            focused = false
        } else if error != before {
            ownedError = error
        }
    }
}
