import Foundation

/// The colors and images of the asset catalogs of a bundle (`.xcassets`), read from their folders.
///
/// Xcode compiles a catalog into the bundle, and the system reads it there; where nothing compiles it, as with SwiftPM on
/// Windows, the catalog is copied as it is, and this reads it as the system of the Mac does:
/// - A name is that of the set, after the names of the folders that say they give one (`provides-namespace`). Case counts.
/// - What is for the Mac (`mac`) goes before what is for every device (`universal`); the rest is for other devices.
/// - A color needs one for any appearance; one for light goes before it in light, and one for dark is used in dark. Those
///   for high contrast are left out, and where the gamut is told, the one for sRGB is taken.
/// - A component with a point is from 0 to 1; one in hexadecimal or without a point is from 0 to 255. Without a color
///   space, it is Display P3. The color comes out in sRGB, beyond 0 and 1 where it does not fit.
/// - An image is that of the appearance when there is one, and else any other. Of its scales, 1x and 2x, it is the
///   smallest that is not below the one asked for, and else the largest. Its size in points is that of its smallest
///   scale; 3x is for other devices.
public enum AssetCatalogs {
    /// A color of a catalog.
    public struct Color: Equatable, Sendable {
        /// The color in light, or the only one.
        public var light: RenderColor
        /// The color in dark, when it has its own.
        public var dark: RenderColor?
        /// The color of the system it stands for, such as `systemBlueColor` or `labelColor`, in place of its own.
        public var systemName: String?
    }

    /// An image of a catalog, in one of its scales.
    public struct Image: Equatable, Sendable {
        /// Where its file is.
        public var url: URL
        /// How many pixels it has for each point.
        public var scale: Double
    }

    /// The color called `name` in the catalogs of `bundle`, its identifier or its path, or of the main bundle.
    public static func color(named name: String, bundle: String?) -> Color? {
        guard let folder = sets(in: bundle)[name + ".colorset"] else { return nil }
        lock.lock()
        if let known = colors[folder] {
            lock.unlock()
            return known
        }
        lock.unlock()
        let color = readColor(in: folder)
        lock.lock()
        colors[folder] = .some(color)
        lock.unlock()
        return color
    }

    private static func readColor(in folder: URL) -> Color? {
        guard let contents = contents(of: folder),
              let entries = contents["colors"] as? [[String: Any]] else { return nil }
        let chosen = choose(entries.filter { $0["color"] != nil && isForTheMac($0) && appearance(of: $0) != .contrast })
        guard let any = chosen[.any], let light = color(of: chosen[.light] ?? any) else { return nil }
        let system = (any["color"] as? [String: Any])?["reference"] as? String
        return Color(light: light, dark: chosen[.dark].flatMap(color(of:)), systemName: system)
    }

    /// The image called `name` in the catalogs of `bundle`, its identifier or its path, or of the main bundle, for a screen with
    /// `scale` pixels to the point, in dark or not.
    public static func image(named name: String, bundle: String?, scale: Double, isDark: Bool) -> Image? {
        guard let folder = sets(in: bundle)[name + ".imageset"] else { return nil }
        let files = images(in: folder)
        let matching = files.filter { $0.isDark == isDark }
        let scales = (matching.isEmpty ? files : matching).sorted { $0.scale < $1.scale }
        guard let chosen = scales.first(where: { $0.scale >= scale }) ?? scales.last else { return nil }
        return Image(url: chosen.url, scale: chosen.scale)
    }

    /// The size in points of the image called `name`, from its smallest scale.
    public static func imageSize(named name: String, bundle: String?) -> (width: Double, height: Double)? {
        guard let folder = sets(in: bundle)[name + ".imageset"] else { return nil }
        let files = images(in: folder)
        let light = files.filter { !$0.isDark }
        guard let smallest = (light.isEmpty ? files : light).min(by: { $0.scale < $1.scale }),
              let pixels = pixelSize(of: smallest.url) else { return nil }
        return (Double(pixels.width) / smallest.scale, Double(pixels.height) / smallest.scale)
    }

