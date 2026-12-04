import XCTest
import SwiftData
@testable import ElitePerformance

final class SessionEditSafetyTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([
            Session.self, SessionItem.self, SetLog.self, MesoBlock.self,
            UserProfile.self, User.self, CustomExercise.self
        ])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return ModelContext(try ModelContainer(for: schema, configurations: config))
    }

    private func cleanItem() -> SessionItem {
        let i = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
        i.plannedRepsBySet = [8, 8, 8]
        i.actualReps = [0, 0, 0]
        i.actualLoads = [0, 0, 0]
        i.actualRIRs = [0, 0, 0]
        i.setFeedbackBySet = ["", "", ""]
        i.pumpRatingsBySet = [0, 0, 0]
        i.restPausePatternsBySet = ["", "", ""]
        return i
    }

    private func session(_ status: SessionStatus = .planned, item: SessionItem) throws -> (Session, ModelContext) {
        let ctx = try makeContext()
        let s = Session(date: Date(), status: status, weekIndex: 1, items: [item])
        ctx.insert(s)
        return (s, ctx)
    }

    func test_cleanPlannedSession_isSafe() throws {
        let (s, _) = try session(item: cleanItem())
        XCTAssertFalse(SessionEditSafety.hasLoggedData(s))
        XCTAssertTrue(SessionEditSafety.isSafeToModify(s))
    }

    func test_nonPlannedStatus_isNeverSafe() throws {
        for status in [SessionStatus.inProgress, .completed] {
            let (s, _) = try session(status, item: cleanItem())
            XCTAssertFalse(SessionEditSafety.isSafeToModify(s), "\(status)")
        }
    }

    func test_eachLoggedSignal_makesTheSessionUnsafe() throws {
        let mutations: [(String, (SessionItem) -> Void)] = [
            ("isCompleted", { $0.isCompleted = true }),
            ("actualLoads", { $0.actualLoads = [0, 135, 0] }),
            ("actualReps", { $0.actualReps = [0, 0, 5] }),
            ("logs", { $0.logs = [SetLog(setNumber: 1, targetReps: 8, targetRIR: 2, targetLoad: 100, actualReps: 0, actualRIR: 0, actualLoad: 0)] }),
            ("setFeedbackBySet", { $0.setFeedbackBySet = ["", "good", ""] }),
            ("pumpRatingsBySet", { $0.pumpRatingsBySet = [0, 0, 3] }),
            ("skip marker", { $0.restPausePatternsBySet = ["", "SKIP", ""] }),
        ]
        for (name, mutate) in mutations {
            let item = cleanItem()
            mutate(item)
            let (s, _) = try session(item: item)
            XCTAssertTrue(SessionEditSafety.hasLoggedData(s), name)
            XCTAssertFalse(SessionEditSafety.isSafeToModify(s), name)
        }
    }

    func test_restPausePatternWithoutSkip_isNotLoggedData() throws {
        let item = cleanItem()
        item.restPausePatternsBySet = ["", "5+3", ""]
        let (s, _) = try session(item: item)
        XCTAssertFalse(SessionEditSafety.hasLoggedData(s))
    }

    func test_dayLabelMatcher_isExactEquality_likeNextTargetItem() {
        XCTAssertTrue(SessionDayLabelMatcher.matches("Pull B", "Pull B"))
        XCTAssertTrue(SessionDayLabelMatcher.matches(nil, nil))
        XCTAssertFalse(SessionDayLabelMatcher.matches("Pull B", "Pull A"))
        XCTAssertFalse(SessionDayLabelMatcher.matches("Pull B", nil))
        XCTAssertFalse(SessionDayLabelMatcher.matches("Pull B", "Pull B "), "no trimming — same rule as carry-forward")
        XCTAssertFalse(SessionDayLabelMatcher.matches("pull b", "Pull B"), "case-sensitive")
    }
}

// MARK: - Readiness prompt ("How are you today?"): a note only, never a load

final class ReadinessPromptTests: XCTestCase {

    private func make(_ status: SessionStatus = .planned) throws -> (SessionScreenViewModel, Session, ModelContext) {
        let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let ctx = ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
        let s = Session(date: Date(), status: status, weekIndex: 1, items: [])
        ctx.insert(s)
        return (SessionScreenViewModel(session: s), s, ctx)
    }

