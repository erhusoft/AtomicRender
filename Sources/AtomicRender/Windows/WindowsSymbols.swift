#if os(Windows)
import AtomicText
import Foundation

/// The symbols of the Mac, drawn with the icons of Windows that mean the same, or with lines where there is none.
public enum WindowsSymbols {
    public struct Metrics: Sendable {
        public var width, height, baseline: Double
    }

    /// The size a symbol takes next to letters of `pointSize`. Those without a drawing here take the same room.
    public static func metrics(named name: String, pointSize: Double, scale: RenderSymbolScale = .medium) -> Metrics? {
        guard !name.isEmpty, pointSize > 0 else { return nil }
        let grown = switch scale { case .small: 0.78; case .medium: 1.0; case .large: 1.28 }
        let height = (pointSize * 1.2 * grown * 2).rounded() / 2
        // In the middle of the capital letters.
        return Metrics(width: (height * (isNarrow(name) ? 0.62 : 1.06) * 2).rounded() / 2, height: height, baseline: height / 2 + pointSize * 0.352)
    }

    static func isNarrow(_ name: String) -> Bool {
        ["chevron.left", "chevron.right", "chevron.forward", "chevron.backward", "chevron.up.chevron.down"].contains(name)
    }

    static let family = WindowsTextLayout.isInstalled("Segoe Fluent Icons") ? "Segoe Fluent Icons" : "Segoe MDL2 Assets"

