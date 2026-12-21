import SwiftUI

struct CreateAgentView: View {
    let busy: Bool
    let submit: (AgentForm) -> Void
    @State private var homeserver: String
    @State private var username = ""
    @State private var displayName = ""
    @State private var customAlias: String?
    @FocusState private var focused: Field?
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    private enum Field: Hashable { case homeserver, username, displayName, alias }

    init(ownerID: String, busy: Bool, submit: @escaping (AgentForm) -> Void) {
        self.busy = busy
        self.submit = submit
        let server =
            ownerID.firstIndex(of: ":").map {
                ownerID[ownerID.index(after: $0)...].trimmingCharacters(in: .whitespacesAndNewlines)
            } ?? ""
        _homeserver = State(initialValue: server.isEmpty ? "" : "https://\(server)")
    }

    private var alias: String { customAlias ?? username }

    private var trimmedForm: AgentForm {
        AgentForm(
            homeserver: homeserver.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            alias: alias.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var canSubmit: Bool {
        let draft = trimmedForm
        return !busy && !draft.homeserver.isEmpty && !draft.username.isEmpty && !draft.displayName.isEmpty
            && !draft.alias.isEmpty
    }

    var body: some View {
        let aliasBinding = Binding(get: { alias }, set: { if $0 != alias { customAlias = $0 } })
        let note = Text("Slatrix saves the password in Keychain.")
            .font(m.font(.caption)).foregroundStyle(colors.textSecondary)
        let action = Button(action: send) {
            Text("Create Agent").overlay(alignment: .leading) {
                DelayedProgress(active: busy).offset(x: -m.sp32)
            }
        }.buttonStyle(.primary).disabled(!canSubmit)

        VStack(alignment: .leading, spacing: m.sp16) {
            field(
                "Homeserver URL", prompt: "https://matrix.example.org", text: $homeserver,
                focus: .homeserver, next: .username
            ).textContentType(.URL)
            field("Username", prompt: "dmitry-claude", text: $username, focus: .username, next: .displayName)
                .textContentType(.username)
            field("Display name", prompt: "Dmitry · Claude", text: $displayName, focus: .displayName, next: .alias)
            field("Identity", prompt: "claude-agent", text: aliasBinding, focus: .alias, next: nil)
            Divider().overlay(colors.border)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: m.sp12) {
                    note.fixedSize()
                    Spacer(minLength: 0)
                    action.fixedSize()
                }
                VStack(alignment: .leading, spacing: m.sp8) {
                    note.fixedSize(horizontal: false, vertical: true)
                    action
                }
            }
        }.padding(m.sp16)
            .background(colors.surfaceCard, in: RoundedRectangle(cornerRadius: m.radiusLarge))
            .overlay(RoundedRectangle(cornerRadius: m.radiusLarge).strokeBorder(colors.border))
            .font(m.font(.body))
            .onAppear { focused = homeserver.isEmpty ? .homeserver : .username }
    }

    private func field(
        _ label: String, prompt: String, text: Binding<String>, focus: Field, next: Field?
    ) -> some View {
        VStack(alignment: .leading, spacing: m.sp4) {
            Text(label).font(m.font(.body, .semibold))
            TextField(label, text: text, prompt: Text(prompt))
                .labelsHidden().textFieldStyle(.field).accessibilityLabel(label)
                .focused($focused, equals: focus).onSubmit { if let next { focused = next } else { send() } }
        }
    }

    private func send() {
        guard canSubmit else { return }
        submit(trimmedForm)
    }
}
