// Domain/Programs/PreparedWaveProgram.swift
import Foundation

/// A program written in code rather than built in the app: a 12-week, six-day block on a TWO-week wave, week A heavy and week B
/// moderate, repeated six times, with an optional deload week in front (13 weeks). Each lift has its own sets and its own rep
/// range per letter, and its target RIR changes by week (`ProgramExerciseTemplate.rirByWeek`: 2 in working weeks 1-4, 1 from week
/// 5; the RDL stays 1-2 from week 5).
///
/// Lifts are named, not identified: `PreparedWaveProgram.resolve` finds each one in the exercise catalog (the built-in id, or a
/// custom exercise the lifter already has under one of its names, so its history carries over) and adds only the ones that do
/// not exist yet. Reached from a hidden entry in Settings (`PreparedProgramSheet`); nothing in onboarding or Change program
/// offers it.
enum PreparedWaveProgram {

    static let id = "prepared_two_week_wave_v1"
    static let name = "Heavy / Moderate Wave"
    /// Fri, Sat, Sun, Mon, Tue, Wed (Calendar weekday numbers: Sunday = 1). Thursday is the rest day.
    static let trainingWeekdays = [6, 7, 1, 2, 3, 4]
    /// The block's working weeks (the optional deload week comes first and is not counted).
    static let workingWeeks = 12

    struct Lift {
        let aliases: [String]
        let builtInId: String?
        let muscle: MuscleGroup
        let isCompound: Bool
        let sets: Int
        /// Rep range in an A (heavy) week and in a B (moderate) week.
        let heavy: ClosedRange<Int>
        let moderate: ClosedRange<Int>
        var isAnchor = false
        /// Target RIR in working weeks 1-4 and from week 5.
        var early = WeekRIR(2)
        var late = WeekRIR(1)

        var displayName: String { aliases.first ?? builtInId ?? "?" }
    }

    struct Day {
        let title: String
        let lifts: [Lift]
    }

    // MARK: - The program

    private static func lift(_ names: [String] = [], id: String? = nil, _ muscle: MuscleGroup, compound: Bool = false, sets: Int,
                             heavy: ClosedRange<Int>, moderate: ClosedRange<Int>, anchor: Bool = false,
                             late: WeekRIR = WeekRIR(1)) -> Lift {
        var l = Lift(aliases: names, builtInId: id, muscle: muscle, isCompound: compound, sets: sets, heavy: heavy, moderate: moderate)
        l.isAnchor = anchor
        l.late = late
        return l
    }

