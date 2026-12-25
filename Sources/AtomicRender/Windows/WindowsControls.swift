#if os(Windows)
import AtomicGraphics
import Foundation

/// The bezels of the controls, drawn as those of the Mac look: here there is no AppKit to ask for them, and those of
/// Windows are never used.
extension WindowsRenderer {
    private struct Look {
        let control: RenderControl
        var isDark: Bool { control.isDark }
        var accent: RenderColor {
            control.tint ?? (isDark ? RenderColor(red: 0.04, green: 0.518, blue: 1) : RenderColor(red: 0, green: 0.478, blue: 1))
        }
        /// White or black that lets through what is behind.
        func gray(_ value: Double, _ alpha: Double) -> RenderColor { RenderColor(red: value, green: value, blue: value, alpha: alpha) }
        func shaded(_ color: RenderColor, _ amount: Double) -> RenderColor {
            let to = amount > 0 ? 1.0 : 0, part = abs(amount)
            return RenderColor(red: color.red + (to - color.red) * part, green: color.green + (to - color.green) * part,
                               blue: color.blue + (to - color.blue) * part, alpha: color.alpha)
        }
        /// A color a bit lighter at its top, as the ones of the bezels are.
        func graded(_ color: RenderColor, over rect: RenderRect) -> RenderPaint {
            .linearGradient(stops: [.init(color: shaded(color, 0.1), location: 0), .init(color: color, location: 1)],
                            start: .init(x: rect.x, y: rect.y), end: .init(x: rect.x, y: rect.y + rect.height))
        }
    }

    private func rounded(_ rect: RenderRect, _ radius: Double) -> RenderPath { .roundedRect(rect, radius: radius) }
    private func fill(_ rect: RenderRect, _ color: RenderColor) { fill(.rect(rect), .color(color)) }

    func draw(_ control: RenderControl, in rect: RenderRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        let look = Look(control: control)
        let isFaded = !control.isEnabled && control.kind != .textField && control.kind != .textFieldRounded
        if isFaded { D2DCanvasBeginLayer(canvas, 0.45) }
        switch control.kind {
        case .pushButton: raised(rect, radius: corner(control.size, rect), look, isColored: isColored(control))
        case .circularButton: raised(rect, radius: min(rect.width, rect.height) / 2, look, isColored: isColored(control))
        case .checkbox: box(rect, radius: min(rect.width, rect.height) * 0.25, look)
        case .radio: box(rect, radius: min(rect.width, rect.height) / 2, look)
        case .switch: toggle(rect, look)
        case .slider: slider(rect, look)
        case .stepper: stepper(rect, look)
        case .textField, .textFieldRounded: field(rect, look)
        case .segmentedPicker: segments(rect, look)
        case .popupButton, .pullDownButton: popup(rect, look)
        }
        if isFaded { D2DCanvasEndLayer(canvas) }
    }

    private func isColored(_ control: RenderControl) -> Bool { control.isActive && (control.isProminent || control.isOn) }

    private func corner(_ size: RenderControl.Size, _ rect: RenderRect) -> Double {
        let radius = switch size { case .mini: 3.0; case .small: 4.0; case .regular: 5.0; case .large: 7.0 }
        return min(radius, rect.height / 2)
    }

    /// A light around the edge and a shadow under it.
    private func drop(_ rect: RenderRect, radius: Double, _ look: Look, strength: Double = 1) {
        let look = look, dark = look.isDark ? 0.24 : 0.09
        fill(rounded(RenderRect(x: rect.x - 0.5, y: rect.y - 0.5, width: rect.width + 1, height: rect.height + 2), radius + 0.75), .color(look.gray(0, dark * strength)))
        fill(rounded(RenderRect(x: rect.x - 0.5, y: rect.y - 0.25, width: rect.width + 1, height: rect.height + 1), radius + 0.5), .color(look.gray(0, dark * 1.4 * strength)))
    }

