import SwiftUI

struct CreateAgentView: View {
    let preview: (AgentForm) -> String?
    let validation: (String) -> String?
    let busy: Bool
    @Binding var error: String?
    let onCancel: () -> Void
    let submit: (AgentForm) -> Void
    @State private var homeserver: String
    @State private var username = ""
    @State private var displayName = ""
    @State private var customAlias: String?
    @State private var editing = false
    @FocusState private var focused: Field?
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    private enum Field: Hashable { case homeserver, username, displayName }

    init(
        homeserver: String, busy: Bool, error: Binding<String?>,
        preview: @escaping (AgentForm) -> String?, validation: @escaping (String) -> String?,
        onCancel: @escaping () -> Void, submit: @escaping (AgentForm) -> Void
    ) {
        self.busy = busy
        _error = error
        self.preview = preview
        self.validation = validation
        self.onCancel = onCancel
        self.submit = submit
        _homeserver = State(initialValue: homeserver)
    }

    private var alias: String { customAlias ?? trim(username) }
    private var trimmedForm: AgentForm {
        AgentForm(
            homeserver: trim(homeserver), username: trim(username), displayName: trim(displayName), alias: trim(alias))
    }
    private var canSubmit: Bool {
        let draft = trimmedForm
        return !busy && !editing && !draft.homeserver.isEmpty && !draft.username.isEmpty
            && !draft.displayName.isEmpty && validation(draft.alias) == nil
    }
    var body: some View {
        let mxidPreview = trim(username).isEmpty ? nil : preview(trimmedForm)
        let note = Text("Slatrix generates and saves the password.")
            .font(m.font(.caption)).foregroundStyle(colors.textSecondary)
        let actions = HStack(spacing: m.sp8) {
            Button("Cancel", action: onCancel).buttonStyle(.secondary)
            Button(action: send) { Text("Create Agent") }.buttonStyle(.primary).disabled(!canSubmit)
        }.padding(.leading, m.sp24).overlay(alignment: .leading) { DelayedProgress(active: busy) }

        VStack(alignment: .leading, spacing: m.sp16) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: m.sp12, verticalSpacing: m.sp12) {
                GridRow {
                    Text("Homeserver").font(m.font(.body, .semibold))
                    field("Homeserver", "https://matrix.example.org", $homeserver, .homeserver, .username)
                        .textContentType(.URL)
                }
                GridRow {
                    Text("Username").font(m.font(.body, .semibold))
                    VStack(alignment: .leading, spacing: m.sp4) {
                        field("Username", "e.g. alex-claude", $username, .username, .displayName).textContentType(
                            .username)
                        Text(mxidPreview ?? " ").font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                            .opacity(mxidPreview == nil ? 0 : 1).accessibilityHidden(mxidPreview == nil)
                    }
                }
                GridRow {
                    Text("Display name").font(m.font(.body, .semibold))
                    field("Display name", "e.g. Alex · Claude", $displayName, .displayName, nil)
                }
            }
            Divider().overlay(colors.border)
            CLIIdentityRow(
                alias: alias, editing: $editing,
                validation: validation, error: $error
            ) {
                customAlias = $0
                return true
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: m.sp12) {
                    note.fixedSize()
                    Spacer(minLength: 0)
                    actions.fixedSize()
                }
                VStack(alignment: .leading, spacing: m.sp8) {
                    note.fixedSize(horizontal: false, vertical: true)
                    actions.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }.font(m.font(.body)).onAppear { focused = homeserver.isEmpty ? .homeserver : .username }
    }

    private func field(
        _ label: String, _ prompt: String, _ text: Binding<String>, _ focus: Field, _ next: Field?
    ) -> some View {
        TextField(label, text: text, prompt: Text(prompt)).labelsHidden().textFieldStyle(.field)
            .accessibilityLabel(label).focused($focused, equals: focus)
            .onSubmit { if let next { focused = next } else { send() } }
    }
    private func send() { if canSubmit { submit(trimmedForm) } }
    private func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