    /// The characters of the icons.
    static let icons: [String: UInt16] = [
        "info": 0xE946, "info.circle": 0xE946, "questionmark.circle": 0xE9CE, "exclamationmark.circle": 0xE783,
        "exclamationmark.triangle": 0xE7BA, "exclamationmark.triangle.fill": 0xE814, "checkmark.circle": 0xE930, "checkmark.circle.fill": 0xEC61,
        "xmark.circle": 0xEA39, "xmark.circle.fill": 0xEB90, "square.grid.2x2": 0xECA5, "list.bullet": 0xE8FD, "list.number": 0xE9D5,
        "doc.text": 0xE8A5, "doc.richtext": 0xE8A5, "doc": 0xE7C3, "doc.on.doc": 0xE8C8, "doc.on.clipboard": 0xE77F, "clipboard": 0xE77F,
        "mappin": 0xE707, "mappin.and.ellipse": 0xE707, "map": 0xE707, "location": 0xE81D, "arrow.up.arrow.down": 0xE8CB,
        "square.and.arrow.up": 0xE72D, "square.and.arrow.down": 0xE896, "square.and.pencil": 0xE70F, "pencil": 0xE70F,
        "speaker": 0xE992, "speaker.fill": 0xE992, "speaker.wave.1": 0xE993, "speaker.wave.2": 0xE994, "speaker.wave.3": 0xE995,
        "speaker.wave.3.fill": 0xE995, "speaker.wave.2.fill": 0xE994, "speaker.slash": 0xE74F, "speaker.slash.fill": 0xE74F,
        "person": 0xE77B, "person.fill": 0xEA8C, "person.2": 0xE716, "person.2.fill": 0xE716, "person.3": 0xE902, "person.3.fill": 0xE902,
        "person.badge.plus": 0xE8FA, "slider.horizontal.3": 0xE9E9, "hand.tap": 0xE7C9, "hand.raised": 0xE7C9, "hand.point.up.left": 0xE7C9,
        "hand.thumbsup": 0xE8E1, "hand.thumbsup.fill": 0xE8E1, "hand.thumbsdown": 0xE8E0, "hand.thumbsdown.fill": 0xE8E0,
        "arrow.clockwise": 0xE72C, "arrow.counterclockwise": 0xE7A7, "arrow.uturn.left": 0xE7A7, "arrow.uturn.backward": 0xE7A7,
        "arrow.uturn.right": 0xE7A6, "arrow.uturn.forward": 0xE7A6, "arrow.triangle.2.circlepath": 0xE895,
        "arrow.up": 0xE74A, "arrow.down": 0xE74B, "arrow.left": 0xE72B, "arrow.right": 0xE72A,
        "arrow.up.left.and.arrow.down.right": 0xE740, "arrow.down.right.and.arrow.up.left": 0xE73F, "arrow.left.arrow.right": 0xE8AB,
        "wrench": 0xE90F, "wrench.and.screwdriver": 0xE90F, "hammer": 0xE90F, "wand.and.stars": 0xE771, "sparkles": 0xE771, "paintbrush": 0xE771,
        "tray.full": 0xE7B8, "tray": 0xE7B8, "shippingbox": 0xE7B8, "archivebox": 0xE7B8, "thermometer": 0xE9CA, "thermometer.medium": 0xE9CA,
        "sun.max": 0xE706, "sun.max.fill": 0xE706, "sun.min": 0xE706, "moon": 0xE708, "moon.fill": 0xE708, "cloud": 0xE753, "cloud.fill": 0xE753,
        "cloud.rain": 0xE9C4, "music.note": 0xEC4F, "lock": 0xE72E, "lock.fill": 0xE72E, "lock.open": 0xE785, "eye": 0xE7B3, "eye.slash": 0xED1A,
        "envelope": 0xE715, "envelope.fill": 0xE715, "envelope.open": 0xE8C3, "tray.and.arrow.down": 0xE896, "chart.pie": 0xEB05,
        "chart.line.uptrend.xyaxis": 0xEAFC, "chart.xyaxis.line": 0xE9D2, "building.2": 0xEC07, "building": 0xE731, "books.vertical": 0xE8F1,
        "book": 0xE82D, "book.closed": 0xE82D, "antenna.radiowaves.left.and.right": 0xEC05, "clock": 0xE823, "clock.fill": 0xE823,
        "timer": 0xE916, "stopwatch": 0xE916, "alarm": 0xE919, "hourglass": 0xE916, "eyedropper": 0xEF3C, "folder": 0xE8B7, "folder.fill": 0xE8D5,
        "folder.badge.plus": 0xE8F4, "gear": 0xE713, "gearshape": 0xE713, "gearshape.fill": 0xE713, "gearshape.2": 0xE713, "globe": 0xE774,
        "heart": 0xEB51, "heart.fill": 0xEB52, "house": 0xE80F, "house.fill": 0xEA8A, "magnifyingglass": 0xE721, "paintpalette": 0xE790,
        "paintpalette.fill": 0xE790, "star": 0xE734, "star.fill": 0xE735, "star.leadinghalf.filled": 0xE7C6, "trash": 0xE74D, "trash.fill": 0xE74D,
        "bell": 0xEA8F, "bell.fill": 0xEA8F, "calendar": 0xE787, "camera": 0xE722, "camera.fill": 0xE722, "photo": 0xE91B, "photo.fill": 0xE91B,
        "photo.on.rectangle": 0xE8B9, "photo.on.rectangle.angled": 0xE8B9, "play": 0xE768, "play.fill": 0xF5B0, "pause": 0xE769, "pause.fill": 0xF8AE, "stop": 0xE71A, "stop.fill": 0xE71A,
        "backward.fill": 0xEB9E, "forward.fill": 0xEB9D, "backward.end.fill": 0xF8AC, "forward.end.fill": 0xF8AD, "shuffle": 0xE8B1, "repeat": 0xE8EE,
        "link": 0xE71B, "paperclip": 0xE723, "printer": 0xE749, "bookmark": 0xE8A4, "bookmark.fill": 0xE8A4, "tag": 0xE8EC, "tag.fill": 0xE8EC,
        "flag": 0xE7C1, "flag.fill": 0xEB4B, "pin": 0xE718, "pin.fill": 0xE841, "wifi": 0xE701, "bolt": 0xE945, "bolt.fill": 0xE945,
        "battery.100": 0xE83F, "battery.50": 0xE855, "phone": 0xE717, "phone.fill": 0xE717, "video": 0xE714, "video.fill": 0xE714, "mic": 0xE720,
        "mic.fill": 0xE720, "cart": 0xE7BF, "cart.fill": 0xE7BF, "creditcard": 0xE8C7, "keyboard": 0xE765, "desktopcomputer": 0xE7F4,
        "display": 0xE7F4, "laptopcomputer": 0xE7F8, "iphone": 0xE8EA, "ipad": 0xE70A, "gamecontroller": 0xE7FC, "headphones": 0xE7F6,
        "airplane": 0xE709, "car": 0xE804, "car.fill": 0xE804, "bus": 0xE806, "tram": 0xE7C0, "figure.walk": 0xE805, "leaf": 0xEC0A, "leaf.fill": 0xEC0A,
        "text.alignleft": 0xE8E4, "text.aligncenter": 0xE8E3, "text.alignright": 0xE8E2, "bold": 0xE8DD, "italic": 0xE8DB, "underline": 0xE8DC,
        "textformat": 0xE8D2, "textformat.size": 0xE8E9, "terminal": 0xE756, "scissors": 0xE8C6, "message": 0xE8BD, "message.fill": 0xE8BD,
        "bubble.left": 0xE8BD, "power": 0xE7E8, "shield": 0xEA18, "key": 0xE8D7, "key.fill": 0xE8D7, "ladybug": 0xEBE8, "crop": 0xE7A8,
        "chart.bar.doc.horizontal": 0xE9F9, "externaldrive": 0xEDA2, "server.rack": 0xE968, "network": 0xE968, "qrcode": 0xED14,
        "newspaper": 0xE900, "graduationcap": 0xE7BE, "briefcase": 0xE821, "flame": 0xECAD, "drop": 0xEB42, "drop.fill": 0xEB42,
        "face.smiling": 0xE76E, "gift": 0xE8F1, "wand.and.rays": 0xE771, "cube": 0xF158, "cube.transparent": 0xF158,
        "square.stack.3d.up": 0xE81E, "square.3.layers.3d": 0xE81E,
        "circle.hexagongrid": 0xEC26, "scope": 0xF272, "rectangle.3.group": 0xF246, "clock.arrow.circlepath": 0xE81C,
        "memorychip": 0xE950, "memorychip.fill": 0xE950, "cpu": 0xE950, "cpu.fill": 0xE950,
        "list.bullet.indent": 0xF168, "point.topleft.down.to.point.bottomright.curvepath": 0xEC26,
        "plus.square.on.square": 0xF407, "play.rectangle": 0xEF3B, "rectangle.portrait": 0xEE64,
        "list.bullet.rectangle.portrait": 0xF0E3, "rectangle.and.pencil.and.ellipsis": 0xE8A1,
        "rectangle.bottomhalf.inset.filled": 0xED1E, "plus.rectangle.portrait": 0xF407,
        "plus.square.dashed": 0xEF20, "plus.viewfinder": 0xF19D, "square.and.arrow.down.on.square": 0xE896,
        "person.crop.circle": 0xE77B, "person.badge.key": 0xE748, "hand.wave": 0xE7C9, "hand.point.up.braille": 0xE7C9,
        "arrow.up.to.line": 0xF71C, "arrow.triangle.branch": 0xEC26, "arrow.triangle.swap": 0xF1CB,
        "arrow.triangle.turn.up.right.diamond.fill": 0xE8AB, "chevron.left.forwardslash.chevron.right": 0xE943,
        "curlybraces": 0xE943, "cylinder": 0xEE94, "cylinder.fill": 0xEE94, "cylinder.split.1x2.fill": 0xEE94,
        "doc.text.magnifyingglass": 0xF8A5, "exclamationmark.bubble": 0xE8BD, "text.bubble": 0xE8BD,
        "bubble.middle.top": 0xE90A, "forward.frame": 0xF8AD, "lock.shield": 0xEA18, "shield.lefthalf.filled": 0xEA18,
        "puzzlepiece": 0xEA86, "puzzlepiece.extension": 0xEA86, "puzzlepiece.fill": 0xEA86,
        "waveform.path.ecg": 0xE9D9, "fx": 0xE8EF, "variable": 0xE943, "x.squareroot": 0xE8EF,
        "return": 0xE751, "scroll": 0xE8CB,
    ]
}

