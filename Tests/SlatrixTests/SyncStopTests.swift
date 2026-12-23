import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

/// Keeps the SDK's one thread busy for a moment once its sync runs.
private final class Busy: SyncServiceStateObserver, @unchecked Sendable {
    @MainActor var began = false
    func onUpdate(state: SyncServiceState) {
        guard state == .running else { return }
        DispatchQueue.main.async { self.began = true }
        Thread.sleep(forTimeInterval: 0.3)
    }
}

@MainActor struct SyncStopTests {
    @Test("A sync told to stop before it could begin does stop, so signing out never waits forever")
    func stopsBeforeBeginning() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [], syncs: true)
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        let sync = try await client.syncService().finish()
        let other = try await signIn("other", to: server, in: scratch)
        let otherSync = try await other.syncService().finish()
        let busy = Busy()
        let handle = otherSync.state(listener: busy)
        await otherSync.start()
        try #require(await eventually { busy.began })

        await sync.start()
        var stopped = false
        Task {
            await sync.stop()
            stopped = true
        }
        #expect(await eventually { stopped })
        handle.cancel()
        await otherSync.stop()
        withExtendedLifetime((client, other)) {}
    }
}
