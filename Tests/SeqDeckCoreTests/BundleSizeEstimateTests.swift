import Foundation
import Testing
@testable import SeqDeckCore

/// The pre-export size hint for `.seqdeck` bundles: read-only, live records only, shared imports
/// once, and close enough to the written file to choose between current versions and full history.
extension RepositoryTests {
    @Test func bundleSizeEstimateTracksTheWrittenBundle() async throws {
        let a = try await richLibrary("Estimate")
        let ids = [a.plasmid, a.source, a.duplicate, a.scratch]
        let before = try tableCounts(a.url)
        let estimate = try await a.repo.estimateBundleSize(recordIDs: ids + [a.plasmid, a.trashed, UUID().uuidString])
        // Trash and unknown IDs are not counted; repeats count once; nothing is written.
        #expect(estimate.records == 4)
        #expect(estimate.versions(.head) == 4)
        var versions = 0
        for id in ids { versions += try await a.repo.versionIDs(recordID: id).count }
        #expect(estimate.versions(.full) == versions && versions > 4)
        #expect(estimate.fullBytes > estimate.headBytes)
        #expect(try tableCounts(a.url) == before)
        for history in BundleHistory.allCases {
            let url = try bundleURL("estimate-\(history.rawValue)")
            try await a.repo.exportBundle(recordIDs: ids, history: history, to: url, protecting: a.url.deletingLastPathComponent())
            let actual = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
            let estimated = estimate.bytes(history)
            #expect(estimated * 2 >= actual && estimated <= actual * 2, "\(history): estimated \(estimated) bytes, wrote \(actual)")
        }
        // The duplicate shares its source's import, which is counted once: adding it adds less
        // than the source with its import did.
        let alone = try await a.repo.estimateBundleSize(recordIDs: [a.source])
        let both = try await a.repo.estimateBundleSize(recordIDs: [a.source, a.duplicate])
        #expect(both.headBytes - alone.headBytes < alone.headBytes - Repository.bundleEmptyBytes)
        #expect(try await a.repo.estimateBundleSize(recordIDs: []).records == 0)
    }
}