private extension RenderPoint {
    static func / (a: RenderPoint, b: Double) -> RenderPoint { RenderPoint(x: a.x / b, y: a.y / b) }
}

extension WindowsRenderer {
    /// Draws a symbol of one color. Returns false when nothing here looks like it.
    func drawSymbol(_ name: String, in rect: RenderRect, color: RenderColor, weight: Double) -> Bool {
        // Those of the Mac keep their shape in the middle.
        let side = WindowsSymbols.isNarrow(name) ? min(rect.height, rect.width * 1.75) : min(rect.width, rect.height)
        let box = RenderRect(x: rect.x + (rect.width - side) / 2, y: rect.y + (rect.height - side) / 2, width: side, height: side)
        if drawLines(name, in: box, color: color, weight: weight) { return true }
        if let icon = WindowsSymbols.icons[name] {
            drawIcon(icon, in: box, color: color)
            return true
        }
        // A part of the name says what is around another symbol.
        for (ending, isRound, isFilled) in [(".circle.fill", true, true), (".circle", true, false), (".square.fill", false, true), (".square", false, false)]
        where name.hasSuffix(ending) {
            let inner = String(name.dropLast(ending.count)), around = box.inset(side * 0.06)
            let shape = isRound ? RenderPath.ellipse(in: around) : .roundedRect(around, radius: side * 0.18)
            if isFilled { fill(shape, .color(color)) } else { stroke(shape, .color(color), RenderStroke(width: side * 0.075)) }
            let isLight = color.red + color.green + color.blue > 2.4
            var over: RenderColor = isLight ? .black : .white
            over.alpha = color.alpha
            return drawSymbol(inner, in: box.inset(side * 0.25), color: isFilled ? over : color, weight: 600)
                || drawCharacter(inner, in: box, color: isFilled ? over : color)
        }
        for ending in [".fill", ".slash", ".badge.plus"] where name.hasSuffix(ending) {
            return drawSymbol(String(name.dropLast(ending.count)), in: rect, color: color, weight: weight)
        }
        if drawCharacter(name, in: box.inset(-side * 0.2), color: color) { return true }
        // One that is not known still shows that there is something.
        stroke(.roundedRect(box.inset(side * 0.14), radius: side * 0.16), .color(color), RenderStroke(width: side * 0.075))
        return true
    }