    private func raised(_ rect: RenderRect, radius: Double, _ look: Look, isColored: Bool) {
        let control = look.control, shape = rounded(rect, radius)
        if look.isDark && !isColored {
            // A veil of white with a line of light at its top.
            fill(shape, .color(look.gray(1, (control.isPressed || control.isOn ? 0.36 : 0.225))))
            let stops: [RenderGradientStop] = [.init(color: look.gray(1, 0.16), location: 0), .init(color: look.gray(1, 0.02), location: 0.25), .init(color: look.gray(1, 0.02), location: 1)]
            stroke(rounded(rect.inset(0.5), max(0, radius - 0.5)),
                   .linearGradient(stops: stops, start: .init(x: rect.x, y: rect.y), end: .init(x: rect.x, y: rect.y + rect.height)), RenderStroke(width: 1))
            return
        }
        drop(rect, radius: radius, look)
        if isColored {
            let color = control.isPressed ? look.shaded(look.accent, look.isDark ? 0.15 : -0.14) : look.accent
            return fill(shape, look.graded(color, over: rect))
        }
        fill(shape, .color(look.gray(control.isPressed || control.isOn ? 0.9 : 1, 1)))
    }

    /// The box of a checkbox or the circle of a radio button.
    private func box(_ rect: RenderRect, radius: Double, _ look: Look) {
        let control = look.control, side = min(rect.width, rect.height)
        let place = RenderRect(x: rect.x + (rect.width - side) / 2, y: rect.y + (rect.height - side) / 2, width: side, height: side)
        let shape = rounded(place, radius), isMarked = control.isOn || control.isMixed
        if isMarked, control.isActive, control.isEnabled {
            drop(place, radius: radius, look, strength: 0.7)
            fill(shape, look.graded(control.isPressed ? look.shaded(look.accent, look.isDark ? 0.15 : -0.14) : look.accent, over: place))
        } else if look.isDark {
            fill(shape, .color(look.gray(1, control.isPressed ? 0.3 : isMarked ? 0.24 : 0.12)))
            stroke(rounded(place.inset(0.5), max(0, radius - 0.5)), .color(look.gray(1, 0.13)), RenderStroke(width: 1))
        } else {
            fill(shape, .color(look.gray(control.isPressed ? 0.88 : 1, 1)))
            stroke(rounded(place.inset(0.5), max(0, radius - 0.5)), .color(look.gray(0, 0.2)), RenderStroke(width: 1))
            fill(rounded(RenderRect(x: place.x + 1, y: place.y + 1, width: side - 2, height: 1), 0.5), .color(look.gray(0, 0.05)))
        }
        guard isMarked else { return }
        let ink: RenderPaint = .color(look.isDark || (control.isActive && control.isEnabled) ? .white : look.gray(0, 0.85))
        func at(_ x: Double, _ y: Double) -> RenderPoint { RenderPoint(x: place.x + x * side, y: place.y + y * side) }
        let line = RenderStroke(width: side * 0.13, lineCap: .round, lineJoin: .round)
        if control.isMixed {
            stroke(RenderPath(elements: [.move(at(0.28, 0.5)), .line(at(0.72, 0.5))]), ink, line)
        } else if control.kind == .radio {
            fill(.ellipse(in: place.inset(side * 0.32)), ink)
        } else {
            stroke(RenderPath(elements: [.move(at(0.27, 0.53)), .line(at(0.43, 0.71)), .line(at(0.73, 0.29))]), ink, line)
        }
    }

    private func knob(_ rect: RenderRect, _ look: Look) {
        let radius = min(rect.width, rect.height) / 2
        fill(rounded(RenderRect(x: rect.x - 0.5, y: rect.y - 0.25, width: rect.width + 1, height: rect.height + 1.5), radius + 0.5), .color(look.gray(0, 0.16)))
        fill(rounded(RenderRect(x: rect.x - 0.25, y: rect.y, width: rect.width + 0.5, height: rect.height + 0.75), radius + 0.25), .color(look.gray(0, 0.2)))
        let value = look.isDark ? (look.control.isPressed ? 0.9 : 0.8) : (look.control.isPressed ? 0.94 : 1)
        fill(rounded(rect, radius), .color(look.gray(value, 1)))
    }