    func test_questionShowsOnAnUnansweredSession_allSession_whenAsking() throws {
        let (vm, s, _) = try make()
        XCTAssertTrue(vm.shouldShowReadinessRow(asks: true))
        XCTAssertFalse(vm.shouldShowReadinessRow(asks: false), "toggle off")
        s.startedAt = Date(); s.status = .inProgress
        XCTAssertTrue(vm.shouldShowReadinessRow(asks: true), "started: the question stays until it is answered or dismissed")
        s.startedAt = nil; s.status = .planned
        s.skippedAt = Date()
        XCTAssertFalse(vm.shouldShowReadinessRow(asks: true), "skipped")
        s.skippedAt = nil
        s.readinessReasonsRaw = []
        XCTAssertFalse(vm.shouldShowReadinessRow(asks: true), "already answered: the question is gone")
        XCTAssertTrue(vm.shouldShowReadinessSummary(asks: true), "the answer shows as one line instead")
        let (done, _, _) = try make(.completed)
        XCTAssertFalse(done.shouldShowReadinessRow(asks: true), "completed")
        XCTAssertFalse(done.shouldShowReadinessSummary(asks: true), "completed: nothing")
    }

    func test_normal_isSavedAtOnce_andBecomesOneLine() throws {
        let (vm, s, ctx) = try make()
        vm.answerNormal(using: ctx)
        XCTAssertEqual(s.readinessReasonsRaw, [])
        XCTAssertFalse(ctx.hasChanges, "saved, not pending")
        XCTAssertFalse(vm.shouldShowReadinessRow(asks: true))
        XCTAssertTrue(vm.shouldShowReadinessSummary(asks: true))
        XCTAssertEqual(vm.readinessSummaryLine, "Feeling: Normal")
    }

    func test_aReasonIsSavedTheMomentItIsTapped_inChipOrder_andNothingWaitsForTheFirstSet() throws {
        let (vm, s, ctx) = try make()
        vm.toggle(.runDown, using: ctx)
        XCTAssertEqual(s.readinessReasonsRaw, ["runDown"], "answered at once")
        XCTAssertFalse(ctx.hasChanges)
        XCTAssertNil(s.startedAt, "answering does not start the session")
        XCTAssertEqual(vm.readinessSummaryLine, "Feeling: Run down")
        vm.beginChangingReadiness()
        XCTAssertTrue(vm.shouldShowReadinessRow(asks: true), "Change opens the chips again")
        vm.toggle(.poorSleep, using: ctx)
        XCTAssertEqual(s.readinessReasonsRaw, ["poorSleep", "runDown"], "multi-select, stored in the chip order")
        XCTAssertEqual(vm.readinessSummaryLine, "Feeling: Poor sleep, Run down")
        vm.dismissReadiness()   // Done
        XCTAssertFalse(vm.shouldShowReadinessRow(asks: true))
        XCTAssertTrue(vm.shouldShowReadinessSummary(asks: true))
        XCTAssertEqual(s.readinessReasonsRaw, ["poorSleep", "runDown"], "Done keeps the saved answer")
    }

    func test_turningTheLastReasonOff_leavesTheAnswerAsNormal() throws {
        let (vm, s, ctx) = try make()
        vm.toggle(.stressed, using: ctx); vm.toggle(.stressed, using: ctx)
        XCTAssertEqual(s.readinessReasonsRaw, [])
        XCTAssertEqual(vm.readinessSummaryLine, "Feeling: Normal")
    }

    func test_shortOnTimeAlone_answersTheQuestion_andReadsAsItself() throws {
        let (vm, s, ctx) = try make()
        vm.toggleShortOnTime(using: ctx)
        XCTAssertEqual(s.readinessReasonsRaw, [])
        XCTAssertEqual(s.shortOnTime, true)
        XCTAssertEqual(vm.readinessSummaryLine, "Feeling: Short on time")
        XCTAssertFalse(vm.shouldShowReadinessRow(asks: true))
        vm.toggle(.stressed, using: ctx)
        XCTAssertEqual(vm.readinessSummaryLine, "Feeling: Stressed, Short on time")
        vm.answerNormal(using: ctx)
        XCTAssertEqual(s.readinessReasonsRaw, []); XCTAssertEqual(s.shortOnTime, true, "Short on time is independent of Normal")
    }