    private func drawIcon(_ icon: UInt16, in box: RenderRect, color: RenderColor) {
        guard let scalar = Unicode.Scalar(icon) else { return }
        var text = RenderText(String(Character(scalar)), fontName: WindowsSymbols.family, fontSize: box.width * 0.94, color: color)
        text.lineLimit = 1
        // The characters of these fonts fill a square.
        let layout = WindowsTextLayout.placed(text, width: 1e6, height: 1e6), side = text.fontSize
        let metrics = WindowsTextLayout.font(for: text).metrics
        let top = layout.metrics.ascent - metrics.ascent + (metrics.ascent + metrics.descent - side) / 2
        draw(text, in: RenderRect(x: box.x + (box.width - side) / 2, y: box.y + (box.height - side) / 2 - top, width: 1e6, height: 1e6))
    }

    private func drawCharacter(_ name: String, in box: RenderRect, color: RenderColor) -> Bool {
        let signs = ["dollarsign": "$", "eurosign": "€", "questionmark": "?", "exclamationmark": "!", "info": "i", "percent": "%", "number": "#", "at": "@", "equal": "="]
        let isPlain = name.count <= 2 && name.allSatisfy { $0.isLetter || $0.isNumber }
        guard let sign = signs[name] ?? (isPlain ? name.uppercased() : nil) else { return false }
        var text = RenderText(sign, fontSize: box.height * 0.56, color: color, alignment: .center)
        text.weight = 600
        let metrics = WindowsTextLayout.placed(text, width: box.width, height: 1e6).metrics, capital = WindowsTextLayout.metrics(of: text).capHeight
        draw(text, in: RenderRect(x: box.x, y: box.y + (box.height + capital) / 2 - metrics.ascent, width: box.width, height: 1e6))
        return true
    }

