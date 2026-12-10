// Features/Programs/ScheduledBlockSection.swift
import SwiftUI
import SwiftData

/// The Program tab's "Next block" rows: a block seeded ahead and waiting for its start day (`ScheduledBlockService`), the line that
/// says what happened when one started, and the "waiting" line when a started session holds it back.
struct ScheduledBlockSection: View {
    @Environment(\.modelContext) private var context
    @Query private var blocks: [MesoBlock]
    @State private var notice = ScheduledBlockService.pendingNotice
    @State private var confirmDiscard = false
    @State private var waiting: String?

    private var draft: MesoBlock? { blocks.filter { $0.status == .draft && !$0.isMaintenance && !$0.sessions.isEmpty }.min { $0.startDate < $1.startDate } }

    var body: some View {
        Group {
        if let waiting {
            Section { Text(waiting).font(.footnote).foregroundStyle(.orange) }
        }
        if let notice {
            Section {
                HStack(alignment: .top) {
                    Text(notice).font(.footnote)
                    Spacer()
                    Button("OK") { ScheduledBlockService.dismissNotice(); self.notice = nil }.font(.footnote)
                }
            }
        }
        if let d = draft {
            let sessions = d.sessions.sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Next block: \(d.name)").font(.headline)
                    Text("Starts \(d.startDate.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())) · \(sessions.count) sessions. Your current block runs until then; opening loads are recalculated that day, and what you edit here stays.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                NavigationLink("View and edit sessions") { ScheduledBlockSessionsView(block: d) }
                NavigationLink("Sets per muscle") { SetsPerMuscleView(block: d) }
                Button("Discard scheduled block", role: .destructive) { confirmDiscard = true }
            } header: { Text("Scheduled") }
            .confirmationDialog("Discard \(d.name)?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { ScheduledBlockService.discard(d, context: context) }
            } message: { Text("Nothing in it has been done. Your current block is not affected.") }
        }
        }
        .onAppear {
            let r = ScheduledBlockService.activateIfDue(context: context)
            if r.outcome == .waiting || r.outcome == .failed { waiting = r.notice } else { waiting = nil; if r.outcome == .activated { notice = r.notice } }
        }
    }
}

/// The scheduled block's sessions, week by week, each opening the same day screen the active block uses.
struct ScheduledBlockSessionsView: View {
    let block: MesoBlock
    var body: some View {
        let groups = Dictionary(grouping: block.sessions, by: \.weekIndex)
        List {
            ForEach(groups.keys.sorted(), id: \.self) { w in
                Section("Week \(w)") {
                    ForEach((groups[w] ?? []).sorted { $0.date < $1.date }, id: \.persistentModelID) { s in
                        NavigationLink {
                            ProgramDayDetailView(session: s)
                        } label: {
                            HStack {
                                Text(s.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                                Text(s.dayLabel ?? "Session").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(block.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
