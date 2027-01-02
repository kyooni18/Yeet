import Foundation
import YeetCore

/// The screen cells a dialog row covers, so the app can light what the pointer is over.
public struct DialogPointerTarget: Equatable, Sendable {
    public let row: Int
    public let columns: Range<Int>

    public init(row: Int, columns: Range<Int>) {
        self.row = row
        self.columns = columns
    }
}

extension ScreenLine.Style {
    /// A dialog row under the pointer: a raised surface, quieter than the selected row, so hover and selection stay
    /// distinct states (CONTROL-02).
    static let hover = ScreenLine.Style(on: .raised)
}
