import SwiftUI
import SwiftData
import Combine
import CoreData

/// "Something that was saved may change what a screen shows": posted once per run-loop turn, after the save, to the screens of the
/// store that saved. SwiftData saves through Core Data, so the Core Data notification covers every context, autosave included.
final class DataChanges {
    static let shared = DataChanges()

    /// The stores that saved, by their identifiers. Empty: not known, so every screen reads again.
    private let changed = PassthroughSubject<Set<String>, Never>()
    private var pending = false
    private var saved: Set<String> = []
    private var unknown = false
    private var isQuiet = false
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { [weak self] note in
            self?.schedule(Self.stores(savedBy: note))
        }
    }

    /// Counts of the saves a screen would hear of, and of `announce`, taken at once on the saving thread: what something kept outside
    /// a screen compares to know it is current. By store, so a save elsewhere leaves it current.
    private var saves = 0
    private var everyStoreSaves = 0                  // announcements, and saves that did not say which store
    private var storeSaves: [String: Int] = [:]
    private let generationLock = NSLock()
    private func advance(_ stores: Set<String>) {
        generationLock.lock(); defer { generationLock.unlock() }
        saves += 1
        if stores.isEmpty { everyStoreSaves += 1 }
        for store in stores { storeSaves[store, default: 0] += 1 }
    }

    /// Goes up with every save into `container`'s store and every announcement. A store with no identifier to read goes by every save,
    /// as a negative number, so it never equals a count by store.
    @MainActor func generation(of container: ModelContainer) -> Int {
        let own = StoreIdentity.of(container)
        generationLock.lock(); defer { generationLock.unlock() }
        guard case .identifier(let id) = own else { return -1 - saves }
        return everyStoreSaves + storeSaves[id, default: 0]
    }

    /// The stores a did-save notification wrote to.
    static func stores(savedBy note: Notification) -> Set<String> {
        let stores = (note.object as? NSManagedObjectContext)?.persistentStoreCoordinator?.persistentStores
        return Set((stores ?? []).compactMap(\.identifier))
    }

    /// A save, made on the main thread inside `body`, that no other screen needs to hear of.
    func quietly(_ body: () throws -> Void) rethrows {
        isQuiet = true
        defer { isQuiet = false }
        try body()
    }

    /// Something a screen shows changed without a save (a setting kept outside the store).
    func announce() { advance([]); changed.send([]) }

    /// The saves of `container`'s own store, and no other's.
    @MainActor func changes(of container: ModelContainer) -> AnyPublisher<Void, Never> {
        _ = StoreIdentity.of(container)     // read while the store still has rows: a save may remove the last one
        return changed
            .filter { [weak container] stores in MainActor.assumeIsolated { container.map { StoreIdentity.saved(stores, includes: $0) } ?? false } }
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    private func schedule(_ stores: Set<String>) {
        if Thread.isMainThread && isQuiet { return }
        advance(stores)
        DispatchQueue.main.async { [self] in
            saved.formUnion(stores)
            if stores.isEmpty { unknown = true }
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [self] in
                let out = unknown ? [] : saved
                pending = false; saved = []; unknown = false
                changed.send(out)
            }
        }
    }
}

/// The identifier of a container's store, as its rows name it (`PersistentIdentifier`) and as a save names it.
@MainActor enum StoreIdentity {
    private static let cache = NSMapTable<ModelContainer, NSString>.weakToStrongObjects()

    static func saved(_ stores: Set<String>, includes container: ModelContainer) -> Bool {
        if stores.isEmpty { return true }
        switch of(container) {
        case .identifier(let own): return stores.contains(own)
        case .noRows:              return false     // a save into this store would have left rows, or been seen while it had some
        case .unreadable:          return true      // rows, but no identifier in them: read again rather than show old data
        }
    }

    enum Known: Equatable { case identifier(String), noRows, unreadable }

    static func of(_ container: ModelContainer) -> Known {
        if let known = cache.object(forKey: container) { return .identifier(known as String) }
        let context = ModelContext(container)
        for type in AppSchema.models {
            guard let row = (try? first(type, in: context)) ?? nil else { continue }
            guard let own = storeIdentifier(of: row) else { return .unreadable }
            cache.setObject(own as NSString, forKey: container)
            return .identifier(own)
        }
        return .noRows
    }

    private static func first<T: PersistentModel>(_ type: T.Type, in context: ModelContext) throws -> PersistentIdentifier? {
        var one = FetchDescriptor<T>()
        one.fetchLimit = 1
        return try context.fetchIdentifiers(one).first
    }

    /// `PersistentIdentifier` has no public accessor for it before iOS 18; its Codable form carries it.
    private static func storeIdentifier(of id: PersistentIdentifier) -> String? {
        struct Form: Decodable { struct Body: Decodable { let storeIdentifier: String }; let implementation: Body }
        guard let data = try? JSONEncoder().encode(id) else { return nil }
        return try? JSONDecoder().decode(Form.self, from: data).implementation.storeIdentifier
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
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .onAppear { data.appear(inputs: inputs, compute) }
            .onDisappear { data.disappear() }
            .onReceive(DataChanges.shared.changes(of: modelContext.container)) { data.dataChanged(inputs: inputs) }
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
