import XCTest
import SwiftData
import SwiftUI
@testable import ElitePerformance

/// `ExerciseCatalog.all` is asked once or more per logged item: it is built once, and again only when the stored custom exercises change.
@MainActor
final class CatalogCacheTests: XCTestCase {
    private var sandbox: DefaultsSandbox!

    override func setUp() async throws { sandbox = DefaultsSandbox() }
    override func tearDown() async throws { sandbox.restore() }

    func test_askingAgain_doesNotBuildTheListAgain() {
        let first = ExerciseCatalog.all
        let built = ExerciseCatalog.mergeCount
        for _ in 0..<20 { XCTAssertEqual(ExerciseCatalog.all.map(\.id), first.map(\.id)) }
        _ = ExerciseCatalog.isBodyweight(exerciseId: "bench_press")
        XCTAssertEqual(ExerciseCatalog.mergeCount, built)
    }

    func test_aChangeToTheStoredCustomExercises_showsAtOnce() throws {
        UserDefaults.standard.removeObject(forKey: "custom_exercises_v2")
        let before = ExerciseCatalog.all
        let one = try XCTUnwrap(before.first)
        let custom = CatalogExercise(id: "cache_test_lift", name: "Cache Test Lift", primaryMuscle: one.primaryMuscle,
                                     isCompound: false, isBodyweight: true)
        UserDefaults.standard.set(try JSONEncoder().encode([custom]), forKey: "custom_exercises_v2")
        XCTAssertEqual(ExerciseCatalog.all.map(\.id), before.map(\.id) + ["cache_test_lift"])
        XCTAssertTrue(ExerciseCatalog.isBodyweight(exerciseId: "cache_test_lift"))

        UserDefaults.standard.removeObject(forKey: "custom_exercises_v2")
        XCTAssertEqual(ExerciseCatalog.all.map(\.id), before.map(\.id))
        XCTAssertFalse(ExerciseCatalog.isBodyweight(exerciseId: "cache_test_lift"))
    }
}
