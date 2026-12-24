import Foundation
import Testing

@testable import Slatrix

@MainActor
@Suite("Line breaks")
struct LineBreakTests {
    struct Spec: Decodable {
        struct Case: Decodable, Sendable, CustomTestStringConvertible {
            let name: String
            let text: String
            var testDescription: String { name }
        }
        let cases: [Case]
    }

    // capability: message.rich-text
    @Test("Shared case", arguments: try SharedSpec.decode("spec/line-breaks.json", as: Spec.self).cases)
    func shared(_ example: Spec.Case) {
        let text = example.text.replacingOccurrences(of: "~", with: " ") as NSString
        var tied = text as String
        for index in (1..<text.length).reversed() where PillLayoutManager.joins(text, before: index) {
            tied = (tied as NSString).replacingCharacters(in: NSRange(location: index - 1, length: 1), with: "~")
        }
        #expect(tied == example.text)
    }
}