    func test_dismiss_savesNothing_andHidesTheQuestionForThisScreen() throws {
        let (vm, s, _) = try make()
        vm.dismissReadiness()
        XCTAssertNil(s.readinessReasonsRaw)
        XCTAssertNil(s.shortOnTime)
        XCTAssertFalse(vm.shouldShowReadinessRow(asks: true))
        XCTAssertFalse(vm.shouldShowReadinessSummary(asks: true), "nothing was answered: no summary either")
    }

    // MARK: every way an answer could have been lost

    func test_selectionThenLeavingTheScreen_isNotLost() throws {
        let (vm, s, ctx) = try make()
        vm.toggle(.poorSleep, using: ctx)
        // the screen goes away (the view model with it); the next open builds a new one
        let reopened = SessionScreenViewModel(session: s)
        XCTAssertFalse(reopened.shouldShowReadinessRow(asks: true), "answered: not asked again")
        XCTAssertTrue(reopened.shouldShowReadinessSummary(asks: true))
        XCTAssertEqual(reopened.readinessSummaryLine, "Feeling: Poor sleep")
    }

    func test_selectionThenTheAppIsBackgroundedOrKilled_isOnDisk() throws {
        let (vm, s, ctx) = try make()
        vm.toggle(.stressed, using: ctx)
        XCTAssertFalse(ctx.hasChanges, "nothing left unsaved for a backgrounded app to lose")
        XCTAssertEqual(s.readinessReasonsRaw, ["stressed"])
    }

    func test_selectionThenTheFirstSet_keepsTheAnswer_andStillShowsIt() throws {
        let (vm, s, ctx) = try make()
        vm.toggle(.runDown, using: ctx)
        s.stampStartIfNeeded()          // what logging the first set does
        s.status = .inProgress
        XCTAssertEqual(s.readinessReasonsRaw, ["runDown"])
        XCTAssertFalse(vm.shouldShowReadinessRow(asks: true))
        XCTAssertTrue(vm.shouldShowReadinessSummary(asks: true), "the line stays while the session is in progress")
        s.status = .completed
        XCTAssertTrue(vm.shouldShowReadinessSummary(asks: true), "every set logged is not Finish: the line stays until the lifter finishes")
        vm.markReadinessFinished()
        XCTAssertFalse(vm.shouldShowReadinessSummary(asks: true), "a finished session shows no row")
        XCTAssertEqual(s.readinessReasonsRaw, ["runDown"], "and the answer stands")
    }

    func test_theX_hidesTheQuestion_neverTheAnswer() throws {
        let (vm, s, ctx) = try make()
        vm.toggle(.stressed, using: ctx)
        vm.dismissReadiness()                                   // x
        XCTAssertTrue(vm.shouldShowReadinessSummary(asks: true), "the answer stays after the x")
        XCTAssertEqual(s.readinessReasonsRaw, ["stressed"])
        let (fresh, _, _) = try make()
        fresh.dismissReadiness()
        XCTAssertFalse(fresh.shouldShowReadinessRow(asks: true)); XCTAssertFalse(fresh.shouldShowReadinessSummary(asks: true))
    }

    func test_finishAsksWhenUnanswered_evenAfterTheX_andNotWhenAnswered_andLastAnswerWins() throws {
        let (vm, s, ctx) = try make(.inProgress)
        XCTAssertTrue(vm.shouldAskReadinessAtFinish(asks: true))
        XCTAssertFalse(vm.shouldAskReadinessAtFinish(asks: false), "toggle off: never asked")
        vm.dismissReadiness()
        XCTAssertTrue(vm.shouldAskReadinessAtFinish(asks: true), "the x hid the question, not the Finish ask")
        vm.toggle(.irritable, using: ctx)                       // answered on the Finish step
        XCTAssertFalse(vm.shouldAskReadinessAtFinish(asks: true))
        vm.toggle(.poorSleep, using: ctx)                       // changed before Finish: the last answer wins
        XCTAssertEqual(s.readinessReasonsRaw, ["poorSleep", "irritable"])
        vm.markReadinessFinished()
        XCTAssertFalse(vm.shouldAskReadinessAtFinish(asks: true), "after Finish nothing is asked")
        XCTAssertEqual(s.readinessReasonsRaw, ["poorSleep", "irritable"])
        let (done, _, _) = try make(.completed)
        XCTAssertFalse(done.shouldAskReadinessAtFinish(asks: true), "a session opened already completed is never asked")
    }

