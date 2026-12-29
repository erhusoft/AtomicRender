import Foundation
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

    @Test func imageCacheDoesNotPermanentlyCacheFailedFileReads() {
        var cache = WindowsImageCache<String>(maxBytes: 1024, maxEntries: 4)
        let url = URL(fileURLWithPath: "/tmp/nonexistent-audit-test.png")
        let source = RenderImage.Source.file(url)

        // A failed file read should not be cached, allowing a subsequent load to succeed.
        cache.store(nil, byteCount: 0, for: source)
        #expect(cache.lookup(source) == nil)
        #expect(cache.count == 0)

        // Once the file becomes readable, the decoded image is cached normally.
        cache.store("decoded-image", byteCount: 256, for: source)
        #expect(cache.lookup(source) == .some("decoded-image"))
        #expect(cache.cachedBytes == 256)
    }

    @Test func imageCacheBoundsEntryCountForNilDecodeResults() {
        var cache = WindowsImageCache<String>(maxBytes: 1024, maxEntries: 2)
        let first = RenderImage.Source.encoded(Data([1]))
        let second = RenderImage.Source.encoded(Data([2]))
        let third = RenderImage.Source.encoded(Data([3]))

        cache.store(nil, byteCount: 0, for: first)
        cache.store(nil, byteCount: 0, for: second)
        cache.store(nil, byteCount: 0, for: third)

        #expect(cache.count == 2)
        #expect(cache.lookup(first) == nil)
        #expect(cache.lookup(second) == .some(nil))
        #expect(cache.lookup(third) == .some(nil))
    }
}
