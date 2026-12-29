import Foundation

/// A draft belongs to one editor and never touches the processing recipe
/// until the source fingerprint has been checked again at Save.
public struct ImageProtectionHistory: Sendable {
    private struct Draft: Equatable, Sendable {
        var regions: [ImageProtectionRectangle]
        var selected: UUID?
        var radius: Int
    }
    private var current: Draft
    private var past: [Draft] = []
    private var future: [Draft] = []

    public init(regions: [ImageProtectionRectangle] = [], radius: Int = 4) {
        var ids = Set<UUID>()
        var valid = [ImageProtectionRectangle]()
        for box in regions where box.isValid && ids.insert(box.id).inserted {
            valid.append(box)
            if valid.count == 32 { break }
        }
        current = Draft(regions: valid, selected: valid.first?.id,
                        radius: PhotoFidelityProcessor.featherRange.contains(radius) ? radius : 4)
    }

    public var regions: [ImageProtectionRectangle] { current.regions }
    public var radius: Int { current.radius }
    public var selected: UUID? {
        get { current.selected }
        set {
            if newValue == nil || current.regions.contains(where: { $0.id == newValue }) { current.selected = newValue }
        }
    }
    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    private mutating func change(_ body: (inout Draft) -> Void) {
        let old = current
        body(&current)
        guard current != old else { return }
        if past.count == 100 { past.removeFirst() }
        past.append(old)
        future.removeAll()
    }

    public mutating func setRadius(_ radius: Int) {
        guard PhotoFidelityProcessor.featherRange.contains(radius) else { return }
        change { $0.radius = radius }
    }

    public mutating func put(_ box: ImageProtectionRectangle) {
        guard box.isValid else { return }
        change { draft in
            if let index = draft.regions.firstIndex(where: { $0.id == box.id }) {
                draft.regions[index] = box
            } else {
                guard draft.regions.count < 32 else { return }
                draft.regions.append(box)
            }
            draft.selected = box.id
        }
    }

    public mutating func select(at point: CGPoint) {
        selected = current.regions.last { box in
            CGRect(x: box.x, y: box.y, width: box.width, height: box.height).contains(point)
        }?.id
    }

    public mutating func deleteSelected() {
        guard let selected else { return }
        change { draft in
            draft.regions.removeAll { $0.id == selected }
            draft.selected = draft.regions.last?.id
        }
    }

    public mutating func clear() {
        change { $0.regions.removeAll(); $0.selected = nil }
    }

    public mutating func undo() {
        guard let previous = past.popLast() else { return }
        future.append(current)
        current = previous
    }

    public mutating func redo() {
        guard let next = future.popLast() else { return }
        past.append(current)
        current = next
    }
}