    func test_irritable_isTheFourthReason_afterRunDown_andReadsInTheRecapAndHistory() throws {
        XCTAssertEqual(ReadinessReason.allCases, [.stressed, .poorSleep, .runDown, .irritable])
        XCTAssertEqual(ReadinessReason.irritable.rawValue, "irritable")
        XCTAssertEqual(ReadinessReason.irritable.label, "Irritable")
        XCTAssertEqual(ReadinessText.confirmationLine(reasons: [.runDown, .irritable], shortOnTime: true), "Feeling: Run down, Irritable, Short on time")
        XCTAssertEqual(ReadinessText.historySuffix(reasons: [.irritable], shortOnTime: false), "· Irritable")
        XCTAssertEqual(ReadinessText.recapLine(reasons: [.irritable], shortOnTime: false), "You flagged feeling irritable — the plan didn't change for it.")
        let (vm, s, ctx) = try make()
        vm.toggle(.irritable, using: ctx); vm.toggle(.stressed, using: ctx)
        XCTAssertEqual(s.readinessReasonsRaw, ["stressed", "irritable"], "stored in the chip order")
        // a value written by an older or newer build is kept
        s.readinessReasonsRaw = ["stressed", "somethingNew"]
        XCTAssertEqual(s.readinessReasons, [.stressed]); XCTAssertEqual(s.readinessReasonsRaw, ["stressed", "somethingNew"])
    }

    func test_everyWayToOpenAPlannedSession_showsTheQuestion() throws {
        // Today's Start Session, an Upcoming row, a Missed card's "Do today", and SessionView(session:) all build the same view model.
        let (_, s, _) = try make()
        for open in [SessionScreenViewModel(session: s),
                     SessionScreenViewModel(session: s, title: "t", subtitle: "s", exercises: [])] {
            XCTAssertTrue(open.allowsReadinessPrompt)
            XCTAssertTrue(open.shouldShowReadinessRow(asks: true))
        }
        // reopening a session that is still unstarted and unanswered asks again
        _ = SessionScreenViewModel(session: s)
        XCTAssertTrue(SessionScreenViewModel(session: s).shouldShowReadinessRow(asks: true))
        // and nothing about opening, refreshing or answering starts it
        let vm = SessionScreenViewModel(session: s)
        vm.refreshFromSession()
        XCTAssertNil(s.startedAt)
    }

    func test_answering_isNotLoggedWork_andDoesNotTouchAnyLoad() throws {
        let ctx = ModelContext(try ModelContainer(for: Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self]),
                                                  configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
        item.plannedRepsBySet = [8, 8, 8]; item.actualReps = [0, 0, 0]; item.actualLoads = [0, 0, 0]; item.actualRIRs = [0, 0, 0]
        item.setFeedbackBySet = ["", "", ""]; item.pumpRatingsBySet = [0, 0, 0]; item.restPausePatternsBySet = ["", "", ""]
        let s = Session(date: Date(), status: .planned, weekIndex: 1, items: [item])
        ctx.insert(s)
        let vm = SessionScreenViewModel(session: s)
        vm.toggle(.stressed, using: ctx); vm.toggle(.poorSleep, using: ctx); vm.toggleShortOnTime(using: ctx)
        XCTAssertFalse(SessionEditSafety.hasLoggedData(s))
        XCTAssertTrue(SessionEditSafety.isSafeToModify(s))
        XCTAssertNil(s.startedAt)
        XCTAssertEqual(item.suggestedLoad, 100)
        XCTAssertEqual(item.targetSets, 3)
        XCTAssertEqual(item.targetReps, 8)
    }

