import Foundation
import Testing

@testable import DesignSystem

@Suite struct PixelSwingTests {
    private let left = CGSize(width: 0.4, height: 0.4)
    private let right = CGSize(width: 0, height: 0.4)

    @Test func backAndForthInARowEnds() {
        var swing = PixelSwing()
        let moves = (0..<20).map { index in
            swing.isEndless(
                from: index.isMultiple(of: 2) ? left : right, to: index.isMultiple(of: 2) ? right : left, at: 0)
        }
        #expect(moves.firstIndex(of: true).map { $0 < 10 } == true)
        // The next real move counts again.
        let next = swing.isEndless(from: left, to: CGSize(width: 0.2, height: 0), at: 0)
        #expect(!next)
    }

    @Test func aPanelOpenedAndClosedManyTimesIsStillAligned() {
        var swing = PixelSwing()
        for index in 0..<40 {
            let isEven = index.isMultiple(of: 2)
            let ends = swing.isEndless(from: isEven ? left : right, to: isEven ? right : left, at: Double(index) * 0.3)
            #expect(!ends)
        }
    }

    @Test func aDividerBeingDraggedIsAlignedAllTheWay() {
        var swing = PixelSwing()
        for index in 0..<200 {
            let (from, to) = (CGFloat(index % 5) / 5, CGFloat((index + 1) % 5) / 5)
            let ends = swing.isEndless(from: CGSize(width: from, height: 0), to: CGSize(width: to, height: 0), at: 0)
            #expect(!ends)
        }
    }
}
