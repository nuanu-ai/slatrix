import AppKit
import Testing

/// Runs `body` as if the Mac's Reduce Motion setting were on.
@MainActor
func reducingMotion(_ body: () async throws -> Void) async throws {
    let getter = #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion)
    let method = try #require(class_getInstanceMethod(NSWorkspace.self, getter))
    let on: @convention(block) (NSWorkspace) -> Bool = { _ in true }
    let original = method_setImplementation(method, imp_implementationWithBlock(on))
    defer { method_setImplementation(method, original) }
    try await body()
}
