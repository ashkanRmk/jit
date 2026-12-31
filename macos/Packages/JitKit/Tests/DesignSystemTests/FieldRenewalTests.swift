import AppKit
import Testing

@testable import DesignSystem

/// Which heights of a text field are left over from another font (`FieldRenewal`).
@MainActor @Suite struct FieldRenewalTests {
    private typealias Field = FieldRenewal.Field

    /// Whether a field 200 points wide may be that high at this zoom.
    private func fits(_ height: CGFloat, _ field: Field, zoom: CGFloat = 1) -> Bool {
        field.fits(CGSize(width: 200 * zoom, height: height), font: .systemFont(ofSize: 13 * zoom))
    }

    @Test func oneLine() {
        #expect(fits(16, Field()))
        for height in [11, 12, 19, 32] as [CGFloat] { #expect(!fits(height, Field())) }
    }

    /// 76 points is the height of 125 %, which moved the commit panel up by 12.
    @Test func anEmptyFieldOfFourLines() {
        let field = Field(lines: 4...10)
        #expect(fits(64, field))
        for height in [48, 76, 80, 92] as [CGFloat] { #expect(!fits(height, field)) }
        #expect(!fits(52, field, zoom: 0.8), "The height of 90 %, and of four lines of text at 80 %")
    }

    /// At 150 % a line of text is 24 points high, and six of them at 125 % are as high as five.
    @Test func severalLinesOfText() {
        let field = Field(text: "1\n2\n3\n4\n5\n6", lines: 4...10)
        #expect(fits(96, field) && fits(108, field, zoom: 1.1) && fits(144, field, zoom: 1.5))
        #expect(!fits(80, field) && !fits(120, field, zoom: 1.5))
        #expect(fits(112, Field(text: field.text + "\n", lines: 4...10)), "An empty last line is shown too")
        #expect(fits(64, Field(text: "1", lines: 4...10)))
        #expect(fits(160, Field(text: String(repeating: "\n", count: 5000), lines: 4...10)))
    }

    @Test func aTextThatWraps() {
        // About three lines and a half.
        let field = Field(text: String(repeating: "word ", count: 24), lines: 1...10)
        let fitting = (1...10).filter { fits(CGFloat($0) * 16, field) }
        #expect(fitting.count == 1 && (3...5).contains(fitting[0]), "\(fitting)")
    }

    private func renew(_ renewal: inout FieldRenewal, height: CGFloat, zoom: CGFloat = 1) -> Bool {
        renewal.renew(
            size: CGSize(width: 200, height: height), field: Field(), font: .systemFont(ofSize: 13), zoom: zoom,
            in: nil)
    }

    @Test func aFieldGetsAnotherFontOnlyAtThatZoom() throws {
        var renewal = FieldRenewal()
        #expect(renewal.font(at: 1, in: nil) == nil)
        let isRenewed = renew(&renewal, height: 19)
        #expect(isRenewed)
        let font = try #require(renewal.font(at: 1, in: nil))
        #expect(abs(font.pointSize - 13) < 0.0001 && font.fontName == NSFont.systemFont(ofSize: 13).fontName)
        #expect(renewal.font(at: 1.25, in: nil) == nil)
        let isRenewedAgain = renew(&renewal, height: 16)
        #expect(!isRenewedAgain)
        #expect(renewal.font(at: 1, in: nil) === font, "It stays in use")
    }

    /// The height is remembered by the font's address: a font at the address of the last one changes nothing.
    @Test func everyTryHasAFontOfItsOwn() throws {
        var renewal = FieldRenewal()
        var addresses: Set<ObjectIdentifier> = []
        for _ in 0..<8 {
            let isRenewed = renew(&renewal, height: 19)
            #expect(isRenewed)
            addresses.insert(ObjectIdentifier(try #require(renewal.font(at: 1, in: nil))))
        }
        #expect(addresses.count == 8)
    }

    /// A field that is higher for a reason of its own must not be measured for ever, but again after the next zoom.
    @Test func itGivesUpUntilTheNextZoom() {
        var renewal = FieldRenewal()
        #expect((0..<100).map { _ in renew(&renewal, height: 40) }.count { $0 } == 8)
        renewal.startOver()
        #expect((0..<100).map { _ in renew(&renewal, height: 40) }.count { $0 } == 8)
    }
}