    static let days: [Day] = [
        Day(title: "Push A", lifts: [
            lift(["Smith Machine Bench Press", "Smith Flat Press", "Smith Flat Bench Press"], .chest, compound: true, sets: 4, heavy: 5...8, moderate: 8...12, anchor: true),
            lift(id: "seated_cable_fly", .chest, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(id: "ez_bar_skull_crusher", .triceps, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(id: "cable_tricep_rope_pushdown", .triceps, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(id: "incline_rear_delt_fly", .shoulders, sets: 2, heavy: 12...15, moderate: 15...20),
        ]),
        Day(title: "Legs A", lifts: [
            lift(["Smith Machine Hip Thrust", "Smith Hip Thrust"], .glutes, compound: true, sets: 4, heavy: 6...8, moderate: 10...12, anchor: true),
            lift(["Single Leg Press", "Single-Leg Press"], .quads, compound: true, sets: 4, heavy: 6...8, moderate: 10...12),
            lift(id: "seated_leg_curl", .hamstrings, sets: 3, heavy: 8...10, moderate: 12...15),
            lift(id: "leg_extension", .quads, sets: 3, heavy: 10...12, moderate: 15...20),
            lift(["Seated Smith Machine Calf Raise"], id: "seated_calf_raise", .calves, sets: 3, heavy: 10...12, moderate: 12...15),
        ]),
        Day(title: "Pull A", lifts: [
            lift(id: "t_bar_row", .back, compound: true, sets: 4, heavy: 6...8, moderate: 8...12, anchor: true),
            lift(id: "pull_up", .back, compound: true, sets: 4, heavy: 8...10, moderate: 8...10),
            lift(["DB Row [Lat Bias]", "DB Row (Lat Bias)", "Lat Bias DB Row"], .back, compound: true, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(["Incline Hammer Curl"], .biceps, sets: 4, heavy: 8...10, moderate: 10...12),
            lift(["Prone Y-Raise", "Prone Y Raise"], .shoulders, sets: 2, heavy: 12...15, moderate: 12...15),
        ]),
        Day(title: "Push B", lifts: [
            lift(id: "decline_bench_press", .chest, compound: true, sets: 4, heavy: 5...8, moderate: 8...12, anchor: true),
            lift(["Smith Incline Bench Press", "Smith Machine Incline Press"], .chest, compound: true, sets: 3, heavy: 8...10, moderate: 10...12),
            lift(["Low to High Cable Fly", "Low-to-High Cable Fly"], .chest, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(["Supinated DB Curl"], .biceps, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(id: "cable_tricep_rope_pushdown", .triceps, sets: 3, heavy: 10...12, moderate: 12...15),
        ]),
        Day(title: "Legs B", lifts: [
            lift(id: "romanian_deadlift", .hamstrings, compound: true, sets: 3, heavy: 6...8, moderate: 10...12, anchor: true, late: WeekRIR(min: 1, max: 2)),
            lift(["Single Leg Press", "Single-Leg Press"], .quads, compound: true, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(["Single Leg Extension", "Single-Leg Extension"], .quads, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(id: "seated_leg_curl", .hamstrings, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(["Standing Calf Raise"], id: "smith_machine_calves", .calves, sets: 3, heavy: 10...12, moderate: 12...15),
        ]),
        Day(title: "Pull B", lifts: [
            lift(["Single Arm Pulldown (Kneeling)", "Single Arm Pulldown", "Single-Arm Pulldown"], .back, compound: true, sets: 4, heavy: 6...8, moderate: 10...12, anchor: true),
            lift(id: "chest_supported_incline_dumbbell_row", .back, compound: true, sets: 3, heavy: 8...10, moderate: 10...12),
            lift(["Straight-Arm Cable Pulldown", "Straight Arm Pulldown"], .back, sets: 3, heavy: 12...15, moderate: 12...15),
            lift(id: "hammer_curl", .biceps, sets: 3, heavy: 10...12, moderate: 12...15),
            lift(id: "dumbbell_lateral_raise", .shoulders, sets: 2, heavy: 12...15, moderate: 12...15),
        ]),
    ]

    /// Every lift of the program with its place: day index, slot index.
    static var allLifts: [(day: Int, slot: Int, lift: Lift)] {
        days.enumerated().flatMap { d, day in day.lifts.enumerated().map { (d, $0.offset, $0.element) } }
    }

    // MARK: - Resolving lifts to exercise ids

    /// Letters and digits only, lowercased: "Low-to-High Cable Fly" and "Low to High Cable Fly" are the same name.
    static func normalized(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    enum Resolution: Equatable {
        /// The exercise exists: its id and the name it goes by.
        case existing(id: String, name: String)
        /// No exercise matches: it will be added as a custom exercise with this name.
        case missing(name: String)

        var name: String { switch self { case .existing(_, let n), .missing(let n): return n } }
        var isMissing: Bool { if case .missing = self { return true } else { return false } }
    }

    /// Finds `lift` among `catalog`: a custom exercise (or built-in) whose name matches one of the aliases, in alias order, else
    /// the built-in id, else nothing (the first alias is the name it would be added under).
    static func resolve(_ lift: Lift, in catalog: [CatalogExercise]) -> Resolution {
        for alias in lift.aliases {
            let key = normalized(alias)
            if let hit = catalog.first(where: { normalized($0.name) == key }) { return .existing(id: hit.id, name: hit.name) }
        }
        if let id = lift.builtInId, let hit = catalog.first(where: { $0.id == id }) { return .existing(id: hit.id, name: hit.name) }
        return .missing(name: lift.displayName)
    }

    // MARK: - The template

    /// The block as a template. `exerciseIds[day][slot]` is the resolved id of each lift. `deloadFirst` puts one deload week in
    /// front (13 weeks); the A/B weeks then run from week 2. Week 1 of the wave is an A (heavy) week.
    static func template(exerciseIds: [[String]], deloadFirst: Bool) -> ProgramTemplate {
        let lead = deloadFirst ? 1 : 0
        let total = lead + workingWeeks
        let rules: [ProgramWeekRule] = (1...total).map { week in
            if deloadFirst && week == 1 { return ProgramWeekRule(weekNumber: 1, wave: .deload, notes: "Deload: half the sets, 4 RIR") }
            let working = week - lead
            return ProgramWeekRule(weekNumber: week, wave: working % 2 == 1 ? .a : .b, notes: nil)
        }

        let dayTemplates: [ProgramDayTemplate] = days.enumerated().map { d, day in
            let slots: [ProgramExerciseTemplate] = day.lifts.enumerated().map { s, l in
                // Block week -> RIR: the deload week (if any) carries a filler, ignored on a deload wave.
                let rirByWeek: [WeekRIR] = (1...total).map { week in
                    let working = week - lead
                    if working < 1 { return WeekRIR(4) }
                    return working <= 4 ? l.early : l.late
                }
                let deloadSets = max(1, (l.sets + 1) / 2)
                return ProgramExerciseTemplate(
                    id: "d\(d + 1)_s\(s + 1)", order: s + 1, exerciseId: exerciseIds[d][s],
                    priority: l.isAnchor ? .anchor : .standard, notes: nil,
                    prescriptions: [
                        WavePrescription(wave: .a, setMin: l.sets, setMax: l.sets, repMin: l.heavy.lowerBound, repMax: l.heavy.upperBound,
                                         targetRIRMin: l.early.min, targetRIRMax: l.early.max),
                        WavePrescription(wave: .b, setMin: l.sets, setMax: l.sets, repMin: l.moderate.lowerBound, repMax: l.moderate.upperBound,
                                         targetRIRMin: l.early.min, targetRIRMax: l.early.max),
                        WavePrescription(wave: .deload, setMin: deloadSets, setMax: deloadSets, repMin: l.moderate.lowerBound,
                                         repMax: l.moderate.upperBound, targetRIRMin: 4, targetRIRMax: 4),
                    ],
                    rirByWeek: rirByWeek)
            }
            return ProgramDayTemplate(id: "d\(d + 1)", dayNumber: d + 1, title: day.title, role: "Heavy / moderate wave", exerciseTemplates: slots)
        }
        return ProgramTemplate(id: id, name: name, totalWeeks: total, trainingDaysPerWeek: days.count, weekRules: rules, dayTemplates: dayTemplates)
    }
}
