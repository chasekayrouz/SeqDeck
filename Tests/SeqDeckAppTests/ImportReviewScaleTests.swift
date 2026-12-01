import Foundation
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

extension Phase4IntegrationTests {
    @Test func largeImportReviewShowsFullCountsWithBoundedTooltipSamples() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repository = try Repository(url: dir.appendingPathComponent("library/repository.sqlite"))
        let source = dir.appendingPathComponent("copies.fasta"), count = 800
        try Data((0..<count).map { ">copy-\($0)\nACGTAC\n" }.joined().utf8).write(to: source)
        // Include library and batch matches in each row's total.
        let existing = dir.appendingPathComponent("existing.fasta")
        try Data(">stored\nACGTAC\n".utf8).write(to: existing)
        _ = try await repository.importSequences(urls: [existing], folderID: nil)
        let review = ImportReview(urls: [source], destination: nil, destinationName: "Root")
        review.load(try await repository.previewImport(urls: [source])) { _ in "Root" }
        let rows = review.groups.flatMap(\.rows)
        #expect(rows.count == count && review.included.count == count)
        #expect(rows.allSatisfy { $0.duplicateCount == count && $0.badges.count == 8 })
        #expect(rows.allSatisfy { $0.duplicateHelp.hasSuffix("Showing 8 of 800 matches.") })
        #expect(rows.allSatisfy { $0.badges.first?.text == "Already in library: stored (Root)" })
        review.included.subtract(review.exactDuplicates)
        #expect(review.included.isEmpty)
        #expect(try await repository.records().count == 1)
    }
}
