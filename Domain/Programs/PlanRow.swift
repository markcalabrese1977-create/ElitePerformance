import Foundation

/// One planned set of a `SessionItem`: the four parallel arrays read as one row. A nil field is a slot the item does not store
/// (the arrays are not always the same length), so reading and writing back changes nothing. A stored 0 stays 0: what it means is
/// left to the reader, as before.
struct PlanRow: Equatable {
    var load: Double?
    var reps: Int?
    var rir: Int?
    var role: String?

    var isTop: Bool { role == SessionItem.topRole }
}

/// The planned rows of one item. The adapter between `PlanRow` and the stored arrays; nothing else reads or writes them here.
struct PlanRows: Equatable {
    var rows: [PlanRow]
    /// False when the item stores no role array at all (nil, which is not the same as an empty one).
    var storesRoles: Bool

    init(_ item: SessionItem) {
        let loads = item.plannedLoadsBySet, reps = item.plannedRepsBySet, rirs = item.plannedRIRsBySet, roles = item.setRolesBySet
        let count = max(loads.count, reps.count, rirs.count, roles?.count ?? 0)
        rows = (0..<count).map { i in
            PlanRow(load: loads.indices.contains(i) ? loads[i] : nil,
                    reps: reps.indices.contains(i) ? reps[i] : nil,
                    rir: rirs.indices.contains(i) ? rirs[i] : nil,
                    role: roles.flatMap { $0.indices.contains(i) ? $0[i] : nil })
        }
        storesRoles = roles != nil
    }

    func write(to item: SessionItem) {
        item.plannedLoadsBySet = rows.compactMap(\.load)
        item.plannedRepsBySet = rows.compactMap(\.reps)
        item.plannedRIRsBySet = rows.compactMap(\.rir)
        item.setRolesBySet = storesRoles ? rows.compactMap(\.role) : nil
    }
}
