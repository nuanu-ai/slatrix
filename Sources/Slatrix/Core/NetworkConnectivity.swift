import Foundation
import Network

enum NetworkRoute: Equatable, Sendable {
    case offline
    case online(interfaces: [Int], gateways: Set<NWEndpoint>)

    static func online(interface: Int?, gateways: Set<NWEndpoint>) -> NetworkRoute {
        .online(interfaces: interface.map { [$0] } ?? [], gateways: gateways)
    }
}

enum NetworkConnectivity {
    /// Captures every active interface in priority order (deduplicated) so an underlying Wi-Fi ↔ Ethernet swap
    /// beneath a persistent TUN VPN (`utun` with empty gateways) still produces a distinct route.
    static func route(
        satisfied: Bool, activeInterfaceIndices: [Int], gateways: Set<NWEndpoint>
    ) -> NetworkRoute {
        guard satisfied else { return .offline }
        var seen = Set<Int>()
        let unique = activeInterfaceIndices.filter { seen.insert($0).inserted }
        return .online(interfaces: unique, gateways: gateways)
    }

    static func changes() -> AsyncStream<NetworkRoute> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let active = path.availableInterfaces
                    .filter { path.usesInterfaceType($0.type) }
                    .map(\.index)
                continuation.yield(
                    route(
                        satisfied: path.status == .satisfied,
                        activeInterfaceIndices: active,
                        gateways: Set(path.gateways)))
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "ai.nuanu.slatrix.connectivity"))
        }
    }
}