    func test_recapWording() {
        XCTAssertNil(ReadinessText.recapLine(reasons: [], shortOnTime: false))
        XCTAssertEqual(ReadinessText.recapLine(reasons: [.poorSleep], shortOnTime: false),
                       "You flagged poor sleep — the plan didn't change for it.")
        let two = ReadinessText.recapLine(reasons: [.stressed, .poorSleep], shortOnTime: true) ?? ""
        XCTAssertTrue(two.contains("stress") && two.contains("poor sleep") && two.contains("short on time"), two)
        XCTAssertTrue(two.hasSuffix("the plan didn't change for them."), two)
        for line in [two, ReadinessText.recapLine(reasons: [], shortOnTime: true) ?? ""] {
            XCTAssertFalse(line.lowercased().contains("lighter") || line.lowercased().contains("reduced") || line.lowercased().contains("adjust"), line)
        }
        XCTAssertNil(ReadinessText.historySuffix(reasons: [], shortOnTime: false))
        XCTAssertEqual(ReadinessText.historySuffix(reasons: [.poorSleep], shortOnTime: true), "· Poor sleep · Short on time")
    }

    func test_runDown_chipToggles_isClearedByNormal_andStoresItsRawValue() throws {
        XCTAssertEqual(ReadinessReason.allCases, [.stressed, .poorSleep, .runDown, .irritable], "Run down comes after Poor sleep")
        XCTAssertEqual(ReadinessReason.runDown.label, "Run down")
        XCTAssertEqual(ReadinessReason.runDown.rawValue, "runDown")
        let (vm, s, ctx) = try make()
        vm.toggle(.runDown, using: ctx)
        XCTAssertTrue(vm.selectedReasons.contains(.runDown))
        vm.toggle(.runDown, using: ctx)
        XCTAssertFalse(vm.selectedReasons.contains(.runDown), "a second tap clears it")
        vm.toggle(.runDown, using: ctx); vm.toggle(.poorSleep, using: ctx)
        XCTAssertEqual(s.readinessReasonsRaw, ["poorSleep", "runDown"], "multi-select, stored in the chip order")
        vm.answerNormal(using: ctx)
        XCTAssertTrue(vm.selectedReasons.isEmpty, "Normal clears Run down like the other reasons")
        XCTAssertEqual(s.readinessReasonsRaw, [])
    }

    func test_confirmationLine_wording() {
        XCTAssertEqual(ReadinessText.confirmationLine(reasons: [], shortOnTime: false), "Feeling: Normal")
        XCTAssertEqual(ReadinessText.confirmationLine(reasons: [.stressed, .runDown], shortOnTime: false), "Feeling: Stressed, Run down")
        XCTAssertEqual(ReadinessText.confirmationLine(reasons: [], shortOnTime: true), "Feeling: Short on time")
        XCTAssertEqual(ReadinessText.confirmationLine(reasons: [.poorSleep], shortOnTime: true), "Feeling: Poor sleep, Short on time")
    }

    func test_runDown_recapAndHistoryText() {
        XCTAssertEqual(ReadinessText.recapLine(reasons: [.runDown], shortOnTime: false), "You flagged feeling run down — the plan didn't change for it.")
        XCTAssertEqual(ReadinessText.recapLine(reasons: [.poorSleep, .runDown], shortOnTime: false), "You flagged poor sleep and feeling run down — the plan didn't change for them.")
        XCTAssertEqual(ReadinessText.historySuffix(reasons: [.runDown], shortOnTime: false), "· Run down")
        XCTAssertEqual(ReadinessText.historySuffix(reasons: [.poorSleep, .runDown], shortOnTime: true), "· Poor sleep · Run down · Short on time")
    }