    /// The symbols of plain lines, which are drawn as thick as the letters beside them.
    private func drawLines(_ name: String, in box: RenderRect, color: RenderColor, weight: Double) -> Bool {
        let side = box.width, thickness = side * (0.085 + (weight - 400) * 0.00012)
        func at(_ x: Double, _ y: Double) -> RenderPoint { RenderPoint(x: box.x + x * side, y: box.y + y * side) }
        func area(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> RenderRect {
            RenderRect(x: box.x + x * side, y: box.y + y * side, width: width * side, height: height * side)
        }
        func line(_ points: (Double, Double)..., scale: Double = 1) {
            let path = RenderPath(elements: points.enumerated().map { $0.offset == 0 ? .move(at($0.element.0, $0.element.1)) : .line(at($0.element.0, $0.element.1)) })
            stroke(path, .color(color), RenderStroke(width: thickness * scale, lineCap: .round, lineJoin: .round))
        }
        func outline(_ path: RenderPath, _ scale: Double = 0.85) { stroke(path, .color(color), RenderStroke(width: thickness * scale)) }
        func solid(_ path: RenderPath) { fill(path, .color(color)) }
        switch name {
        case "chevron.right", "chevron.forward": line((0.38, 0.2), (0.64, 0.5), (0.38, 0.8), scale: 1.15)
        case "chevron.left", "chevron.backward": line((0.62, 0.2), (0.36, 0.5), (0.62, 0.8), scale: 1.15)
        case "chevron.down": line((0.18, 0.38), (0.5, 0.65), (0.82, 0.38), scale: 1.15)
        case "chevron.up": line((0.18, 0.62), (0.5, 0.35), (0.82, 0.62), scale: 1.15)
        case "chevron.up.chevron.down":
            line((0.3, 0.38), (0.5, 0.18), (0.7, 0.38), scale: 1.1)
            line((0.3, 0.62), (0.5, 0.82), (0.7, 0.62), scale: 1.1)
        case "checkmark": line((0.17, 0.55), (0.4, 0.8), (0.83, 0.2), scale: 1.15)
        case "xmark": line((0.2, 0.2), (0.8, 0.8), scale: 1.15); line((0.8, 0.2), (0.2, 0.8), scale: 1.15)
        case "plus": line((0.5, 0.12), (0.5, 0.88), scale: 1.1); line((0.12, 0.5), (0.88, 0.5), scale: 1.1)
        case "minus": line((0.12, 0.5), (0.88, 0.5), scale: 1.1)
        case "line.3.horizontal": for y in [0.25, 0.5, 0.75] { line((0.1, y), (0.9, y)) }
        case "ellipsis": for x in [0.18, 0.5, 0.82] { solid(.ellipse(in: area(x - 0.085, 0.415, 0.17, 0.17))) }
        case "circle": outline(.ellipse(in: area(0.07, 0.07, 0.86, 0.86)))
        case "circle.fill": solid(.ellipse(in: area(0.04, 0.04, 0.92, 0.92)))
        case "circle.lefthalf.filled":
            outline(.ellipse(in: area(0.07, 0.07, 0.86, 0.86)))
            let k = 0.43 * 0.5522847498
            solid(RenderPath(elements: [.move(at(0.5, 0.07)), .cubic(control1: at(0.5 - k, 0.07), control2: at(0.07, 0.5 - k), end: at(0.07, 0.5)),
                                        .cubic(control1: at(0.07, 0.5 + k), control2: at(0.5 - k, 0.93), end: at(0.5, 0.93)), .close]))
        case "square": outline(.roundedRect(area(0.11, 0.11, 0.78, 0.78), radius: side * 0.14))
        case "square.fill": solid(.roundedRect(area(0.07, 0.07, 0.86, 0.86), radius: side * 0.16))
        case "rectangle": outline(.roundedRect(area(0.05, 0.19, 0.9, 0.62), radius: side * 0.1))
        case "rectangle.fill": solid(.roundedRect(area(0.02, 0.16, 0.96, 0.68), radius: side * 0.12))
        case "capsule": outline(.roundedRect(area(0.05, 0.27, 0.9, 0.46), radius: side * 0.23))
        case "triangle": outline(RenderPath(elements: [.move(at(0.5, 0.12)), .line(at(0.93, 0.86)), .line(at(0.07, 0.86)), .close]))
        case "triangle.fill": solid(RenderPath(elements: [.move(at(0.5, 0.1)), .line(at(0.95, 0.88)), .line(at(0.05, 0.88)), .close]))
        case "diamond": outline(RenderPath(elements: [.move(at(0.5, 0.08)), .line(at(0.92, 0.5)), .line(at(0.5, 0.92)), .line(at(0.08, 0.5)), .close]))
        case "diamond.fill": solid(RenderPath(elements: [.move(at(0.5, 0.06)), .line(at(0.94, 0.5)), .line(at(0.5, 0.94)), .line(at(0.06, 0.5)), .close]))
        case "sidebar.left", "sidebar.right":
            outline(.roundedRect(area(0.03, 0.14, 0.94, 0.72), radius: side * 0.14))
            let x = name == "sidebar.left" ? 0.36 : 0.64
            line((x, 0.16), (x, 0.84), scale: 0.8)
            for y in [0.3, 0.43, 0.56] { line((x < 0.5 ? 0.14 : 0.75, y), (x < 0.5 ? 0.25 : 0.86, y), scale: 0.6) }
        case "rectangle.split.3x1":
            outline(.roundedRect(area(0.03, 0.14, 0.94, 0.72), radius: side * 0.14))
            for x in [0.35, 0.65] { line((x, 0.16), (x, 0.84), scale: 0.8) }
        case "menubar.rectangle", "macwindow", "menu.rectangle":
            outline(.roundedRect(area(0.03, 0.14, 0.94, 0.72), radius: side * 0.14))
            line((0.05, 0.34), (0.95, 0.34), scale: 0.8)
        case "tablecells":
            outline(.roundedRect(area(0.05, 0.14, 0.9, 0.72), radius: side * 0.14))
            for y in [0.38, 0.62] { line((0.07, y), (0.93, y), scale: 0.75) }
            for x in [0.35, 0.65] { line((x, 0.16), (x, 0.84), scale: 0.75) }
        case "scribble":
            let path = RenderPath(elements: [
                .move(at(0.12, 0.74)),
                .cubic(control1: at(0.28, 0.22), control2: at(0.46, 0.22), end: at(0.46, 0.52)),
                .cubic(control1: at(0.46, 0.78), control2: at(0.68, 0.78), end: at(0.88, 0.28)),
            ])
            stroke(path, .color(color), RenderStroke(width: thickness * 1.05, lineCap: .round, lineJoin: .round))
        case "square.stack":
            outline(.roundedRect(area(0.11, 0.34, 0.78, 0.6), radius: side * 0.12))
            line((0.2, 0.2), (0.8, 0.2), scale: 0.8)
            line((0.29, 0.07), (0.71, 0.07), scale: 0.8)
        case "chart.bar", "chart.bar.fill":
            for (x, top) in [(0.08, 0.52), (0.39, 0.12), (0.7, 0.34)] {
                let bar = RenderPath.roundedRect(area(x, top, 0.22, 0.9 - top), radius: side * 0.05)
                if name == "chart.bar" { outline(bar, 0.75) } else { solid(bar) }
            }
        case "circle.grid.3x3": for x in [0.18, 0.5, 0.82] { for y in [0.18, 0.5, 0.82] { solid(.ellipse(in: area(x - 0.1, y - 0.1, 0.2, 0.2))) } }
        case "command":
            outline(.roundedRect(area(0.3, 0.3, 0.4, 0.4), radius: side * 0.06))
            for (cx, cy) in [(0.22, 0.22), (0.78, 0.22), (0.22, 0.78), (0.78, 0.78)] {
                outline(.ellipse(in: area(cx - 0.13, cy - 0.13, 0.26, 0.26)), 0.8)
            }
            for (x1, y1, x2, y2) in [(0.3, 0.3, 0.26, 0.26), (0.7, 0.3, 0.74, 0.26), (0.3, 0.7, 0.26, 0.74), (0.7, 0.7, 0.74, 0.74)] {
                line((x1, y1), (x2, y2), scale: 0.8)
            }
        case "cursorarrow":
            solid(RenderPath(elements: [
                .move(at(0.28, 0.08)), .line(at(0.28, 0.72)), .line(at(0.44, 0.58)), .line(at(0.54, 0.86)),
                .line(at(0.66, 0.8)), .line(at(0.56, 0.54)), .line(at(0.76, 0.52)), .close,
            ]))
        case "hand.draw":
            outline(.roundedRect(area(0.32, 0.42, 0.42, 0.42), radius: side * 0.16))
            line((0.44, 0.44), (0.44, 0.12), scale: 0.9)
            for (y1, y2) in [(0.3, 0.24), (0.5, 0.5), (0.7, 0.76)] { line((0.26, y1), (0.12, y2), scale: 0.7) }
        case "gauge.with.dots.needle.67percent", "gauge":
            outline(.ellipse(in: area(0.08, 0.1, 0.84, 0.84)), 0.8)
            line((0.5, 0.52), (0.72, 0.28), scale: 1)
            solid(.ellipse(in: area(0.06, 0.82, 0.13, 0.13)))
            solid(.ellipse(in: area(0.81, 0.82, 0.13, 0.13)))
        case "point.3.connected.trianglepath.dotted", "point.3.connected.trianglepath":
            outline(RenderPath(elements: [.move(at(0.5, 0.12)), .line(at(0.86, 0.8)), .line(at(0.14, 0.8)), .close]), 0.7)
            for (cx, cy) in [(0.5, 0.12), (0.86, 0.8), (0.14, 0.8)] { solid(.ellipse(in: area(cx - 0.09, cy - 0.09, 0.18, 0.18))) }
        case "rectangle.on.rectangle":
            outline(.roundedRect(area(0.2, 0.08, 0.76, 0.52), radius: side * 0.08), 0.75)
            outline(.roundedRect(area(0.04, 0.4, 0.76, 0.52), radius: side * 0.08))
        case "arrow.turn.down.right":
            line((0.3, 0.12), (0.3, 0.5), (0.82, 0.5), scale: 1.05)
            line((0.62, 0.3), (0.82, 0.5), (0.62, 0.7), scale: 1.05)
        default: return false
        }
        return true
    }
}

extension RenderRect {
    func inset(_ amount: Double) -> RenderRect {
        RenderRect(x: x + amount, y: y + amount, width: max(0, width - 2 * amount), height: max(0, height - 2 * amount))
    }
}
#endif