    private func toggle(_ rect: RenderRect, _ look: Look) {
        let control = look.control, radius = rect.height / 2, isLit = control.isOn && control.isActive
        fill(rounded(rect, radius), .color(isLit ? look.accent : look.gray(look.isDark ? 1 : 0, control.isOn ? 0.26 : look.isDark ? 0.16 : 0.1)))
        stroke(rounded(rect.inset(0.5), radius - 0.5), .color(look.gray(look.isDark ? 1 : 0, 0.07)), RenderStroke(width: 1))
        let side = rect.height - 2
        knob(RenderRect(x: control.isOn ? rect.x + rect.width - side - 1 : rect.x + 1, y: rect.y + 1, width: side, height: side), look)
    }

    private func slider(_ rect: RenderRect, _ look: Look) {
        let control = look.control, hasTicks = control.tickMarks > 1
        let tallest = switch control.size { case .mini: 12.0; case .small: 16.0; case .regular, .large: 20.0 }
        let height = min(rect.height, tallest)
        let width = hasTicks ? 8.0 : height, value = min(1, max(0, control.value)), middle = rect.y + rect.height / 2
        let bar = RenderRect(x: rect.x, y: middle - 2, width: rect.width, height: 4), center = rect.x + width / 2 + value * max(0, rect.width - width)
        fill(rounded(bar, 2), .color(look.gray(look.isDark ? 1 : 0, look.isDark ? 0.14 : 0.09)))
        let filled = RenderRect(x: bar.x, y: bar.y, width: center - bar.x, height: 4)
        fill(rounded(filled, 2), .color(control.isActive ? look.accent : look.gray(look.isDark ? 1 : 0, 0.24)))
        if hasTicks {
            for index in 0..<control.tickMarks {
                let x = rect.x + width / 2 + Double(index) / Double(control.tickMarks - 1) * max(0, rect.width - width)
                fill(rounded(RenderRect(x: x - 1, y: middle - 4, width: 2, height: 8), 1), .color(look.gray(look.isDark ? 1 : 0, look.isDark ? 0.28 : 0.2)))
            }
        }
        knob(RenderRect(x: center - width / 2, y: middle - height / 2, width: width, height: height), look)
    }

    private func arrow(_ center: RenderPoint, width: Double, isUp: Bool, _ color: RenderColor, thickness: Double) {
        let half = width / 2, tall = width * 0.27 * (isUp ? 1 : -1)
        stroke(RenderPath(elements: [.move(.init(x: center.x - half, y: center.y + tall)), .line(.init(x: center.x, y: center.y - tall)),
                                     .line(.init(x: center.x + half, y: center.y + tall))]), .color(color),
               RenderStroke(width: thickness, lineCap: .round, lineJoin: .round))
    }

    private func stepper(_ rect: RenderRect, _ look: Look) {
        let place = rect.inset(0.5), ink = look.isDark ? look.gray(1, 0.85) : look.gray(0, 0.75)
        raised(place, radius: min(5, place.width / 3), look, isColored: false)
        let middle = place.y + place.height / 2, x = place.x + place.width / 2, wide = place.width * 0.42
        fill(RenderRect(x: place.x + 2, y: middle - 0.5, width: place.width - 4, height: 1), look.gray(look.isDark ? 1 : 0, 0.1))
        arrow(.init(x: x, y: place.y + place.height * 0.27), width: wide, isUp: true, ink, thickness: 1.4)
        arrow(.init(x: x, y: place.y + place.height * 0.73), width: wide, isUp: false, ink, thickness: 1.4)
    }

    private func segments(_ rect: RenderRect, _ look: Look) {
        let control = look.control, count = max(1, control.segments), radius = corner(control.size, rect) + (control.size == .large ? 0 : 1)
        fill(rounded(rect, radius), .color(look.gray(look.isDark ? 1 : 0, look.isDark ? 0.09 : 0.055)))
        let widths = control.segmentWidths.count == count ? control.segmentWidths : Array(repeating: rect.width / Double(count), count: count)
        // What the widths leave goes to the last one.
        var starts = [rect.x]
        for width in widths { starts.append(starts.last! + width) }
        starts[count] = rect.x + rect.width
        for index in 1..<max(1, count) where index != control.selectedSegment && index != control.selectedSegment + 1 {
            fill(RenderRect(x: starts[index] - 1, y: rect.y + rect.height * 0.22, width: 1, height: rect.height * 0.56), look.gray(look.isDark ? 1 : 0, 0.13))
        }
        guard (0..<count).contains(control.selectedSegment) else { return }
        let from = starts[control.selectedSegment], place = RenderRect(x: from, y: rect.y, width: starts[control.selectedSegment + 1] - from, height: rect.height).inset(0.5)
        if look.isDark {
            fill(rounded(place, radius - 0.5), .color(look.gray(1, control.isPressed ? 0.32 : 0.25)))
        } else {
            drop(place, radius: radius - 0.5, look)
            fill(rounded(place, radius - 0.5), .color(look.gray(control.isPressed ? 0.94 : 1, 1)))
        }
    }