    /// The source to draw for `source`: the file of the image of a catalog for that scale and appearance, when it is
    /// one, and else itself.
    public static func resolved(_ source: RenderImage.Source, scale: Double, isDark: Bool) -> RenderImage.Source {
        guard case let .named(name, bundle) = source,
              let image = image(named: name, bundle: bundle, scale: scale, isDark: isDark) else { return source }
        return .file(image.url)
    }

    // MARK: - Finding the sets

    private static let lock = NSLock()
    nonisolated(unsafe) private static var found: [String: [String: URL]] = [:]
    nonisolated(unsafe) private static var colors: [URL: Color?] = [:]
    nonisolated(unsafe) private static var files: [URL: [File]] = [:]

    /// The colorsets and imagesets of the catalogs of a bundle, by their name and kind, as `Logo.imageset`.
    private static func sets(in given: String?) -> [String: URL] {
        let bundle = given.flatMap { Bundle(identifier: $0) ?? Bundle(path: $0) } ?? .main
        let root = bundle.resourcePath ?? bundle.bundlePath
        lock.lock()
        defer { lock.unlock() }
        if let known = found[root] { return known }
        var sets: [String: URL] = [:]
        let manager = FileManager.default
        let top = URL(fileURLWithPath: root, isDirectory: true)
        for catalog in (try? manager.contentsOfDirectory(at: top, includingPropertiesForKeys: nil)) ?? []
        where catalog.pathExtension == "xcassets" {
            gather(in: catalog, prefix: "", into: &sets)
        }
        found[root] = sets
        return sets
    }

