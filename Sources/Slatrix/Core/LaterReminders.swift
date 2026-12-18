import Foundation

/// The system's queue of notifications set for a time to come.
@MainActor protocol LaterReminderTransport: AnyObject {
    func scheduled() async -> [String]
    func schedule(_ identifier: String, at date: Date, notification: DesktopMessageNotification) async throws
    func cancel(_ identifiers: [String])
}

/// Keeps the system's queue to Later's reminders still to come, for all signed-in accounts, so each notifies at its
/// time even while the app is closed. A reminder another device sets is queued here too; one already due when this
/// device learns of it isn't, so it never notifies twice.
@MainActor final class LaterReminderSchedule {
    static let prefix = "later."
    private let transport: LaterReminderTransport
    /// The newest sync, the only one that changes the queue, and what it wants queued.
    private var newest = UUID()
    private var latest: Set<String> = []

    init(transport: LaterReminderTransport) { self.transport = transport }

    /// A single reconciliation owns the whole system queue, including accounts in the background.
    func sync(
        _ lists: [String: SavedMessages], preview: Bool,
        notification: (String, SavedMessageReference) async -> DesktopMessageNotification?
    ) async {
        let wanted: [(String, String, SavedMessageReference, Date)] =
            lists.flatMap { account, list in
                list.reminders(after: Date()).compactMap { item in
                    item.remindAt.map {
                        let ms = Int64(($0.timeIntervalSince1970 * 1_000).rounded())
                        let shows = preview ? ".preview" : ".private"
                        return (
                            "\(Self.prefix)\(account.utf8.count):\(account)\(item.id)@\(ms)\(shows)", account, item, $0
                        )
                    }
                }
            }
        let sync = UUID()
        newest = sync
        latest = Set(wanted.map(\.0))
        let queued = Set(await transport.scheduled().filter { $0.hasPrefix(Self.prefix) })
        guard newest == sync else { return }
        transport.cancel(Array(queued.subtracting(wanted.map(\.0))))
        for (identifier, account, item, date) in wanted where !queued.contains(identifier) {
            let generic = MatrixNotificationTarget(accountID: account, roomID: item.roomID, eventID: item.eventID).map {
                DesktopMessageNotification(target: $0, title: "Slatrix", body: "Reminder", playSound: true)
            }
            guard !Task.isCancelled, newest == sync,
                let message = preview ? await notification(account, item) : generic,
                newest == sync, !Task.isCancelled
            else { return }
            try? await transport.schedule(identifier, at: date, notification: message)
            // A newer sync that read the queue before this landed couldn't withdraw it, so this one does.
            if !latest.contains(identifier) { transport.cancel([identifier]) }
        }
    }
}
