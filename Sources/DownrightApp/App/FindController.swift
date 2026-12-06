import AppKit

/// Owns find-bar and sibling-search state for one document window: the bar,
/// the find session, the selection scope, dismissal animation state, and the
/// sibling-search work queue. The controller keeps the query and presentation
/// behavior and reaches this state through computed forwards, so sibling
/// extensions see the same names they always did.
@MainActor
final class FindController {
    var bar: FindBarView?
    let session = FindSession()
    var selectionScope: NSRange?
    /// A closing find bar stays mounted until its material exit completes.
    /// Kept separate from `bar` so commands can reopen immediately without
    /// the old animation retiring the new bar.
    var exitingBar: FindBarView?
    var exitingInspector: SearchInspectorView?
    var exitGeneration = 0
    var refreshWorkItem: DispatchWorkItem?
    var queryWorkItem: DispatchWorkItem?

    var searchResults: SearchResultsPanelView?
    var searchInspector: SearchInspectorView?
    var siblingGeneration = 0
    let siblingQueue = DispatchQueue(
        label: "com.ezzy.downright.sibling-search",
        qos: .userInitiated
    )
    var siblingCancellation: SiblingSearchCancellationToken?
    var siblingRunner: SiblingSearchRunner = { query, urls, shouldCancel in
        SiblingSearch.search(query, in: urls, shouldCancel: shouldCancel)
    }
}
