/// The tab shown in the workbench: the session tab, the Files tab, or the diff tab at an index.
public enum TabPlace: Equatable, Sendable {
    case session
    case files
    case diff(Int)
}

/// The order and focus rules of the workbench tabs, as the Rust workbench applies them. The tabs run the session tab first,
/// the Files tab when it is open, then the diff tabs in the order the user left them. The session tab is pinned first and
/// cannot close.
public enum TabOrder {
    public static func places(diffCount: Int, hasFiles: Bool = false) -> [TabPlace] {
        [.session] + (hasFiles ? [.files] : []) + (0..<diffCount).map(TabPlace.diff)
    }

    /// The tab after `active`, or before it when `backwards`, wrapping at the ends.
    public static func cycled(from active: TabPlace, diffCount: Int, backwards: Bool, hasFiles: Bool = false) -> TabPlace {
        let places = places(diffCount: diffCount, hasFiles: hasFiles)
        let current = places.firstIndex(of: active) ?? 0
        let next = backwards ? (current + places.count - 1) % places.count : (current + 1) % places.count
        return places[next]
    }

    /// The diff index after moving `index` by `delta` places, held within the diff tabs.
    public static func moved(diff index: Int, by delta: Int, diffCount: Int) -> Int {
        min(max(index + delta, 0), diffCount - 1)
    }

    /// The tab that takes focus when the displayed `closed` tab closes: the tab at the same position, or the last one when
    /// the strip shrank. The session tab never closes. The diff index in the result refers to the strip without `closed`.
    public static func focusAfterClosing(_ closed: TabPlace, diffCount: Int, hasFiles: Bool = false) -> TabPlace {
        let places = places(diffCount: diffCount, hasFiles: hasFiles)
        guard let position = places.firstIndex(of: closed), position > 0 else { return .session }
        let remaining = places.filter { $0 != closed }
        let next = remaining[min(position, remaining.count - 1)]
        if case .diff(let closedIndex) = closed, case .diff(let nextIndex) = next, nextIndex > closedIndex {
            return .diff(nextIndex - 1)
        }
        return next
    }
}
