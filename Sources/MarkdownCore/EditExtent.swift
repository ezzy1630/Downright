import Foundation

/// The span covered by a run of storage edits, held as the text left alone at
/// each end so later edits need no reprojection of earlier ones.
public struct EditExtent: Sendable {
    private var prefix: Int
    private var suffix: Int
    private var delta: Int

    /// `edited` is the range after the edit, in text now `length` long.
    public init(edited: NSRange, delta: Int, length: Int) {
        prefix = edited.location
        suffix = length - edited.upperBound
        self.delta = delta
    }

    public func followed(by next: EditExtent) -> EditExtent {
        var merged = self
        merged.prefix = min(prefix, next.prefix)
        merged.suffix = min(suffix, next.suffix)
        merged.delta += next.delta
        return merged
    }

    /// The covered text, in the text now `length` long.
    public func inserted(in length: Int) -> NSRange {
        NSRange(location: prefix, length: max(0, length - prefix - suffix))
    }

    /// The same span before the first edit.
    public func replaced(in length: Int) -> NSRange {
        NSRange(location: prefix, length: max(0, length - delta - prefix - suffix))
    }
}
