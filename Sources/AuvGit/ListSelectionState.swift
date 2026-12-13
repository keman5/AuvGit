import SwiftUI

/// Context-menu and double-click actions target the primary selection when it
/// is part of the multi-selection, never an arbitrary `Set` element.
enum HistoryContextTarget {
    static func resolve<ID: Comparable>(selected: Set<ID>, primary: ID?) -> ID? {
        if let primary, selected.contains(primary) { return primary }
        return selected.sorted().first
    }
}

/// Keeps a range selected while a single item drives the existing detail pane.
/// An external navigation change replaces the range; ordinary redraws do not.
struct ListSelectionState<ID: Hashable & Sendable>: Equatable, Sendable {
    private(set) var ids: Set<ID> = []
    private(set) var primary: ID?
    private var anchor: ID?
    private struct DetailRequest: Equatable, Sendable {
        let id = UUID()
        let previous: ID?
    }
    private var detailRequest: DetailRequest?

    mutating func synchronizePrimaryForDetails(_ id: ID?) { primary = id }

    private func isAwaitingDetail(_ external: ID?) -> Bool {
        guard let detailRequest else { return false }
        return detailRequest.previous == external
    }

    func selected(primary external: ID?, orderedIDs: [ID]) -> Set<ID> {
        let available = Set(orderedIDs)
        if external != primary, !isAwaitingDetail(external) {
            return external.map { available.contains($0) ? [$0] : [] } ?? []
        }
        return ids.intersection(available)
    }

    mutating func synchronize(primary external: ID?, orderedIDs: [ID]) {
        let next = selected(primary: external, orderedIDs: orderedIDs)
        ids = next
        if !isAwaitingDetail(external) {
            if external != primary { anchor = external }
            primary = external
            detailRequest = nil
        }
        if let anchor, !orderedIDs.contains(anchor) { self.anchor = nil }
    }

    @discardableResult
    mutating func select(_ proposed: Set<ID>, orderedIDs: [ID], preferred: ID? = nil) -> ID? {
        let next = proposed.intersection(Set(orderedIDs))
        let added = orderedIDs.filter { next.contains($0) && !ids.contains($0) }
        let above = primary.flatMap { orderedIDs.firstIndex(of: $0) }.map { index in
            added.first.flatMap { orderedIDs.firstIndex(of: $0) }.map { $0 < index } ?? false
        } ?? false
        let candidate = preferred.flatMap { next.contains($0) ? $0 : nil }
            ?? (above ? added.first : added.last)
            ?? primary.flatMap { next.contains($0) ? $0 : nil }
            ?? orderedIDs.first(where: next.contains)
        ids = next; primary = candidate
        if next.count == 1 { anchor = candidate }
        return candidate
    }

    mutating func click(_ id: ID, shift: Bool, command: Bool, orderedIDs: [ID]) {
        guard let index = orderedIDs.firstIndex(of: id) else { return }
        if shift, let anchor = anchor ?? primary, let start = orderedIDs.firstIndex(of: anchor) {
            let range = Set(orderedIDs[min(start, index)...max(start, index)])
            select(command ? ids.union(range) : range, orderedIDs: orderedIDs, preferred: id)
        } else if command {
            var next = ids
            if !next.insert(id).inserted { next.remove(id) }
            select(next, orderedIDs: orderedIDs, preferred: id)
            anchor = id
        } else {
            select([id], orderedIDs: orderedIDs, preferred: id)
            anchor = id
        }
    }

    static func binding(_ state: Binding<Self>, primary: Binding<ID?>, orderedIDs: [ID]) -> Binding<Set<ID>> {
        Binding(get: { state.wrappedValue.selected(primary: primary.wrappedValue, orderedIDs: orderedIDs) }, set: { ids in
            var value = state.wrappedValue
            let external = primary.wrappedValue
            value.synchronize(primary: external, orderedIDs: orderedIDs)
            let selected = value.select(ids, orderedIDs: orderedIDs)
            let request = selected == external ? nil : DetailRequest(previous: external)
            value.detailRequest = request
            if state.wrappedValue != value { state.wrappedValue = value }
            guard let request else { return }
            // SwiftUI can call a List's selection setter while reconciling rows.
            // Publish detail changes after that update, keeping the range intact
            // until the detail catches up and rejecting superseded selections.
            DispatchQueue.main.async {
                guard state.wrappedValue.detailRequest?.id == request.id else { return }
                if primary.wrappedValue == request.previous { primary.wrappedValue = selected }
                var current = state.wrappedValue
                guard current.detailRequest?.id == request.id else { return }
                current.synchronize(primary: primary.wrappedValue, orderedIDs: orderedIDs)
                if state.wrappedValue != current { state.wrappedValue = current }
            }
        })
    }
}
