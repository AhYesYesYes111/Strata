import Foundation

@MainActor private final class Measurements {
    var calls: [URL: Int] = [:]
    var pending: [URL: CheckedContinuation<Int64?, Never>] = [:]

    func measure(_ url: URL) async -> Int64? {
        calls[url, default: 0] += 1
        return await withCheckedContinuation { pending[url] = $0 }
    }

    func finish(_ url: URL, bytes: Int64?) {
        pending.removeValue(forKey: url)!.resume(returning: bytes)
    }
}

@main struct ApplicationSizeTests {
    @MainActor static func main() async throws {
        let work = Measurements()
        let urls = (0..<5).map { URL(fileURLWithPath: "/test/\($0).app", isDirectory: true) }
        let sizes = ApplicationSizes { await work.measure($0) }

        for url in urls { sizes.request(url) }
        await until { work.calls.count == 3 }
        precondition(Set(work.calls.keys) == Set(urls.prefix(3)))

        sizes.hide(urls[0])
        sizes.request(urls[0])
        sizes.hide(urls[3])
        work.finish(urls[0], bytes: 123)
        await until { work.pending[urls[4]] != nil }
        precondition(work.calls[urls[0]] == 1 && work.calls[urls[3]] == nil)
        sizes.request(urls[0])
        precondition(sizes.measured[urls[0]] == .measured(123))
        work.finish(urls[1], bytes: nil)
        await until { sizes.measured[urls[1]] == .unavailable }

        sizes.request(urls[3])
        await until { work.pending[urls[3]] != nil }
        sizes.close()
        for url in urls.dropFirst(2) { work.finish(url, bytes: 234) }
        let refreshed = ApplicationSizes { await work.measure($0) }
        refreshed.request(urls[0])
        await until { work.pending[urls[0]] != nil }
        work.finish(urls[0], bytes: 456)
        await until { refreshed.measured[urls[0]] == .measured(456) }
        precondition(work.calls[urls[0]] == 2 && sizes.measured.count == 2)
        await testFilteredSortingQueue()
        testSortOrder()
        try await testBundleWalk()
        print("Passed app size concurrency, offscreen sorting, filtering, cache, cancellation and refresh checks.")
    }

    @MainActor private static func testFilteredSortingQueue() async {
        let work = Measurements()
        let sizes = ApplicationSizes { await work.measure($0) }
        let urls = (0..<8).map { URL(fileURLWithPath: "/test/\($0).app", isDirectory: true) }
        sizes.setSortingTargets(Array(urls.prefix(6)))
        await until { work.pending.count == 3 }
        precondition(Set(work.pending.keys) == Set(urls.prefix(3)))

        // Filtering drops an offscreen target, retains the new matching rows
        // despite scrolling, and shares an already queued visible measurement.
        sizes.request(urls[7])
        sizes.setSortingTargets([urls[3], urls[4], urls[7]])
        for idx in [3, 4, 7] { sizes.hide(urls[idx]) }
        for idx in 0..<3 { work.finish(urls[idx], bytes: 20) }
        await until { Set(work.pending.keys) == Set([urls[3], urls[4], urls[7]]) }
        precondition(work.calls[urls[5]] == nil)

        sizes.setSortingTargets(urls)
        sizes.setSortingTargets([]) // Return to name order while walks are active.
        for idx in [3, 4, 7] { work.finish(urls[idx], bytes: nil) }
        await until { sizes.measured.count == 6 }
        precondition(work.pending.isEmpty)
        sizes.setSortingTargets(urls)
        await until { Set(work.pending.keys) == Set([urls[5], urls[6]]) }
        for idx in [5, 6] { work.finish(urls[idx], bytes: 30) }
        await until { sizes.measured.count == urls.count }
        precondition(work.calls.values.allSatisfy { $0 == 1 })
        sizes.close()
    }

    private static func testSortOrder() {
        let urls = (0..<6).map { URL(fileURLWithPath: "/test/\($0).app") }
        let names = ["Duplicate", "Zero", "Zeta", "Alpha", "Duplicate", "Beta"]
        let apps = zip(urls, names).map {
            InstalledApplication(url: $0.0, name: $0.1, version: nil, location: .shared, bundleIdentifier: nil)
        }.reversed().sorted(by: InstalledApplication.namePrecedes)
        let readings: [URL: ApplicationSize] = [
            urls[0]: .measured(50), urls[1]: .measured(0), urls[2]: .unavailable,
            urls[3]: .measured(50), urls[4]: .measured(50)
        ]
        precondition(ApplicationOrder.size.sorted(apps, sizes: readings).map(\.url) == [3, 0, 4, 1, 5, 2].map { urls[$0] })
        precondition(ApplicationOrder.name.sorted(apps, sizes: readings).map(\.url) == [3, 5, 0, 4, 1, 2].map { urls[$0] })
    }

    @MainActor private static func testBundleWalk() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app", isDirectory: true)
        var nested = root
        for _ in 0..<64 { nested.appendPathComponent("d", isDirectory: true) }
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data(repeating: 0x61, count: 8192).write(to: nested.appendingPathComponent("payload"))
        let size = try await DiskScanner.allocatedDirectorySize(root)
        precondition((size ?? 0) >= 8192, "A complete bundle walk must include files at the supported depth.")

        try Data([1]).write(to: root.appendingPathComponent("Relocated.photoslibrary"))
        let incomplete = try await DiskScanner.allocatedDirectorySize(root)
        precondition(incomplete == nil, "Protected root entries must still be skipped before reading their metadata.")

        let canceled = Task { try await DiskScanner.allocatedDirectorySize(root) }
        canceled.cancel()
        do {
            _ = try await canceled.value
            preconditionFailure("Leaving the app list must cancel bundle sizing.")
        } catch is CancellationError {}
    }

    @MainActor private static func until(_ ready: () -> Bool) async {
        for _ in 0..<200 where !ready() { try? await Task.sleep(nanoseconds: 5_000_000) }
        precondition(ready())
    }
}