    private static func gather(in folder: URL, prefix: String, into sets: inout [String: URL]) {
        for item in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            let name = item.lastPathComponent
            switch item.pathExtension {
            case "colorset", "imageset":
                let key = prefix + name
                if sets[key] == nil { sets[key] = item }
            case "":
                let properties = contents(of: item)?["properties"] as? [String: Any]
                let isNamespace = properties?["provides-namespace"] as? Bool == true
                gather(in: item, prefix: isNamespace ? prefix + name + "/" : prefix, into: &sets)
            default:
                continue
            }
        }
    }

    private static func contents(of folder: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("Contents.json")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: - Choosing an entry

    private enum Appearance { case any, light, dark, contrast }

    private static func appearance(of entry: [String: Any]) -> Appearance {
        var found = Appearance.any
        for given in entry["appearances"] as? [[String: Any]] ?? [] {
            switch (given["appearance"] as? String, given["value"] as? String) {
            case ("luminosity", "light"): found = .light
            case ("luminosity", "dark"): found = .dark
            case ("contrast", _): return .contrast
            default: continue
            }
        }
        return found
    }

    private static func isForTheMac(_ entry: [String: Any]) -> Bool {
        let idiom = entry["idiom"] as? String ?? "universal"
        guard idiom == "mac" || idiom == "universal" else { return false }
        let gamut = entry["display-gamut"] as? String
        return gamut == nil || gamut == "sRGB"
    }

    /// For each appearance, the entry for the Mac, or else the one for every device.
    private static func choose(_ entries: [[String: Any]]) -> [Appearance: [String: Any]] {
        var chosen: [Appearance: [String: Any]] = [:]
        for entry in entries {
            let kind = appearance(of: entry)
            if chosen[kind] == nil || entry["idiom"] as? String == "mac" { chosen[kind] = entry }
        }
        return chosen
    }

    // MARK: - Colors

    private static func color(of entry: [String: Any]) -> RenderColor? {
        guard let color = entry["color"] as? [String: Any] else { return nil }
        // A color of the system is told by its name, and drawn as the system has it.
        if color["reference"] != nil { return RenderColor(red: 0, green: 0, blue: 0) }
        guard let parts = color["components"] as? [String: Any] else { return nil }
        func part(_ key: String) -> Double? { parts[key].flatMap(number) }
        let alpha = part("alpha") ?? 1
        let space = color["color-space"] as? String ?? "display-p3"
        if let white = part("white") { return RenderColor(red: white, green: white, blue: white, alpha: alpha) }
        guard let red = part("red"), let green = part("green"), let blue = part("blue") else { return nil }
        switch space {
        case "display-p3", "extended-display-p3":
            let (r, g, b) = fromDisplayP3(red, green, blue)
            return RenderColor(red: r, green: g, blue: b, alpha: alpha)
        case "extended-linear-srgb", "linear-srgb":
            return RenderColor(red: encoded(red), green: encoded(green), blue: encoded(blue), alpha: alpha)
        default:
            return RenderColor(red: red, green: green, blue: blue, alpha: alpha)
        }
    }

    /// A component as Xcode writes it: from 0 to 1 with a point, and else from 0 to 255, in decimal or hexadecimal.
    private static func number(_ value: Any) -> Double? {
        if let number = value as? Double { return number }
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces) else { return nil }
        if text.hasPrefix("0x") || text.hasPrefix("0X") { return Int(text.dropFirst(2), radix: 16).map { Double($0) / 255 } }
        if text.contains(".") { return Double(text) }
        return Int(text).map { Double($0) / 255 }
    }

    /// The light of a component of linear sRGB, as sRGB writes it; beyond 0 and 1 the curve goes on the other way.
    private static func encoded(_ value: Double) -> Double {
        let size = abs(value)
        let curve = size <= 0.0031308 ? 12.92 * size : 1.055 * pow(size, 1 / 2.4) - 0.055
        return value < 0 ? -curve : curve
    }

    private static func linear(_ value: Double) -> Double {
        let size = abs(value)
        let line = size <= 0.04045 ? size / 12.92 : pow((size + 0.055) / 1.055, 2.4)
        return value < 0 ? -line : line
    }

    /// A color of Display P3 in sRGB: both have the white of D65 and the curve of sRGB, so only the primaries change.
    private static func fromDisplayP3(_ red: Double, _ green: Double, _ blue: Double) -> (Double, Double, Double) {
        let (r, g, b) = (linear(red), linear(green), linear(blue))
        return (encoded(1.2249401763 * r - 0.2249401763 * g),
                encoded(-0.0420569547 * r + 1.0420569547 * g),
                encoded(-0.0196375546 * r - 0.0786360456 * g + 1.0982736001 * b))
    }

    // MARK: - Images

    private struct File {
        var url: URL
        var scale: Double
        var isDark: Bool
    }

    private static func images(in folder: URL) -> [File] {
        lock.lock()
        if let known = files[folder] {
            lock.unlock()
            return known
        }
        lock.unlock()
        let read = readImages(in: folder)
        lock.lock()
        files[folder] = read
        lock.unlock()
        return read
    }

    private static func readImages(in folder: URL) -> [File] {
        let entries = (contents(of: folder)?["images"] as? [[String: Any]] ?? []).filter(isForTheMac)
        var chosen: [String: (entry: [String: Any], file: File)] = [:]
        for entry in entries {
            guard let name = entry["filename"] as? String else { continue }
            let kind = appearance(of: entry)
            guard kind != .contrast else { continue }
            let scaleText = (entry["scale"] as? String ?? "1x").dropLast()
            guard let scale = Double(scaleText), scale == 1 || scale == 2 else { continue }
            let file = File(url: folder.appendingPathComponent(name), scale: scale, isDark: kind == .dark)
            let key = "\(scale) \(file.isDark)"
            if chosen[key] == nil || entry["idiom"] as? String == "mac" { chosen[key] = (entry, file) }
        }
        return chosen.values.map(\.file)
    }

    /// The width and height written in the header of a PNG or JPEG file, without decoding it.
    private static func pixelSize(of url: URL) -> (width: Int, height: Int)? {
        guard let data = try? Data(contentsOf: url), data.count > 24 else { return nil }
        let bytes = [UInt8](data)
        func big(_ at: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 << 8 | Int(bytes[at + $1]) } }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return (big(16, 4), big(20, 4)) }
        guard bytes.starts(with: [0xFF, 0xD8]) else { return nil }
        var at = 2
        while at + 9 < bytes.count, bytes[at] == 0xFF {
            let marker = bytes[at + 1], length = big(at + 2, 2)
            if (0xC0...0xCF).contains(marker), marker != 0xC4, marker != 0xC8, marker != 0xCC {
                return (big(at + 7, 2), big(at + 5, 2))
            }
            at += 2 + length
        }
        return nil
    }
}
