import Foundation

/// What a project's outline lists under each parent, worked out once for a plan: the open outline
/// (`Store.outlineChildren(of:showClosed: false)`) and the completed mirror (`Store.completedChildren`).
///
/// Asked item by item, each of those looked at the whole subtree of every child, so a window that worked
/// its outline rows out from the plan walked the plan again for every row, on its own thread, at every
/// drawing. Here every open item marks itself and the items above it as having open work, and every
/// closed one as having closed work, each walk stopping at an item already marked, so the whole plan is
/// looked at about once. It is made with the plan's other lists, off the window's thread.
public struct OutlineIndex: Sendable {
    private var open: [String: [Item]] = [:]
    private var completed: [String: [Item]] = [:]

    public init() {}

    public init(_ store: Store) {
        var withOpen = Set<String>(), withClosed = Set<String>()
        for item in store.items {
            // Up the parents, as `Store.subtree` goes down the children: an item is in the subtree of each
            // item it reaches. A cycle of parents ends at the first item already marked.
            var id: String? = item.id
            if item.status.isOpen {
                while let at = id, withOpen.insert(at).inserted { id = store.item(at)?.parent }
            } else {
                while let at = id, withClosed.insert(at).inserted { id = store.item(at)?.parent }
            }
        }
        // A partial plan can have children whose parent is missing.
        for item in store.items {
            guard let parent = item.parent, open[parent] == nil else { continue }
            let children = store.children(of: parent)
            open[parent] = children.filter { withOpen.contains($0.id) }
            completed[parent] = children.filter { withClosed.contains($0.id) }
        }
    }

    /// The open outline under `parent`: each child with open work in its subtree, itself included.
    public func openChildren(of parent: String) -> [Item] { open[parent] ?? [] }

    /// The completed mirror under `parent`: each child with closed work in its subtree, itself included.
    public func completedChildren(of parent: String) -> [Item] { completed[parent] ?? [] }
}
