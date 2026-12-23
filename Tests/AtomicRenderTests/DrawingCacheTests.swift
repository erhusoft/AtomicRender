@testable import AtomicRender
import Testing
#if os(macOS)
import CoreGraphics

/// One after another: running low on memory empties them all.
@Suite(.serialized) struct DrawingCacheTests {
    @Test func itKeepsNoMoreThanItsLimit() {
        let cache = DrawingCache<Int, String>(limit: 100)
        for number in 0..<50 {
            cache.keep("\(number)", for: number, cost: 10)
            #expect(cache.cost <= 100)
            #expect(cache[number] == "\(number)")
        }
        #expect(cache.cost == cache.count * 10)
    }

    @Test func whatWasUsedLongestAgoGoesFirst() {
        let cache = DrawingCache<Int, String>(limit: 100)
        for number in 0..<10 { cache.keep("\(number)", for: number, cost: 10) }
        #expect(cache[0] == "0")
        cache.keep("10", for: 10, cost: 10)
        #expect(cache[0] != nil && cache[10] != nil && cache[9] != nil)
        #expect(cache[1] == nil && cache[2] == nil)
    }

    @Test func somethingLargerThanTheLimitIsKeptAlone() {
        let cache = DrawingCache<Int, String>(limit: 100)
        cache.keep("small", for: 1, cost: 10)
        cache.keep("large", for: 2, cost: 500)
        #expect(cache[1] == nil && cache[2] == "large")
        cache.keep("small", for: 1, cost: 10)
        #expect(cache[1] == "small" && cache[2] == nil && cache.cost == 10)
    }

    @Test func puttingSomethingAgainReplacesIt() {
        let cache = DrawingCache<Int, String>(limit: 100)
        cache.keep("one", for: 1, cost: 40)
        cache.keep("uno", for: 1, cost: 30)
        #expect(cache[1] == "uno" && cache.cost == 30 && cache.count == 1)
    }

    @Test func littleMemoryEmptiesIt() {
        let cache = DrawingCache<Int, String>(limit: 100)
        cache.keep("one", for: 1, cost: 40)
        MemoryPressure.releaseAll()
        #expect(cache[1] == nil && cache.cost == 0)
        cache.keep("one", for: 1, cost: 40)
        #expect(cache[1] == "one")
    }

    /// A large symbol is drawn a bit taller than it is, which shows neither in its size nor in where it is.
    @Test(arguments: ["star.fill", "minus", "gear", "chevron.right", "ellipsis"]) func aModelHasTheOutlineOfItsSymbol(name: String) throws {
        let key = SymbolModel.Key(name: name, weight: 400, variableValue: nil, colors: .monochrome, tint: nil, isDark: false)
        let model = try #require(SymbolModel.model(for: key)), box = try #require(SymbolModel.symbolBox(key, pointSize: 400))
        #expect(model.size == CGSize(width: (box.width - 0.5) / 400, height: (box.height - 0.5) / 400))
        #expect(SymbolModel.symbolBox(key, pointSize: 400, extra: 1) == box)
    }
}
#endif
