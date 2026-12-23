#if os(macOS)
import Foundation
import Testing
@testable import AtomicRender

@Suite struct LoneWordTests {
    /// Where the second line of `text` starts, in a room its first line fills.
    private func second(_ text: String, width: Double = 235) -> String {
        let lines = RenderTextLines.of(RenderText(text, fontSize: 10), width: width, height: 100).lines
        guard lines.count == 2, let start = lines[1].runs.first?.glyphs.first?.index else { return "\(lines.count)" }
        return (text as NSString).substring(from: start)
    }

    @Test func aShortWordTakesAnotherWithItToTheLastLine() {
        // As the text system of the Mac: up to ten characters, and only when it is the one word of the line.
        let first = "Select a node to explore its documentation and "
        #expect(second(first + "relationships.") == "relationships.")
        #expect(second(first + "everything") == "and everything")
        #expect(second(first + "everything.") == "everything.")
        #expect(second(first + "docs.") == "and docs.")
        #expect(second(first + "everything\n") != "everything\n")
        #expect(second(first + "it is so") == "it is so")
        #expect(second(first + "(it)") == "(it)")
    }
}
#endif
