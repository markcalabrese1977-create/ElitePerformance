import XCTest
import SwiftData
@testable import ElitePerformance

/// `MesoBlock.dayGaps`: the days between a block's training days, kept through a backup.
@MainActor
final class TrainingDayGapsBackupTests: XCTestCase {

    func test_theGapsSurviveARoundTrip_andUnknownStaysUnknown() throws {
        let source = ModelContext(try BackupTestSupport.makeContainer())
        for (name, gaps) in [("known", [3, 1, 1, 1, 1]), ("unknown", nil)] as [(String, [Int]?)] {
            let b = MesoBlock(name: name, startDate: Date(), status: .active, totalWeeks: 6)
            b.dayGaps = gaps
            source.insert(b)
        }
        try source.save()
        let target = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: source, into: target)
        let blocks = try ModelContext(target).fetch(FetchDescriptor<MesoBlock>())
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks.first { $0.name == "known" }?.dayGaps, [3, 1, 1, 1, 1])
        XCTAssertNil(try XCTUnwrap(blocks.first { $0.name == "unknown" }).dayGaps)
    }

    /// A whole backup file from before the field: the key is taken out of a real export, and the file imports with everything else intact.
    func test_aBackupFromBeforeTheField_importsCleanly_withTheGapsUnknown() throws {
        let source = try BackupTestSupport.makeContainer(), ctx = ModelContext(source)
        try PopulatedStoreBuilder.build(in: ctx)
        let export = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: ctx)
        defer { try? FileManager.default.removeItem(at: export.url) }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: export.url)) as? [String: Any])
        var blocks = try XCTUnwrap(root["mesoBlocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.filter { $0["dayGaps"] != nil }.count, 1, "precondition: a new export carries the key")
        for i in blocks.indices { blocks[i].removeValue(forKey: "dayGaps") }
        root["mesoBlocks"] = blocks
        let old = FileManager.default.temporaryDirectory.appendingPathComponent("ep_nogaps_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: old) }
        try JSONSerialization.data(withJSONObject: root).write(to: old)

        let target = try BackupTestSupport.makeContainer()
        let result = try BackupSnapshotImporter.importFullBackupJSON(from: old, modelContainer: target, applyingDeviceSideEffects: false)
        XCTAssertEqual([result.mesoBlockCount, result.sessionCount], [blocks.count, (root["sessions"] as? [Any])?.count])
        let restored = try ModelContext(target).fetch(FetchDescriptor<MesoBlock>())
        XCTAssertTrue(restored.allSatisfy { $0.dayGaps == nil })
        XCTAssertEqual(restored.first { $0.status == .active }?.scheduledDeload, true, "the other fields came across")
    }
}
