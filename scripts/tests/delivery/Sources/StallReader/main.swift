import Foundation
import MatrixRustSDK

// Reads a room through the real SDK and says when each message arrives, so the test can time one that is sent after the
// reader's connection went silent.
private final class Arrivals: TimelineListener, @unchecked Sendable {
    func onUpdate(diff: [TimelineDiff]) {
        for change in diff {
            let items: [TimelineItem] =
                switch change {
                case .append(let values), .reset(let values): values
                case .pushBack(let value), .pushFront(let value), .insert(_, let value), .set(_, let value): [value]
                default: []
                }
            for item in items {
                guard case .msgLike(let content) = item.asEvent()?.content, case .message(let message) = content.kind
                else { continue }
                print("GOT " + message.body)
            }
        }
        fflush(stdout)
    }
}

let arguments = CommandLine.arguments
let url = arguments[1]
// The fixture signs its own certificate.
let client = try await ClientBuilder().homeserverUrl(url: url).slidingSyncVersionBuilder(versionBuilder: .native)
    .disableSslVerification().sessionPaths(dataPath: arguments[3] + "/data", cachePath: arguments[3] + "/cache").build()
try await client.restoreSession(
    session: Session(
        accessToken: ProcessInfo.processInfo.environment["DELIVERY_TEST_TOKEN"]!, refreshToken: nil,
        userId: "@reader:test.invalid", deviceId: "READER", homeserverUrl: url, oauthData: nil,
        slidingSyncVersion: .native))
let timeline = try await client.joinRoomById(roomId: arguments[2]).timeline()
let arrivals = await timeline.addListener(listener: Arrivals())
let sync = try await client.syncService().withOfflineMode().finish()
await sync.start()
print("READY")
fflush(stdout)
withExtendedLifetime((client, sync, timeline, arrivals)) { _ = readLine() }