    /// A reason written by a newer build is ignored, never a crash or a failed restore, and survives the next export unchanged.
    /// Decode path: `readinessReasonsRaw` is `[String]` end to end (BackupSnapshotV1.swift SessionBackupDTO, BackupSnapshotImporter.swift, exporter); the enum is
    /// built only by `Session.readinessReasons` (Session.swift), which compactMaps `ReadinessReason.init(rawValue:)`, so an unknown string is dropped there.
    func test_anUnknownReasonFromANewerBuild_isIgnored_neverCrashes_andIsKeptThroughARestore() throws {
        let s = Session(date: Date(), status: .completed, weekIndex: 1, items: [])
        s.readinessReasonsRaw = ["poorSleep", "someReasonFromTheFuture", "runDown"]; s.shortOnTime = true
        XCTAssertEqual(s.readinessReasons, [.poorSleep, .runDown], "the unknown one is ignored")
        XCTAssertEqual(ReadinessText.recapLine(reasons: s.readinessReasons, shortOnTime: true), "You flagged poor sleep, feeling run down and short on time — the plan didn't change for them.")
        XCTAssertEqual(ReadinessText.historySuffix(reasons: s.readinessReasons, shortOnTime: true), "· Poor sleep · Run down · Short on time")
        let onlyUnknown = Session(date: Date(), status: .completed, weekIndex: 1, items: [])
        onlyUnknown.readinessReasonsRaw = ["someReasonFromTheFuture"]
        XCTAssertTrue(onlyUnknown.readinessReasons.isEmpty)
        XCTAssertNil(ReadinessText.recapLine(reasons: onlyUnknown.readinessReasons, shortOnTime: false), "nothing known to say")

        // A 1.4 (37) build reading "runDown" is the same case: its enum lacks it, its raw string is untouched. Here: a restore of a backup carrying an unknown value.
        let src = ModelContext(try BackupTestSupport.makeContainer())
        src.insert(s); try src.save()
        let fresh = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: src, into: fresh)
        let back = try XCTUnwrap(ModelContext(fresh).fetch(FetchDescriptor<Session>()).first)
        XCTAssertEqual(back.readinessReasonsRaw, ["poorSleep", "someReasonFromTheFuture", "runDown"], "restored, and still there for the build that knows it")
        XCTAssertEqual(back.readinessReasons, [.poorSleep, .runDown])

        // The DTO decodes the raw strings as they are.
        let json = try BackupTestSupport.exportJSON(src)
        let sessions = try XCTUnwrap(json["sessions"] as? [[String: Any]])
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let dto = try dec.decode(SessionBackupDTO.self, from: try JSONSerialization.data(withJSONObject: sessions[0]))
        XCTAssertEqual(dto.readinessReasonsRaw, ["poorSleep", "someReasonFromTheFuture", "runDown"])
    }

    func test_backup_roundTripsTheNewFields_andOldBackupsDecodeToNil() throws {
        let src = ModelContext(try BackupTestSupport.makeContainer())
        let s = Session(date: Date(), status: .planned, weekIndex: 1, items: [])
        s.readinessReasonsRaw = ["stressed"]; s.shortOnTime = true
        src.insert(s)
        let profile = UserProfile(); profile.asksReadiness = false
        src.insert(profile)
        try src.save()
        let fresh = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: src, into: fresh)
        let ctx = ModelContext(fresh)
        let back = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>()).first)
        XCTAssertEqual(back.readinessReasonsRaw, ["stressed"])
        XCTAssertEqual(back.shortOnTime, true)
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<UserProfile>()).first?.asksReadiness, false)

        // A 1.3.x backup has none of the three keys, and still carries readinessStars.
        var json = try BackupTestSupport.exportJSON(src)
        var sessions = try XCTUnwrap(json["sessions"] as? [[String: Any]])
        XCTAssertNotNil(sessions[0]["readinessStars"], "readinessStars is still exported for 1.3.3")
        sessions[0].removeValue(forKey: "readinessReasonsRaw"); sessions[0].removeValue(forKey: "shortOnTime")
        json["sessions"] = sessions
        json["exportedAt"] = "2026-01-01T00:00:00Z"
        let data = try JSONSerialization.data(withJSONObject: sessions[0])
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let dto = try dec.decode(SessionBackupDTO.self, from: data)
        XCTAssertNil(dto.readinessReasonsRaw)
        XCTAssertNil(dto.shortOnTime)
    }

    func test_profileDefault_asksReadiness() {
        let p = UserProfile()
        XCTAssertNil(p.asksReadiness)
        XCTAssertTrue(p.asksReadinessOn)
        p.asksReadiness = false
        XCTAssertFalse(p.asksReadinessOn)
    }
}
