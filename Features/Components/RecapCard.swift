import SwiftUI

/// The one card shape every recap screen uses: full width, contents aligned leading, so every card starts at the same
/// left edge whatever its content (a narrow card used to sit centred in the scroll view).
extension View {
    func recapCardFrame() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The single Duration a recap shows. Apple Health's workout duration when a workout is linked; otherwise the app's own
/// (first logged set to completion), and nothing at all when that is missing or under five minutes (a number that short
/// is a misleading one).
enum RecapDuration {
    static let minimumAppSeconds: Double = 5 * 60

    struct Line: Equatable {
        let label: String
        let seconds: Double
    }

    static func line(healthLinked: Bool, healthSeconds: Double, appSeconds: Double?) -> Line? {
        if healthLinked, healthSeconds > 0 { return Line(label: "Duration (Apple Health)", seconds: healthSeconds) }
        if let app = appSeconds, app >= minimumAppSeconds { return Line(label: "Duration (from first set)", seconds: app) }
        return nil
    }

    /// m:ss, or h:mm:ss from an hour up.
    static func text(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}


/// "vs last time" (see `SessionRecapComparison`): plain text, no colour coding, no arrows. At accessibility sizes every pair stacks
/// (label above value, the way the recap stats do) and every line wraps instead of truncating.
struct RecapComparisonCard: View {
    let comparison: SessionRecapComparison
    @Environment(\.dynamicTypeSize) private var typeSize

    @ViewBuilder
    private func pair(_ label: String, _ value: String) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(value).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(.subheadline)
            }
        }
    }

    var body: some View {
        let c = comparison
        VStack(alignment: .leading, spacing: 8) {
            Text(c.header)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("recapComparisonHeader")
            pair("Sets", "\(c.todaySets) (last \(c.lastSets))")
            Text(c.matchedLine)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("recapComparisonMatched")
            if let extra = c.extraLine {
                Text(extra)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let excludes = c.excludes {
                Text(excludes)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("recapComparisonExcludes")
            }
            if let context = c.context {
                Text(context)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("recapComparisonContext")
            }
            Divider()
            ForEach(c.lines) { line in
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.name).font(.body).fixedSize(horizontal: false, vertical: true)
                    Text("Today: \(line.today)").font(.caption).fixedSize(horizontal: false, vertical: true)
                    if let last = line.last {
                        Text("Last: \(last)").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if line.delta != line.today {
                        Text(line.delta).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .padding()
        .recapCardFrame()
        .background(RoundedRectangle(cornerRadius: 20).fill(Color(.systemBackground)))
        .accessibilityIdentifier("recapComparisonCard")
    }
}
