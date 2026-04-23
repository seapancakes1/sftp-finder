import XCTest
@testable import MoorMinecraft

final class ScanResultCacheTests: XCTestCase {

    private func sampleResult(cachedAt: Date = Date()) -> ScanResultCache.CachedResult {
        ScanResultCache.CachedResult(
            sha1: "deadbeef",
            classification: ClientModClassification(side: .serverSafe, source: .noSignal),
            latestVersion: nil,
            cachedAt: cachedAt
        )
    }

    func test_missReturnsNil() async {
        let cache = ScanResultCache()
        let key = ScanResultCache.Key(filename: "sodium.jar", size: 1024)
        let result = await cache.get(key)
        XCTAssertNil(result)
    }

    func test_setThenGetReturnsEntry() async {
        let cache = ScanResultCache()
        let key = ScanResultCache.Key(filename: "sodium.jar", size: 1024)
        await cache.set(key, sampleResult())
        let hit = await cache.get(key)
        XCTAssertNotNil(hit)
        XCTAssertEqual(hit?.classification.side, .serverSafe)
    }

    func test_differentFilenameIsDifferentEntry() async {
        let cache = ScanResultCache()
        await cache.set(ScanResultCache.Key(filename: "a.jar", size: 100), sampleResult())
        let miss = await cache.get(ScanResultCache.Key(filename: "b.jar", size: 100))
        XCTAssertNil(miss)
    }

    func test_differentSizeIsDifferentEntry() async {
        // Size change = new bytes = cache miss.
        let cache = ScanResultCache()
        await cache.set(ScanResultCache.Key(filename: "sodium.jar", size: 1024), sampleResult())
        let miss = await cache.get(ScanResultCache.Key(filename: "sodium.jar", size: 2048))
        XCTAssertNil(miss)
    }

    func test_expiredEntryReturnsNilAndEvicts() async {
        // TTL = 1 second; set with cachedAt 10s ago → expired.
        let cache = ScanResultCache(ttl: 1)
        let key = ScanResultCache.Key(filename: "old.jar", size: 100)
        await cache.set(key, sampleResult(cachedAt: Date(timeIntervalSinceNow: -10)))
        let miss = await cache.get(key)
        XCTAssertNil(miss, "expected expired entry to miss")
        // Eviction: a second get shouldn't re-hit something that was
        // cleaned up on the first miss.
        let countAfter = await cache.count
        XCTAssertEqual(countAfter, 0)
    }

    func test_freshEntryWithinTTLIsReturned() async {
        // TTL = 1 hour; a 5-second-old entry should still hit.
        let cache = ScanResultCache(ttl: 3600)
        let key = ScanResultCache.Key(filename: "new.jar", size: 100)
        await cache.set(key, sampleResult(cachedAt: Date(timeIntervalSinceNow: -5)))
        let hit = await cache.get(key)
        XCTAssertNotNil(hit)
    }

    func test_clearRemovesAllEntries() async {
        let cache = ScanResultCache()
        await cache.set(ScanResultCache.Key(filename: "a.jar", size: 100), sampleResult())
        await cache.set(ScanResultCache.Key(filename: "b.jar", size: 200), sampleResult())
        await cache.clear()
        let count = await cache.count
        XCTAssertEqual(count, 0)
    }

    func test_setOverwritesExistingEntry() async {
        let cache = ScanResultCache()
        let key = ScanResultCache.Key(filename: "sodium.jar", size: 1024)
        await cache.set(key, ScanResultCache.CachedResult(
            sha1: "aaa",
            classification: ClientModClassification(side: .serverSafe, source: .noSignal),
            latestVersion: nil,
            cachedAt: Date()
        ))
        await cache.set(key, ScanResultCache.CachedResult(
            sha1: "aaa",
            classification: ClientModClassification(side: .clientOnly, source: .noSignal),
            latestVersion: nil,
            cachedAt: Date()
        ))
        let hit = await cache.get(key)
        XCTAssertEqual(hit?.classification.side, .clientOnly,
                       "expected the newer entry to win on overwrite")
    }

    func test_cachesLatestVersionInfo() async {
        let cache = ScanResultCache()
        let key = ScanResultCache.Key(filename: "sodium.jar", size: 1024)
        let info = ScanResultCache.LatestVersionInfo(
            versionName: "0.5.9",
            versionID: "AANobbMI",
            filename: "sodium-fabric-0.5.9.jar",
            downloadURL: URL(string: "https://cdn.modrinth.com/x.jar")!,
            sha512: "abc"
        )
        await cache.set(key, ScanResultCache.CachedResult(
            sha1: "deadbeef",
            classification: ClientModClassification(side: .clientOnly, source: .noSignal),
            latestVersion: info,
            cachedAt: Date()
        ))
        let hit = await cache.get(key)
        XCTAssertEqual(hit?.latestVersion?.versionName, "0.5.9")
        XCTAssertEqual(hit?.latestVersion?.versionID, "AANobbMI")
        XCTAssertEqual(hit?.sha1, "deadbeef")
    }
}
