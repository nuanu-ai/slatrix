import Observation

/// Unsent text by conversation and by thread. `addresses` changes only when a draft starts or empties, so the
/// sidebar's draft marks aren't redrawn with every keystroke; only the composer reads the text.
@Observable @MainActor final class ComposerDrafts {
    var conversations: [String: String] = [:] { didSet { updateAddresses() } }
    /// By `ThreadDraftAddress.id`.
    var threads: [String: String] = [:] { didSet { updateAddresses() } }
    private(set) var addresses = Set<AttachmentDraftAddress>()
    @ObservationIgnored private var linkCards: [String: LinkCardDraft] = [:]

    /// The card of the link in the draft at `id`, a conversation's or a thread's. It lasts as the text does, so one
    /// taken off stays off after a visit elsewhere.
    func linkCard(_ id: String, make: () -> LinkCardDraft) -> LinkCardDraft {
        if let kept = linkCards[id] { return kept }
        let made = make()
        linkCards[id] = made
        return made
    }

    func clear() {
        conversations = [:]
        threads = [:]
        linkCards = [:]
    }

    private func updateAddresses() {
        let next = Set(conversations.filter { !$0.value.isEmpty }.keys.map { AttachmentDraftAddress(roomID: $0) })
            .union(
                threads.filter { !$0.value.isEmpty }.keys.compactMap {
                    ThreadDraftAddress(id: $0).map {
                        AttachmentDraftAddress(roomID: $0.roomID, threadRootID: $0.rootID)
                    }
                })
        if next != addresses { addresses = next }
    }
}
