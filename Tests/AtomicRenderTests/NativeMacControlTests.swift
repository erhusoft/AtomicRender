import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics

private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> (r: Int, g: Int, b: Int, a: Int) {
    let data = try #require(image.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let at = y * image.bytesPerRow + x * 4
    return (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]), Int(bytes[at + 3]))
}

/// The rows and columns where something was drawn.
private func inked(_ image: CGImage) throws -> (columns: ClosedRange<Int>, rows: ClosedRange<Int>)? {
    var xs: [Int] = [], ys: [Int] = []
    for y in 0..<image.height {
        for x in 0..<image.width where try pixel(image, x, y).a > 40 {
            xs.append(x)
            ys.append(y)
        }
    }
    guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return nil }
    return (x0...x1, y0...y1)
}

@MainActor @Suite(.serialized) struct NativeMacControlTests {
    private let renderer = NativeMacRenderer()
    private let rect = RenderRect(x: 10, y: 10, width: 65, height: 20)

    private func image(_ control: RenderControl) throws -> CGImage {
        try renderer.image(.init(commands: [.control(control, in: rect)]), width: 85, height: 40)
    }

    @Test func aPushButtonBezelFillsItsRectangle() throws {
        let image = try image(RenderControl(.pushButton))
        let ink = try #require(try inked(image))
        // The bezel covers the rectangle, give or take its edge, with a shadow of a point or so below.
        #expect(abs(ink.columns.lowerBound - 10) <= 1 && abs(ink.columns.upperBound - 74) <= 1)
        #expect(abs(ink.rows.lowerBound - 10) <= 1 && (30...32).contains(ink.rows.upperBound))
        let middle = try pixel(image, 40, 20)
        #expect(middle.r > 240 && middle.g > 240 && middle.b > 240 && middle.a > 240)
    }

    @Test func aCheckboxFillsItsBoxAndShowsItsState() throws {
        let box = RenderRect(x: 10, y: 10, width: 14, height: 14)
        func image(_ control: RenderControl) throws -> CGImage {
            try renderer.image(.init(commands: [.control(control, in: box)]), width: 40, height: 40)
        }
        let off = try image(RenderControl(.checkbox))
        let ink = try #require(try inked(off))
        #expect(abs(ink.columns.lowerBound - 10) <= 1 && abs(ink.columns.upperBound - 23) <= 1)
        #expect(abs(ink.rows.lowerBound - 10) <= 1 && abs(ink.rows.upperBound - 23) <= 1)
        func blue(_ image: CGImage) throws -> Int {
            try (10..<24).reduce(0) { count, y in
                try count + (10..<24).filter { x in let p = try pixel(image, x, y); return p.b > p.r + 60 }.count
            }
        }
        // In the key window a ticked box is in the accent color; elsewhere it is white with a dark tick.
        #expect(try blue(image(RenderControl(.checkbox, isOn: true))) > 60)
        #expect(try blue(image(RenderControl(.checkbox, isOn: true, isActive: false))) == 0)
        #expect(try blue(off) == 0)
    }

    @Test func aSwitchFillsItsRectangleAndShowsItsState() throws {
        let track = RenderRect(x: 10, y: 10, width: 38, height: 22)
        func image(_ control: RenderControl) throws -> CGImage {
            try renderer.image(.init(commands: [.control(control, in: track)]), width: 60, height: 44)
        }
        let off = try image(RenderControl(.switch))
        let ink = try #require(try inked(off))
        #expect(abs(ink.columns.lowerBound - 10) <= 1 && abs(ink.columns.upperBound - 47) <= 1)
        #expect(abs(ink.rows.lowerBound - 10) <= 1 && abs(ink.rows.upperBound - 31) <= 2)
        // The knob sits on the left when off, on the right when on; the track is in the accent color when on.
        let offLeft = try pixel(off, 18, 21), offRight = try pixel(off, 40, 21)
        #expect(offLeft.r > offRight.r + 10)
        let on = try image(RenderControl(.switch, isOn: true))
        let onLeft = try pixel(on, 18, 21)
        #expect(onLeft.b > onLeft.r + 60)
        let inactive = try pixel(image(RenderControl(.switch, isOn: true, isActive: false)), 18, 21)
        #expect(abs(inactive.b - inactive.r) < 20)
    }

    @Test func aTintTakesThePlaceOfTheAccent() throws {
        let track = RenderRect(x: 10, y: 10, width: 38, height: 22)
        let red = RenderColor(red: 1, green: 0, blue: 0)
        func pixelOf(_ control: RenderControl) throws -> (r: Int, g: Int, b: Int, a: Int) {
            try pixel(renderer.image(.init(commands: [.control(control, in: track)]), width: 60, height: 44), 18, 21)
        }
        let tinted = try pixelOf(RenderControl(.switch, isOn: true, tint: red))
        #expect(tinted.r > tinted.b + 60 && tinted.r > tinted.g + 60)
        // Off, or in a window that is not key, nothing is in the accent and the tint changes nothing.
        #expect(try pixelOf(RenderControl(.switch, tint: red)) == pixelOf(RenderControl(.switch)))
        #expect(try pixelOf(RenderControl(.switch, isOn: true, isActive: false, tint: red))
                == pixelOf(RenderControl(.switch, isOn: true, isActive: false)))
    }

    @Test func theStateOfAPushButtonChangesItsLook() throws {
        let plain = try pixel(image(RenderControl(.pushButton)), 40, 20)
        let pressed = try pixel(image(RenderControl(.pushButton, isPressed: true)), 40, 20)
        let prominent = try pixel(image(RenderControl(.pushButton, isProminent: true)), 40, 20)
        let dark = try pixel(image(RenderControl(.pushButton, isDark: true)), 40, 20)
        #expect(pressed.r < plain.r)
        #expect(prominent.b > prominent.r + 60)
        #expect(dark.r < 150)
    }
}
#endif
