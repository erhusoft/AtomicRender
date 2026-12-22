import Foundation
import Testing
import AtomicRender
#if os(macOS)
import AppKit
import CoreGraphics

private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> (r: Int, g: Int, b: Int, a: Int) {
    let data = try #require(image.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let at = y * image.bytesPerRow + x * 4
    return (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]), Int(bytes[at + 3]))
}

/// The rows and columns where something was drawn.
private func inked(_ image: CGImage, over alpha: Int = 40) throws -> (columns: ClosedRange<Int>, rows: ClosedRange<Int>)? {
    var xs: [Int] = [], ys: [Int] = []
    for y in 0..<image.height {
        for x in 0..<image.width where try pixel(image, x, y).a > alpha {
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
        // The track of a switch that is off is a faint grey in the light appearance.
        let ink = try #require(try inked(off, over: 15))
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

    @Test func aSliderPutsItsKnobAtItsValue() throws {
        let bar = RenderRect(x: 10, y: 10, width: 180, height: 20)
        func image(_ control: RenderControl) throws -> CGImage {
            try renderer.image(.init(commands: [.control(control, in: bar)]), width: 200, height: 40)
        }
        /// The row of the bar, where the fill before the knob is most colored, and its colored columns.
        func fill(_ image: CGImage) throws -> (row: Int, columns: [Int], color: (r: Int, g: Int, b: Int, a: Int)) {
            var best = (row: 0, columns: [Int]())
            for y in 10..<30 {
                let colored = try (10..<190).filter { x in
                    let p = try pixel(image, x, y)
                    return p.a > 200 && (abs(p.r - p.b) > 60 || abs(p.g - p.b) > 60)
                }
                if colored.count > best.columns.count { best = (y, colored) }
            }
            return (best.row, best.columns, try pixel(image, best.columns.first ?? 0, best.row))
        }
        let low = try fill(image(RenderControl(.slider, value: 0.2)))
        let high = try fill(image(RenderControl(.slider, value: 0.8)))
        // The fill runs from the start of the bar to the knob, which is a knob's width less than the bar.
        #expect((low.columns.first ?? 99) <= 13)
        #expect(abs(Double(low.columns.last ?? 0) - (10 + 0.2 * 180)) < 24)
        #expect(abs(Double(high.columns.last ?? 0) - (10 + 0.8 * 180)) < 24)
        #expect(abs(low.row - 20) <= 3)
        #expect(high.color.b > high.color.r + 60)
        let tinted = try fill(image(RenderControl(.slider, tint: RenderColor(red: 1, green: 0, blue: 0), value: 0.8)))
        #expect(tinted.color.r > tinted.color.b + 60)
    }

    /// The appearance of the control is its own, whatever the one of the app is.
    @Test func theBarOfASliderShowsInTheAppearanceOfItsWindow() throws {
        let app = NSApplication.shared
        let previous = app.appearance
        defer { app.appearance = previous }
        func bar(isDark: Bool) throws -> (r: Int, g: Int, b: Int, a: Int) {
            let image = try renderer.image(.init(commands: [
                .fill(.rect(RenderRect(x: 0, y: 0, width: 200, height: 40)),
                      paint: .color(isDark ? RenderColor(red: 0.1, green: 0.1, blue: 0.1) : RenderColor(red: 0.95, green: 0.95, blue: 0.95))),
                .control(RenderControl(.slider, isDark: isDark, value: 0), in: RenderRect(x: 10, y: 10, width: 180, height: 20)),
            ]), width: 200, height: 40)
            return try pixel(image, 120, 20)
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            app.appearance = NSAppearance(named: name)
            #expect(try bar(isDark: false).r < 236)
            #expect(try bar(isDark: true).r > 32)
        }
    }

    @Test func aStepperFillsItsRectangle() throws {
        let box = RenderRect(x: 10, y: 10, width: 13, height: 20)
        let image = try renderer.image(.init(commands: [.control(RenderControl(.stepper), in: box)]), width: 40, height: 40)
        let ink = try #require(try inked(image))
        #expect(abs(ink.columns.lowerBound - 10) <= 1 && abs(ink.columns.upperBound - 22) <= 1)
        #expect(abs(ink.rows.lowerBound - 10) <= 1 && abs(ink.rows.upperBound - 29) <= 2)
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

    /// Draws the field as SwiftUI shows it: on the light window background, dark fields included.
    private func fieldImage(_ control: RenderControl, width: Double = 180, height: Double = 21) throws -> CGImage {
        let field = RenderRect(x: 10, y: 10, width: width, height: height)
        return try renderer.image(.init(commands: [
            .fill(.rect(RenderRect(x: 0, y: 0, width: 200, height: 44)),
                  paint: .color(RenderColor(red: 0.925, green: 0.925, blue: 0.925))),
            .control(control, in: field),
        ]), width: 200, height: 44)
    }

    @Test func aTextFieldDrawsASunkenWhiteBezelInItsRectangle() throws {
        let image = try fieldImage(RenderControl(.textField))
        // What is around the field stays the window background, so the bezel covers its rectangle exactly.
        for (x, y) in [(5, 20), (100, 4), (195, 20), (100, 36)] {
            let outside = try pixel(image, x, y)
            #expect(abs(outside.r - 236) <= 2, "pixel \(x),\(y) is \(outside)")
        }
        // White interior, a light border at the top and sides, and a darker line at the bottom.
        let interior = try pixel(image, 100, 20)
        #expect(interior.r > 250 && interior.g > 250 && interior.b > 250)
        let top = try pixel(image, 100, 10)
        #expect(abs(top.r - 217) <= 8 && abs(top.g - top.r) <= 4 && abs(top.b - top.r) <= 4)
        let side = try pixel(image, 10, 20)
        #expect(abs(side.r - 217) <= 8)
        let bottom = try pixel(image, 100, 30)
        #expect(bottom.r < top.r - 20 && abs(bottom.r - 180) <= 10)
        // The corners are barely rounded: the corner pixel is lighter than the border.
        let corner = try pixel(image, 10, 10)
        #expect(corner.r > top.r + 4)
    }

    @Test func aTextFieldShowsItsDisabledState() throws {
        let image = try fieldImage(RenderControl(.textField, isEnabled: false))
        let interior = try pixel(image, 100, 20)
        #expect(abs(interior.r - 246) <= 6)
        let top = try pixel(image, 100, 10)
        #expect(abs(top.r - 231) <= 6)
        let bottom = try pixel(image, 100, 30)
        #expect(abs(bottom.r - 211) <= 8 && bottom.r < 225)
    }

    @Test func aTextFieldDrawsAFlatFieldInTheDarkAppearance() throws {
        let image = try fieldImage(RenderControl(.textField, isDark: true), height: 19)
        // The translucent field barely covers, so find the rows where a pixel departs from the background.
        var firstRow = -1, lastRow = -1
        for y in 0..<44 {
            for x in 0..<200 where abs(try pixel(image, x, y).r - 236) > 3 {
                if firstRow < 0 { firstRow = y }
                lastRow = y
            }
        }
        // The dark field is shorter than the light one, and fills its rectangle.
        #expect(abs(firstRow - 10) <= 1 && abs(lastRow - 28) <= 1)
        // A flat translucent fill a touch lighter than the window background.
        let interior = try pixel(image, 100, 20)
        #expect(abs(interior.r - 237) <= 5 && abs(interior.g - interior.r) <= 4)
        // A shadow darkens the top rows, and the bottom edge stays lighter than the fill.
        let shadow = try pixel(image, 100, 11)
        #expect(shadow.r < interior.r - 8)
        let bottomEdge = try pixel(image, 100, 28)
        #expect(bottomEdge.r > interior.r + 2)
    }

    @Test func aRoundedTextFieldDrawsRoundedCorners() throws {
        let image = try fieldImage(RenderControl(.textFieldRounded), height: 22)
        // What is around the field stays the window background, so the bezel covers its rectangle exactly.
        for (x, y) in [(5, 21), (100, 4), (195, 21), (100, 37)] {
            let outside = try pixel(image, x, y)
            #expect(abs(outside.r - 236) <= 2, "pixel \(x),\(y) is \(outside)")
        }
        // White interior inside a rounded border; the corner stays background, the middle of the border is drawn.
        let interior = try pixel(image, 100, 21)
        #expect(interior.r > 250)
        let top = try pixel(image, 100, 10)
        #expect(top.r < 225)
        let corner = try pixel(image, 10, 10)
        #expect(corner.r > 225)
    }

    @Test func aDarkRoundedTextFieldLeavesItsOuterCornersBackground() throws {
        let image = try fieldImage(RenderControl(.textFieldRounded, isDark: true), height: 20)
        let background = try pixel(image, 4, 4)
        let corner = try pixel(image, 10, 10)
        let interior = try pixel(image, 100, 20)
        #expect(abs(Int(corner.r) - Int(background.r)) <= 2)
        #expect(interior.r > background.r)
    }

    /// Draws a segmented picker of 157 points wide, with three segments, the middle one selected.
    private func pickerImage(_ control: RenderControl, width: Double = 157, height: Double = 22,
                             dark: Bool = false) throws -> CGImage {
        let field = RenderRect(x: 10, y: 10, width: width, height: height)
        return try renderer.image(.init(commands: [
            .fill(.rect(RenderRect(x: 0, y: 0, width: 200, height: 44)),
                  paint: .color(RenderColor(red: 0.925, green: 0.925, blue: 0.925))),
            .control(control, in: field),
        ]), width: 200, height: 44)
    }

    private func segmented(_ selected: Int, dark: Bool = false) -> RenderControl {
        RenderControl(.segmentedPicker, size: .regular, isDark: dark, segments: 3, selectedSegment: selected,
                      segmentWidths: [46, 54, 54])
    }

    @Test func aSegmentedPickerDrawsItsTrackAndRaisesTheSelectedSegment() throws {
        let image = try pickerImage(segmented(1))
        // The translucent track covers the rectangle; what is around stays the background.
        for (x, y) in [(5, 20), (100, 5), (190, 20)] {
            let outside = try pixel(image, x, y)
            #expect(abs(outside.r - 236) <= 2, "pixel \(x),\(y) is \(outside)")
        }
        let trackTop = try pixel(image, 100, 10)
        #expect(trackTop.r < 230, "track top is \(trackTop)")
        // The unselected segments take the translucent fill; the selected one is raised in white.
        let unselected = try pixel(image, 35, 20)
        #expect(abs(unselected.r - 223) <= 10, "fill is \(unselected)")
        let raised = try pixel(image, 86, 20)
        #expect(raised.r > 250, "pill is \(raised)")
        let outsideSegments = try pixel(image, 150, 20)
        #expect(abs(outsideSegments.r - 223) <= 10, "unselected right is \(outsideSegments)")
    }

    @Test func aSegmentedPickerMovesItsPillWithItsSelection() throws {
        let first = try pickerImage(segmented(0))
        let last = try pickerImage(segmented(2))
        // The raised segment follows the selection; the rest stays filled.
        let firstPill = try pixel(first, 35, 20)
        let firstFill = try pixel(first, 86, 20)
        let lastPill = try pixel(last, 142, 20)
        let lastFill = try pixel(last, 86, 20)
        #expect(firstPill.r > 250 && firstFill.r < 235)
        #expect(lastPill.r > 250 && lastFill.r < 235)
    }

    @Test func aSegmentedPickerShowsItsDarkAppearance() throws {
        let image = try pickerImage(segmented(1, dark: true), dark: true)
        // In the dark appearance the track is translucent over the background, and the raised
        // segment is lighter than the unselected segments.
        let fill = try pixel(image, 35, 20)
        let raised = try pixel(image, 86, 20)
        #expect(raised.r > fill.r + 3, "dark pill \(raised) should be lighter than fill \(fill)")
    }

    @Test func aPopupButtonDrawsASunkenBezelWithItsChevron() throws {
        // Inactive pop up button: white bezel with a dark double chevron at the trailing edge.
        let inactive = try pickerImage(RenderControl(.popupButton, isActive: false), width: 160, height: 20)
        let inside = try pixel(inactive, 90, 20)
        let border = try (8...12).map { try pixel(inactive, 90, $0) }
        let bottom = try (28...32).map { try pixel(inactive, 90, $0) }
        #expect(inside.r > 250)
        #expect(border.contains { $0.r < 230 }, "top border missing: \(border)")
        #expect(bottom.contains { $0.r < 225 }, "bottom border missing: \(bottom)")
        let chevron = try (152...168).flatMap { x in try (12...28).map { y in try pixel(inactive, x, y) } }
        #expect(chevron.contains { $0.r < 140 }, "no dark chevron pixels")

        // Active pop up button in a key window shows the accent badge around the chevron, and tint replaces it.
        let active = try pickerImage(RenderControl(.popupButton, isActive: true), width: 160, height: 20)
        let badge = try (152...168).flatMap { x in try (12...28).map { y in try pixel(active, x, y) } }
        #expect(badge.contains { $0.b > $0.r + 60 }, "active popup badge should show accent blue")

        let tinted = try pickerImage(
            RenderControl(.popupButton, isActive: true, tint: RenderColor(red: 1, green: 0.2, blue: 0.2, alpha: 1)),
            width: 160, height: 20
        )
        let redBadge = try (152...168).flatMap { x in try (12...28).map { y in try pixel(tinted, x, y) } }
        #expect(redBadge.contains { $0.r > $0.b + 60 }, "tinted popup badge should show red")
    }

    @Test func aPopupButtonShowsItsDarkAppearance() throws {
        let light = try pickerImage(RenderControl(.popupButton, isDark: false, isActive: false), width: 160, height: 20)
        let dark = try pickerImage(RenderControl(.popupButton, isDark: true, isActive: false), width: 160, height: 20)
        let lightInside = try pixel(light, 90, 20)
        let darkInside = try pixel(dark, 90, 20)
        #expect(lightInside.r > 250 && darkInside.r < lightInside.r - 8,
                "dark inside \(darkInside) should differ from light \(lightInside)")
    }

    @Test func aPullDownButtonDrawsBezelAndActiveAccentBadge() throws {
        let inactive = try pickerImage(RenderControl(.pullDownButton, isActive: false), width: 160, height: 20)
        let inside = try pixel(inactive, 90, 20)
        #expect(inside.r > 250)
        let chevron = try (154...171).flatMap { x in try (12...28).map { y in try pixel(inactive, x, y) } }
        #expect(chevron.contains { $0.r < 140 }, "no dark pull-down chevron pixels")

        let active = try pickerImage(RenderControl(.pullDownButton, isActive: true), width: 160, height: 20)
        let badge = try (154...171).flatMap { x in try (12...28).map { y in try pixel(active, x, y) } }
        #expect(badge.contains { $0.b > $0.r + 60 }, "active pull-down badge should show accent blue")

        let tinted = try pickerImage(
            RenderControl(.pullDownButton, isActive: true, tint: RenderColor(red: 1, green: 0.2, blue: 0.2, alpha: 1)),
            width: 160, height: 20
        )
        let redBadge = try (154...171).flatMap { x in try (12...28).map { y in try pixel(tinted, x, y) } }
        #expect(redBadge.contains { $0.r > $0.b + 60 }, "tinted pull-down badge should show red")
    }

    @Test func aMomentarySegmentedControlDrawsUnifiedWhiteSegmentsWithSeparator() throws {
        let image = try pickerImage(
            RenderControl(.segmentedPicker, size: .regular, segments: 2, selectedSegment: -1),
            width: 160, height: 22
        )
        let left = try pixel(image, 55, 20)
        let right = try pixel(image, 135, 20)
        #expect(left.r > 245 && right.r > 245, "both momentary segments should be raised white: \(left), \(right)")
        let middle = try (86...98).map { x in try pixel(image, x, 20) }
        #expect(middle.contains { $0.r < 240 }, "vertical divider missing between momentary segments: \(middle)")
    }
}
#endif
