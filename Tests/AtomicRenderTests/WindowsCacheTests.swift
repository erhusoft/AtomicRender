import Testing
@testable import AtomicRender

@Suite("WindowsCacheTests")
struct WindowsCacheTests {
    @Test func textLayoutCacheEvictsOnlyOldestHalfAndKeepsHotEntries() {
        var cache = BoundedTextLayoutCache<Int, String>(limit: 4)
        cache.insert("zero", for: 0)
        cache.insert("one", for: 1)
        cache.insert("two", for: 2)
        cache.insert("three", for: 3)

        // Touch key 0 so it becomes the most recently used entry.
        #expect(cache.value(for: 0) == "zero")

        // Inserting a 5th entry should evict only the oldest half (keys 1 and 2), not flush everything.
        cache.insert("four", for: 4)
        #expect(cache.count == 3)
        #expect(cache.value(for: 0) == "zero")
        #expect(cache.value(for: 3) == "three")
        #expect(cache.value(for: 4) == "four")
        #expect(cache.value(for: 1) == nil)
        #expect(cache.value(for: 2) == nil)
    }
}
