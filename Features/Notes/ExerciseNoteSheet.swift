import SwiftUI
import SwiftData

struct ExerciseNoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let exerciseId: String
    let exerciseName: String
    let onClose: () -> Void

    @Query private var allNotes: [ExerciseNote]
    @Query private var profiles: [UserProfile]

    @State private var text: String = ""
    @State private var confirmClear = false

    // Max-load confirmation, shown INLINE in this sheet (a second sheet cannot present from inside a sheet that
    // is being dismissed: "view is not in the window hierarchy").
    @State private var clampPlan: SessionItemEditService.MaxLoadPlan?
    @State private var clampError: String?
    /// The max the prompt was already offered for: each max is offered once, whatever the answer.
    @State private var offeredCap: Double?

    private var existingNote: ExerciseNote? {
        allNotes.first(where: { $0.exerciseId == exerciseId })
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let profile = profiles.first {
                    Toggle(isOn: Binding(
                        get: { profile.isProgressionExempt(exerciseId: exerciseId) },
                        set: { newValue in
                            profile.setProgressionExempt(newValue, exerciseId: exerciseId)
                            try? modelContext.save()
                        }
                    )) {
                        Text("Fixed load: never auto-increase")
                            .font(.subheadline)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 12)

                    MaxLoadRow(
                        profile: profile,
                        exerciseId: exerciseId,
                        onCommitted: { _ = offerClampIfNeeded() },
                        onCleared: { offeredCap = nil; clampPlan = nil; clampError = nil }
                    )
                    LoadStepRow(profile: profile, exerciseId: exerciseId)
                    LoadBaseRow(profile: profile, exerciseId: exerciseId)

                    if let plan = clampPlan {
                        MaxLoadClampPrompt(
                            plan: plan, errorMessage: clampError,
                            onConfirm: confirmClamp,
                            onKeep: { clampPlan = nil; clampError = nil }
                        )
                    }

                    Divider().padding(.top, 8)
                }

                Text("Exercise note — shows every time you do this lift.")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                TextEditor(text: $text)
                    .padding(12)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text("Exercise note — shows every time you do this lift.")
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 17).padding(.top, 20)
                                .allowsHitTesting(false)
                        }
                    }

                Divider()
            }
            .navigationTitle(exerciseName)
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDismissal()   // the note editor, max load and load step fields have no usable Return key
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        closeOrOffer()
                    }
                }

                ToolbarItemGroup(placement: .confirmationAction) {
                    Button("Clear") {
                        confirmClear = true
                    }

                    Button("Save") {
                        saveNote()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                loadNote()
            }
            .confirmationDialog("Clear this note?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear note", role: .destructive) { clearNote() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("The note for \(exerciseName) is deleted. This cannot be undone.")
            }
        }
    }

    private func loadNote() {
        if let existingNote {
            text = existingNote.note
            return
        }

        // Fallback bridge from legacy UserDefaults store
        text = ExerciseNotesStore.load(exerciseId: exerciseId)
    }

    private func saveNote() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            clearNote()
            return
        }

        if let existingNote {
            existingNote.note = trimmed
            existingNote.updatedAt = Date()
        } else {
            let newNote = ExerciseNote(
                exerciseId: exerciseId,
                note: trimmed
            )
            modelContext.insert(newNote)
        }

        // Optional bridge cleanup: remove old local copy once migrated
        ExerciseNotesStore.clear(exerciseId: exerciseId)

        do {
            try modelContext.save()
        } catch {
            print("⚠️ Failed to save exercise note: \(error)")
        }

        closeOrOffer()
    }

    private func clearNote() {
        if let existingNote {
            modelContext.delete(existingNote)
        }

        ExerciseNotesStore.clear(exerciseId: exerciseId)

        do {
            try modelContext.save()
        } catch {
            print("⚠️ Failed to clear exercise note: \(error)")
        }

        closeOrOffer()
    }

    /// Leaving the sheet: if planned loads above the max remain and this max has not been offered yet, show the
    /// confirmation here instead of closing (the next Close leaves). Otherwise close.
    private func closeOrOffer() {
        if offerClampIfNeeded() { return }
        onClose()
    }

    /// Plans the clamp for the saved max and, when it has work to do and this max was not offered before, shows it.
    /// Returns true when the prompt was just shown.
    private func offerClampIfNeeded() -> Bool {
        guard let profile = profiles.first,
              let cap = UserProfile.effectiveMaxLoad(for: exerciseId, profile: profile),
              offeredCap != cap else { return false }
        let found = SessionItemEditService.planClampToMax(
            meso: SessionItemEditService.activeMeso(in: modelContext), exerciseId: exerciseId, max: cap
        )
        guard found.isApplicable else { return false }
        offeredCap = cap
        clampError = nil
        clampPlan = found
        return true
    }

    private func confirmClamp() {
        guard let plan = clampPlan else { return }
        do {
            try SessionItemEditService.applyClampToMax(plan, in: modelContext)
            clampPlan = nil
            clampError = nil
        } catch {
            clampError = "Nothing was changed: \(error)"
        }
    }
}


