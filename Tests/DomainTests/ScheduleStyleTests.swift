import XCTest
import SwiftData
@testable import ElitePerformance

/// `MesoBlock.scheduleStyle`: Fixed days (the default, and what an empty value means) or Flexible.
@MainActor
final class ScheduleStyleBackupTests: XCTestCase {

    func test_anUnsetOrEmptyValue_meansFixedDays() {
        let b = MesoBlock(name: "B", startDate: Date())
        XCTAssertNil(b.scheduleStyle); XCTAssertEqual(b.style, .fixed)
        for (raw, style) in [("", .fixed), ("fixed", .fixed), ("flexible", .flexible), ("something-newer", .fixed)] as [(String, ScheduleStyle)] {
            b.scheduleStyle = raw
            XCTAssertEqual(b.style, style, raw)
        }
    }

    func test_theStyleSurvivesARoundTrip_andAnOldBackupImportsAsFixed() throws {
        let source = ModelContext(try BackupTestSupport.makeContainer())
        for (name, raw) in [("unset", nil), ("flexible", "flexible"), ("newer", "something-newer")] as [(String, String?)] {
            let b = MesoBlock(name: name, startDate: Date(), status: .active)
            b.scheduleStyle = raw
            source.insert(b)
        }
        try source.save()
        let url = try BackupTestSupport.exportFile(source)
        defer { try? FileManager.default.removeItem(at: url) }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var blocks = try XCTUnwrap(root["mesoBlocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.compactMap { $0["scheduleStyle"] as? String }.sorted(), ["flexible", "something-newer"], "an unset style writes no key")

        func restored(_ file: URL) throws -> [String: String?] {
            let c = try BackupTestSupport.makeContainer()
            _ = try BackupSnapshotImporter.importFullBackupJSON(from: file, modelContainer: c, applyingDeviceSideEffects: false)
            return Dictionary(uniqueKeysWithValues: try ModelContext(c).fetch(FetchDescriptor<MesoBlock>()).map { ($0.name, $0.scheduleStyle) })
        }
        XCTAssertEqual(try restored(url), ["unset": nil, "flexible": "flexible", "newer": "something-newer"])

        for i in blocks.indices { blocks[i].removeValue(forKey: "scheduleStyle") }
        root["mesoBlocks"] = blocks
        let old = FileManager.default.temporaryDirectory.appendingPathComponent("ep_nostyle_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: old) }
        try JSONSerialization.data(withJSONObject: root).write(to: old)
        XCTAssertEqual(try restored(old), ["unset": nil, "flexible": nil, "newer": nil])
    }
}

@MainActor
final class ScheduleStyleNextMesoTests: SkipSessionTestCase {

    func test_startNextMeso_copiesTheStyle() throws {
        for raw in [nil, "flexible"] as [String?] {
            let ctx = try context()
            let old = block(ctx, start: at(9, 7)); old.scheduleStyle = raw
            let s = session(ctx, old, at(9, 7, 18), label: "Upper", item(), status: .completed)
            s.programIndex = 1; done(s.items[0], reps: 8)
            try ctx.save()
            let plan = SessionItemEditService.planNextMeso(meso: old, name: "Next", startDate: at(9, 21), endOldMesoNow: true, context: ctx, now: at(9, 20, 9))
            XCTAssertEqual(plan.refusals, [])
            _ = try SessionItemEditService.startNextMeso(plan, in: ctx)
            let next = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Next" })
            XCTAssertEqual(next.scheduleStyle, raw)
        }
    }
}
