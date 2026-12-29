import SwiftUI
import SwiftData
import Combine
import CoreData

/// "Something that was saved may change what a screen shows": posted once per run-loop turn, after the save. SwiftData saves through
/// Core Data, so the Core Data notification covers every context, autosave included.
final class DataChanges {
    static let shared = DataChanges()

    let changed = PassthroughSubject<Void, Never>()
    private var pending = false
    private var isQuiet = false
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { [weak self] _ in
            self?.schedule()
        }
    }

    /// A save, made on the main thread inside `body`, that no other screen needs to hear of.
    func quietly(_ body: () throws -> Void) rethrows {
        isQuiet = true
        defer { isQuiet = false }
        try body()
    }

    private func schedule() {
        if Thread.isMainThread && isQuiet { return }
        DispatchQueue.main.async { [self] in
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [self] in pending = false; changed.send() }
        }
    }
}

/// How often each screen's derived data was computed. Read by the gate's guard (no timing involved).
@MainActor enum RecomputeCounter {
    /// By the store a screen reads, so only the screens of one store are counted together.
    private static var counts: [ObjectIdentifier: [String: Int]] = [:]
    static func count(_ name: String, _ context: ModelContext) { counts[ObjectIdentifier(context.container), default: [:]][name, default: 0] += 1 }
    static func counts(for container: ModelContainer) -> [String: Int] { counts[ObjectIdentifier(container)] ?? [:] }
    static func reset() { counts = [:] }
}

/// A screen's derived data: computed when the screen appears with stale data and when the data changes while it shows. A screen that is
/// not showing only marks itself stale.
@MainActor final class TabData<Value>: ObservableObject {
    @Published private(set) var value: Value?
    private var showing = false
    private var stale = true
    private var computedFor: AnyHashable?
    private var compute: (() -> Value)?

    private func key(_ inputs: AnyHashable) -> AnyHashable { AnyHashable([AnyHashable(Calendar.current.startOfDay(for: Date())), inputs]) }

    func appear(inputs: AnyHashable, _ compute: @escaping () -> Value) {
        showing = true
        self.compute = compute
        if stale || computedFor != key(inputs) { run(inputs: inputs) }
    }

    func disappear() { showing = false }

    /// New inputs (the unit, the block start) or a new day while showing; while hidden, the next appearance sees them.
    func refresh(inputs: AnyHashable, _ compute: @escaping () -> Value) {
        self.compute = compute
        if showing, stale || computedFor != key(inputs) { run(inputs: inputs) }
    }

    func dataChanged(inputs: AnyHashable) {
        stale = true
        if showing { run(inputs: inputs) }
    }

    private func run(inputs: AnyHashable) {
        guard let compute else { return }
        computedFor = key(inputs)
        stale = false
        value = compute()
    }
}

private struct ComputesTabData<Value>: ViewModifier {
    @ObservedObject var data: TabData<Value>
    let inputs: AnyHashable
    let compute: () -> Value
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear { data.appear(inputs: inputs, compute) }
            .onDisappear { data.disappear() }
            .onReceive(DataChanges.shared.changed) { data.dataChanged(inputs: inputs) }
            // The two-value forms: their closures see the view as it is now, so `compute` reads the new unit.
            .onChange(of: inputs) { _, now in data.refresh(inputs: now, compute) }
            .onChange(of: scenePhase) { _, phase in if phase == .active { data.refresh(inputs: inputs, compute) } }
    }
}

extension View {
    /// Keeps `data` computed for this screen: see `TabData`. `inputs` are what the result depends on besides the store.
    func computes<Value>(_ data: TabData<Value>, inputs: some Hashable = 0, _ compute: @escaping () -> Value) -> some View {
        modifier(ComputesTabData(data: data, inputs: AnyHashable(inputs), compute: compute))
    }
}