/// "Max load" under the Fixed load toggle: an optional per-exercise cap on the loads the plan writes. The owning
/// sheet is told when the field is committed (return or focus lost) so it can offer to lower planned loads.
private struct MaxLoadRow: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.loadUnit) private var unit
    let profile: UserProfile
    let exerciseId: String
    let onCommitted: () -> Void
    let onCleared: () -> Void

    @State private var text: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Max load")
                    .font(.subheadline)
                Spacer()
                TextField("None", text: $text)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .selectsAllOnFocus()
                    .onChange(of: unit) { _, newUnit in
                if let cap = profile.maxLoad(for: exerciseId) { text = LoadFormatter(unit: newUnit).number(cap) }
            }
            .onChange(of: text) { _, newValue in commit(newValue) }
                    .onChange(of: focused) { _, isFocused in if !isFocused { onCommitted() } }
                    .onSubmit { onCommitted() }
                if !text.isEmpty {
                    Button {
                        text = ""
                        profile.setMaxLoad(nil, exerciseId: exerciseId)
                        try? modelContext.save()
                        onCleared()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear max load")
                }
            }
            Text("The plan never writes a heavier load; once you reach it, progress with reps or tempo.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .onAppear {
            if let cap = profile.maxLoad(for: exerciseId) {
                text = LoadFormatter(unit: unit).number(cap)
            }
        }
    }

    private func commit(_ raw: String) {
        // Typed in the lifter's unit, stored lb. Text that shows the stored max as it is (a kg lifter's 220.46 lb
        // reads "100") is no edit: nothing is written, so the stored value never drifts.
        switch LoadInput.maxLoadWrite(raw, unit: unit, current: profile.maxLoad(for: exerciseId)) {
        case .set(let v): profile.setMaxLoad(v, exerciseId: exerciseId)
        case .clear: profile.setMaxLoad(nil, exerciseId: exerciseId)   // empty or unreadable clears the max, as before
        case .none: return
        }
        try? modelContext.save()
    }
}

/// The confirmation, inline in the note sheet: what will be lowered, then Set to max / Keep plan.
private struct MaxLoadClampPrompt: View {
    @Environment(\.loadUnit) private var unit
    let plan: SessionItemEditService.MaxLoadPlan
    let errorMessage: String?
    let onConfirm: () -> Void
    let onKeep: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Lower planned loads?")
                .font(.subheadline.weight(.semibold))
            Text(SessionItemEditService.clampPreviewText(count: plan.targets.count, max: plan.max, unit: unit))
                .font(.footnote)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(plan.targets.enumerated()), id: \.offset) { _, t in
                        HStack(alignment: .firstTextBaseline) {
                            Text(t.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day())
                                .font(.caption.weight(.semibold))
                            Text(t.detail(max: plan.max, unit: unit)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 130)
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Keep plan", action: onKeep)
                    .buttonStyle(.bordered)
                Spacer()
                Button("Set to max", action: onConfirm)
                    .buttonStyle(.borderedProminent)
            }
            Text("Unchanged: completed and started sessions, loads at or below the max. Plans you edited are lowered too (marked), and stay marked as edited.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}


/// "Load step": an optional per-exercise step (in the lifter's unit). One earned increase adds this much and the plan rounds
/// to it for this lift. Empty = the default load step from Settings. Stored on the profile like the max load.
private struct LoadStepRow: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.loadUnit) private var unit
    let profile: UserProfile
    let exerciseId: String

    @State private var text: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Load step")
                    .font(.subheadline)
                Spacer()
                TextField(LoadFormatter(unit: unit).number(profile.minLoadIncrement), text: $text)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90)
                    .textFieldStyle(.roundedBorder)
                    .selectsAllOnFocus()
                    .onChange(of: text) { _, newValue in commit(newValue) }
                Text(unit.label).foregroundStyle(.secondary)
                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear load step")
                }
            }
            Text("Empty uses your default load step (Settings). A step set here wins for this lift only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .onAppear {
            if let own = UserProfile.loadStepOverride(for: exerciseId, profile: profile) { text = LoadFormatter(unit: unit).number(own) }
        }
    }

    private func commit(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if trimmed.isEmpty { profile.setLoadStep(nil, exerciseId: exerciseId) }
        else if let v = Double(trimmed), v > 0 { profile.setLoadStep(v, exerciseId: exerciseId) }
        else { return }
        try? modelContext.save()
    }
}


/// "Base weight": what the empty rig of this lift weighs (a Smith bar, 31 lb). Plan-written loads of the lift then land on the base plus
/// a whole number of steps, so they can be loaded. Empty = no base (plain steps from zero). Stored on the profile like the load step.
private struct LoadBaseRow: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.loadUnit) private var unit
    let profile: UserProfile
    let exerciseId: String

    @State private var text: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Base weight")
                    .font(.subheadline)
                Spacer()
                TextField("0", text: $text)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90)
                    .textFieldStyle(.roundedBorder)
                    .selectsAllOnFocus()
                    .onChange(of: text) { _, newValue in commit(newValue) }
                Text(unit.label).foregroundStyle(.secondary)
            }
            Text("The empty bar or rig (a Smith bar is 31 lb). Loads the plan writes for this lift are the base plus whole steps. Empty means none.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .onAppear {
            let own = UserProfile.loadBase(for: exerciseId, profile: profile)
            if own > 0 { text = LoadFormatter(unit: unit).number(own) }
        }
    }

    private func commit(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if trimmed.isEmpty { profile.setLoadBase(nil, exerciseId: exerciseId) }
        else if let v = Double(trimmed), v >= 0 { profile.setLoadBase(v, exerciseId: exerciseId) }
        else { return }
        try? modelContext.save()
    }
}