    private func popup(_ rect: RenderRect, _ look: Look) {
        let control = look.control
        raised(rect, radius: corner(control.size, rect), look, isColored: false)
        guard control.showsIndicator else { return }
        let side = min(16, max(4, rect.height - 4))
        let badge = RenderRect(x: rect.x + rect.width - side - 2, y: rect.y + (rect.height - side) / 2, width: side, height: side)
        let isLit = control.isActive && control.isEnabled
        if isLit { fill(rounded(badge, side * 0.25), look.graded(look.accent, over: badge)) }
        let ink: RenderColor = isLit || look.isDark ? .white : look.gray(0, 0.7)
        let middle = RenderPoint(x: badge.x + side / 2, y: badge.y + side / 2)
        if control.kind == .pullDownButton {
            arrow(middle, width: side * 0.45, isUp: false, ink, thickness: side * 0.1)
        } else {
            arrow(.init(x: middle.x, y: middle.y - side * 0.18), width: side * 0.36, isUp: true, ink, thickness: side * 0.1)
            arrow(.init(x: middle.x, y: middle.y + side * 0.18), width: side * 0.36, isUp: false, ink, thickness: side * 0.1)
        }
    }

    /// The same bezel that `NativeMacRenderer` draws by hand for a text field.
    private func field(_ rect: RenderRect, _ look: Look) {
        let control = look.control, isRounded = control.kind == .textFieldRounded, isEnabled = control.isEnabled
        let corner = switch control.size { case .mini: 3.0; case .small: 4.0; case .regular: 5.0; case .large: 6.0 }
        func outline(_ rect: RenderRect, _ radius: Double) -> RenderPath { isRounded ? rounded(rect, radius) : .rect(rect) }
        guard control.isDark else {
            let field = rect.inset(1), border = isEnabled ? 0.079 : 0.02, bottom = isEnabled ? 0.24 : 0.107
            func ring(_ outer: RenderPath, _ inner: RenderPath, _ alpha: Double) {
                fill(RenderPath(elements: outer.elements + inner.elements), .color(look.gray(0, alpha)), isEvenOdd: true)
            }
            let white = outline(field, corner)
            ring(outline(rect, corner + 1), white, border)
            D2DCanvasSave(canvas)
            // Only the line under the field shows of its shadow.
            D2DCanvasClipRect(canvas, rect.x, field.y + field.height - (isRounded ? corner : 0), rect.width, (isRounded ? corner : 0) + 1)
            fill(outline(RenderRect(x: field.x, y: field.y + 1, width: field.width, height: field.height), corner), .color(look.gray(0, 1 - (1 - bottom) / (1 - border))))
            D2DCanvasRestore(canvas)
            return fill(white, .color(look.gray(1, isEnabled ? 1 : 0.502)))
        }
        D2DCanvasBeginLayer(canvas, isEnabled ? 1 : 0.455)
        let field = RenderRect(x: rect.x + 1, y: rect.y, width: max(0, rect.width - 2), height: rect.height), last = field.y + field.height - 1
        fill(outline(field, corner), .color(look.gray(1, 0.051)))
        let stops: [RenderGradientStop] = [.init(color: look.gray(1, 0.08), location: 0), .init(color: look.gray(1, 0.07), location: 0.7),
                                           .init(color: look.gray(1, 0.21), location: 1)]
        stroke(outline(field.inset(0.5), max(0, corner - 0.5)),
               .linearGradient(stops: stops, start: .init(x: field.x, y: field.y), end: .init(x: field.x, y: last + 1)), RenderStroke(width: 1))
        fill(RenderRect(x: field.x + 2, y: field.y + 1, width: max(0, field.width - 4), height: 1), look.gray(0, 0.056))
        D2DCanvasEndLayer(canvas)
    }
}
#endif
