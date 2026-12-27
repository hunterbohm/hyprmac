import Foundation

/// Where OmniWM's Dwindle tree (`omniwmctl query dwindle-tree`) puts each window. The `frame` a window query reports is
/// live, so it is mid-flight while windows animate; the tree already is what the last command made it.
enum DwindleTree {
    /// Width and height of the pretend workspace the frames below are laid out in.
    static let side: CGFloat = 10_000

    /// Each visible window's frame on a `side` by `side` workspace without gaps (Cocoa coordinates: larger y is higher).
    /// `nodes` is the tree in OmniWM's order: a split, then its first (left or lower) child, then its second. A tile with
    /// no visible window (its app is hidden, say) takes no room. nil when the tree doesn't hold exactly `visible`.
    static func frames(nodes: [[String: Any]], visible: Set<String>) -> [String: CGRect]? {
        var rest = nodes[...]
        /// The next subtree's windows, in a 1 by 1 square.
        func next() -> [String: CGRect]? {
            guard let node = rest.popFirst() else { return nil }
            if let members = node["members"] as? [String] {
                let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
                return Dictionary(members.filter(visible.contains).map { ($0, whole) }, uniquingKeysWith: { a, _ in a })
            }
            guard let orientation = node["orientation"] as? String, let ratio = (node["ratio"] as? NSNumber)?.doubleValue,
                  let first = next(), let second = next() else { return nil }
            if first.isEmpty || second.isEmpty { return first.isEmpty ? second : first }
            let share = CGFloat(ratio / 2)   // OmniWM's ratio runs from 0 to 2; 1 is an even split
            func part(_ f: CGRect, from start: CGFloat, size: CGFloat) -> CGRect {
                orientation == "horizontal"
                    ? CGRect(x: start + f.minX * size, y: f.minY, width: f.width * size, height: f.height)
                    : CGRect(x: f.minX, y: start + f.minY * size, width: f.width, height: f.height * size)
            }
            return first.mapValues { part($0, from: 0, size: share) }
                .merging(second.mapValues { part($0, from: share, size: 1 - share) }) { a, _ in a }
        }
        guard let found = next(), rest.isEmpty, Set(found.keys) == visible else { return nil }
        return found.mapValues { CGRect(x: $0.minX * side, y: $0.minY * side, width: $0.width * side, height: $0.height * side) }
    }

    /// A frame from `frames` as a part of a 1 by 1 square with y pointing down, for `Glide`.
    static func slot(_ frame: CGRect) -> CGRect {
        CGRect(x: frame.minX / side, y: 1 - frame.maxY / side, width: frame.width / side, height: frame.height / side)
    }
}
