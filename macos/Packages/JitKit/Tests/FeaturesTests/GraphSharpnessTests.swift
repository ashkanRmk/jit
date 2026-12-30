import AppKit
import DesignSystem
import GitCore
import Services
import Testing

@testable import Features

/// The graph draws its discs, bars and author pictures itself, so a layer of the right size can still hold a
/// blurred picture (`SharpnessAudit` cannot see it). These tests look at the pixels.
@MainActor @Suite(.serialized) struct GraphSharpnessTests {
    /// What the cell draws, one byte per channel (RGBA), for each device pixel of the zoomed workspace.
    struct Pixels {
        let width: Int, height: Int
        let bytes: [UInt8]
        subscript(x: Int, y: Int) -> [UInt8] { Array(bytes[(y * width + x) * 4..<(y * width + x) * 4 + 4]) }

        @MainActor init(_ view: NSView) throws {
            let scale = view.devicePixelsPerPoint
            width = Int((view.bounds.width * scale).rounded())
            height = Int((view.bounds.height * scale).rounded())
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(
                CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: scale, y: scale)
            // Top row first, like the flipped view.
            context.translateBy(x: 0, y: view.bounds.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            view.draw(view.bounds)
            let data = try #require(context.data)
            bytes = Array(UnsafeRawBufferPointer(start: data, count: width * height * 4))
        }
    }

    /// Left half black, right half white: any resampling greys the seam.
    static func picture() throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: 96, height: 96, bitsPerComponent: 8, bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 96))
        return try #require(context.makeImage())
    }

    @Test(arguments: [Density.compact, .comfortable]) func discsBarsAndPicturesAreSharp(_ density: Density) throws {
        _ = NSApplication.shared
        let style = GraphStyle(density: density)
        _ = style.update(appearance: try #require(NSAppearance(named: .darkAqua)))
        let picture = try Self.picture()
        style.photo = { _ in picture }
        let metrics = style.metrics
        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 600))
        let viewport = WorkspaceZoomView()
        viewport.documentView = canvas
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1500, height: 1000), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.contentView = viewport
        let cell = GraphCellView(frame: .zero)
        canvas.addSubview(cell)
        cell.style = style
        cell.content = .flat(isMerge: false, color: 0, NodeDecor(initials: "AB", email: "a@example.invalid"))
        for level in PreferencesStore.ZoomLevel.allCases {
            viewport.setZoom(CGFloat(level.factor))
            _ = style.update(appearance: try #require(NSAppearance(named: .aqua)))
            _ = style.update(appearance: try #require(NSAppearance(named: .darkAqua)))
            // Between two pixels, as a table places it.
            cell.frame = NSRect(x: 100.333, y: 40.2, width: 120, height: canvas.pixelAligned(metrics.rowHeight))
            let scale = cell.devicePixelsPerPoint
            for edge in [cell.frame.minX, cell.frame.minY, cell.frame.maxX, cell.frame.maxY] {
                #expect(abs(edge * scale - (edge * scale).rounded()) < 0.001, "cell at \(level)")
            }
            let geometry = GraphPixels(metrics, height: cell.bounds.height, scale: scale)
            let drawn = try Pixels(cell)
            let diameter = Int((geometry.nodeDiameter * scale).rounded())
            let left = Int(((geometry.center(metrics.laneX(0)) - geometry.nodeDiameter / 2) * scale).rounded())
            let top = Int(((geometry.mid - geometry.nodeDiameter / 2) * scale).rounded())

            // The band behind the row: full strength from its first to its last pixel row, nothing around it.
            let column = left + diameter + 4
            for y in 0..<drawn.height {
                let expected = y >= top && y < top + diameter ? drawn[column, top + diameter / 2] : [0, 0, 0, 0]
                #expect(drawn[column, y] == expected, "band row \(y) at \(level)")
            }

            // The picture is on screen exactly as it was rendered: one image pixel per device pixel.
            let key = GraphStyle.AvatarKey(
                initials: "AB", authorSlot: 0, laneSlot: 0, diameter: geometry.nodeDiameter, ring: geometry.nodeRing,
                scale: scale, photo: ObjectIdentifier(picture))
            #expect(style.cachedAvatarCount == 1)
            let image = try #require(style.avatar(key, photo: picture))
            #expect(style.cachedAvatarCount == 1, "the cell asked for another size at \(level)")
            #expect(image.width == diameter && image.height == diameter)
            let row = top + diameter / 2
            let ring = Int((geometry.nodeRing * scale).rounded())
            let greys = (left + ring + 1..<left + diameter - ring - 1).filter {
                let value = drawn[$0, row][0]
                return value > 40 && value < 215
            }
            #expect(greys.count <= 1, "the seam of the picture is \(greys.count) pixels wide at \(level)")
        }
    }
}
