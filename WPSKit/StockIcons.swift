import AppKit
import Foundation

/// One entry of the curated tag palette (`31-tag-colors.md §5`).
public struct WPSTagPaletteEntry: Sendable, Hashable {
    public let name: String
    public let color: WPSColor

    public init(name: String, color: WPSColor) {
        self.name = name
        self.color = color
    }
}

/// The tag colour vocabulary: the artwork's own lit face (the base every
/// picked colour is scaled from), the curated saturated palette, and the
/// silent clamp that keeps a hand-picked colour inside the range where the
/// two-tone glyph still reads (`31 §5`, `§11`).
public enum WPSTagPalette {
    /// `icons/tag.png`'s lit face, `#F37B2A`. The transform maps this exact
    /// colour onto whatever the owner picks, so it is a soft dependency on the
    /// shipped asset — asserted by a test rather than trusted (`31 §11`).
    public static let base = WPSColor(red: 243 / 255, green: 123 / 255, blue: 42 / 255)

    /// Orange is deliberately absent: it *is* Default (`31` decision 6), and
    /// offering both would suggest a difference that does not exist.
    public static let entries: [WPSTagPaletteEntry] = [
        WPSTagPaletteEntry(name: "Red", color: WPSColor(hex: 0xD6_3A_30)),
        WPSTagPaletteEntry(name: "Amber", color: WPSColor(hex: 0xE0_9E_20)),
        WPSTagPaletteEntry(name: "Green", color: WPSColor(hex: 0x4A_96_3A)),
        WPSTagPaletteEntry(name: "Teal", color: WPSColor(hex: 0x1E_8C_8E)),
        WPSTagPaletteEntry(name: "Blue", color: WPSColor(hex: 0x28_69_C8)),
        WPSTagPaletteEntry(name: "Purple", color: WPSColor(hex: 0x84_4A_B6)),
        WPSTagPaletteEntry(name: "Graphite", color: WPSColor(hex: 0x78_78_82)),
    ]

    /// Below this the brightness scale collapses both faces toward black: the
    /// glyph reads as a blob and fights its own gray keyring.
    public static let minimumBrightness = 0.35
    /// A pick this desaturated is a neutral, and a *bright* neutral is the
    /// other degenerate case — near-white faces disappear against a light
    /// canvas — so neutrals are additionally capped in brightness.
    ///
    /// Note this is **not** a saturation floor. `31 §11` proposed one at 0.25,
    /// but the owner's own Graphite entry sits at 0.08 and renders correctly
    /// (`reference/tag-colors.png`): scaling saturation toward zero keeps the
    /// two faces' *brightness* relationship, which is what makes the shading
    /// read. Only the brightness rules are real (ADR-0080).
    public static let neutralSaturation = 0.15
    public static let maximumNeutralBrightness = 0.75

    /// What "no colour set" actually *looks* like — `31` decision 6, "nil means
    /// default orange", stated once so no surface can decide otherwise.
    ///
    /// The icon path gets this for free: a nil colour returns the untouched
    /// artwork, whose lit face **is** `base`. Any surface that paints a fill of
    /// its own — the Details/Mail View pills (`§8`) — has to resolve nil
    /// explicitly, and painting it neutral instead made an uncoloured tag's pill
    /// disagree with its own icon (ADR-0106).
    public static func effectiveColor(_ color: WPSColor?) -> WPSColor {
        color ?? base
    }

    /// "Other…" clamps rather than refuses, and does so silently (`31 §11`).
    public static func clamped(_ color: WPSColor) -> WPSColor {
        let hsb = WPSStockIcon.hsb(color.red, color.green, color.blue)
        let ceiling = hsb.saturation < neutralSaturation ? maximumNeutralBrightness : 1
        let brightness = min(max(hsb.brightness, minimumBrightness), ceiling)
        guard brightness != hsb.brightness else { return color }
        let rgb = WPSStockIcon.rgb(hsb.hue, hsb.saturation, brightness)
        return WPSColor(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

extension WPSColor {
    /// Convenience for the literal palette above; the stored value is still an
    /// ordinary sRGB triple.
    public init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }

    /// WCAG relative luminance of the sRGB triple.
    public var relativeLuminance: Double {
        func linear(_ channel: Double) -> Double {
            let c = min(max(channel, 0), 1)
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// Black or white, whichever has the higher WCAG contrast ratio against
    /// this colour used as a fill. Picking by contrast rather than by a
    /// luminance threshold matters for the mid-tones in the tag palette: every
    /// curated colour clears 4.5:1 this way, and Amber and Graphite would not
    /// under a naive `luminance > 0.5` rule.
    public var preferredForeground: WPSColor {
        let luminance = relativeLuminance
        let onWhite = 1.05 / (luminance + 0.05)
        let onBlack = (luminance + 0.05) / 0.05
        return onBlack > onWhite
            ? WPSColor(red: 0, green: 0, blue: 0)
            : WPSColor(red: 1, green: 1, blue: 1)
    }
}

/// Shell-owned access to the shared stock icon vocabulary. Provider bundles
/// request these by stable name rather than carrying divergent folder copies.
public enum WPSStockIcon {
    public static func image(named name: String, size: CGFloat) async -> NSImage? {
        await MainActor.run { imageSync(named: name, size: size) }
    }

    @MainActor
    static func imageSync(named name: String, size: CGFloat) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url),
              let copy = image.copy() as? NSImage
        else { return nil }
        copy.size = NSSize(width: size, height: size)
        return copy
    }

    public static func image(data: Data, size: CGFloat) async -> NSImage? {
        await MainActor.run {
            guard let image = NSImage(data: data),
                  let copy = image.copy() as? NSImage
            else { return nil }
            copy.size = NSSize(width: size, height: size)
            return copy
        }
    }

    public static func folder(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await image(named: isOpen ? "Folder_Open" : "Folder_Closed", size: size)
    }

    /// WPS-style Drives folder: the established folder artwork plus a small
    /// drawn disk-device motif. This avoids an SF Symbol and preserves the
    /// checked source folder pixels while providing a dedicated role glyph.
    public static func drives(size: CGFloat, isOpen: Bool) async -> NSImage? {
        guard let base = await folder(size: size, isOpen: isOpen) else { return nil }
        return await MainActor.run {
            let result = NSImage(size: NSSize(width: size, height: size))
            result.lockFocus()
            base.draw(in: NSRect(x: 0, y: 0, width: size, height: size))

            let width = max(14, size * 0.38)
            let height = max(9, size * 0.24)
            let rect = NSRect(
                x: size - width - size * 0.04,
                y: size * 0.05,
                width: width,
                height: height)
            let device = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            NSColor(calibratedWhite: 0.78, alpha: 1).setFill()
            device.fill()
            NSColor(calibratedWhite: 0.25, alpha: 1).setStroke()
            device.lineWidth = max(1, size / 48)
            device.stroke()

            let slot = NSBezierPath()
            slot.move(to: NSPoint(x: rect.minX + width * 0.15, y: rect.midY + 1))
            slot.line(to: NSPoint(x: rect.maxX - width * 0.25, y: rect.midY + 1))
            NSColor(calibratedWhite: 0.42, alpha: 1).setStroke()
            slot.lineWidth = max(1, size / 64)
            slot.stroke()

            let lightRect = NSRect(
                x: rect.maxX - width * 0.18,
                y: rect.minY + height * 0.22,
                width: max(2, size * 0.045),
                height: max(2, size * 0.045))
            NSColor(calibratedRed: 0.2, green: 0.62, blue: 0.2, alpha: 1).setFill()
            NSBezierPath(ovalIn: lightRect).fill()
            result.unlockFocus()
            return result
        }
    }

    /// Tags uses the ordinary folder art with the supplied tag artwork as its
    /// role badge. Keep the glyph in the resource bundle rather than drawing a
    /// substitute so the folder and product stay visually related.
    public static func tags(size: CGFloat, isOpen: Bool) async -> NSImage? {
        guard let base = await folder(size: size, isOpen: isOpen),
              let badge = await image(named: "tag", size: size)
        else { return nil }
        return await MainActor.run {
            let result = NSImage(size: NSSize(width: size, height: size))
            result.lockFocus()
            base.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
            badge.draw(in: NSRect(x: size * 0.58, y: size * 0.04, width: size * 0.36, height: size * 0.36))
            result.unlockFocus()
            return result
        }
    }

    /// A Search Folder (`37 §3.1`): the ordinary folder art badged with a
    /// magnifier, the V1 `ObjectSearchGlyph` motif. Drawn rather than shipped as
    /// artwork because `magnifyingglass` is a system symbol and needs no resource.
    ///
    /// The glyph is coloured by a **palette symbol configuration**, deliberately
    /// *not* by V1's `fill(using: .sourceAtop)` trick. That trick only works when
    /// the symbol is alone in a freshly created image, where nothing else has
    /// alpha; drawing a backing disc into the same context first makes the disc
    /// opaque too, so the white fill paints over the whole badge and leaves a
    /// blank box (which is exactly what it did the first time).
    public static func searchFolder(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await badgedFolder(symbol: "magnifyingglass", size: size, isOpen: isOpen)
    }

    /// A Calendar View (`49 §4`): the ordinary folder art badged with a calendar
    /// glyph. Structurally identical to `searchFolder` above — same drawn badge,
    /// same palette-configuration reason for not using V1's `.sourceAtop` fill
    /// trick, just a different system symbol.
    public static func calendarFolder(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await badgedFolder(symbol: "calendar", size: size, isOpen: isOpen)
    }

    /// An Analysis (`54 §4.1`): the ordinary folder art badged with the filter
    /// funnel. The third `badgedFolder` caller, structurally identical to the
    /// two above.
    ///
    /// Additive drawing helper only — no protocol, no struct layout, nothing a
    /// separately-compiled `.wpsprovider` bundle links against changes, so this
    /// does **not** move `apiVersion` (ADR-0144's rule is about layout).
    public static func analysisFolder(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await badgedFolder(
            symbol: "line.3.horizontal.decrease", size: size, isOpen: isOpen)
    }

    /// The shared body behind `searchFolder` and `calendarFolder`: folder art
    /// plus one white system symbol on a dark disc in the lower-right corner.
    ///
    /// A dark disc behind the glyph so it reads against both the closed and open
    /// folder faces.
    private static func badgedFolder(
        symbol: String, size: CGFloat, isOpen: Bool
    ) async -> NSImage? {
        guard let base = await folder(size: size, isOpen: isOpen) else { return nil }
        return await MainActor.run {
            let badgeSide = size * 0.42
            let configuration = NSImage.SymbolConfiguration(
                pointSize: badgeSide * 0.62, weight: .heavy)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
            let badge = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
            let result = NSImage(size: NSSize(width: size, height: size))
            result.lockFocus()
            base.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
            if let badge {
                let disc = NSRect(
                    x: size - badgeSide - size * 0.03, y: size * 0.03,
                    width: badgeSide, height: badgeSide)
                NSColor(calibratedWhite: 0.15, alpha: 0.9).setFill()
                NSBezierPath(ovalIn: disc).fill()
                NSColor(calibratedWhite: 1, alpha: 0.85).setStroke()
                let ring = NSBezierPath(ovalIn: disc.insetBy(dx: 0.5, dy: 0.5))
                ring.lineWidth = max(1, size / 64)
                ring.stroke()
                badge.draw(
                    in: NSRect(
                        x: disc.midX - badge.size.width / 2,
                        y: disc.midY - badge.size.height / 2,
                        width: badge.size.width, height: badge.size.height))
            }
            result.unlockFocus()
            return result
        }
    }

    // MARK: - Tag artwork (`31-tag-colors.md §4`)

    /// The tag glyph, repainted in `color` — *both* faces of the two-tone
    /// artwork, with the gray keyring and the white hole left byte-identical.
    /// `nil` is the untouched shipped artwork, which is also what Default
    /// means (`31` decision 6).
    public static func tag(size: CGFloat, color: WPSColor?) async -> NSImage? {
        await MainActor.run { tagImage(size: size, color: color) }
    }

    /// The synchronous form, for the one caller that cannot await: the Color
    /// submenu builds its swatches while AppKit is popping the menu up. Every
    /// result is cached by (size, colour), so the 262k-pixel transform runs
    /// once per colour per session however it is reached (`31 §4`).
    @MainActor
    public static func tagImage(size: CGFloat, color: WPSColor?) -> NSImage? {
        let key = "tag|\(size)|\(color.map(colorKey) ?? "default")" as NSString
        if let cached = tagImages.cache.object(forKey: key) { return cached }
        guard let native = nativeTag(color: color),
              let sized = native.copy() as? NSImage
        else { return nil }
        sized.size = NSSize(width: size, height: size)
        tagImages.cache.setObject(sized, forKey: key)
        return sized
    }

    /// Builds the menu-sized swatch for every curated colour ahead of time.
    /// The Color submenu has to build its seven swatches synchronously while
    /// AppKit pops the menu up; paying for seven transforms in that moment is
    /// visible, paying for them once at idle startup is not. Each entry is a
    /// separate main-actor hop, so ordinary work interleaves.
    public static func prewarmTagPalette(size: CGFloat) async {
        for entry in WPSTagPalette.entries {
            _ = await tag(size: size, color: entry.color)
        }
    }

    /// Recoloring happens once, at the asset's native 512, and `NSImage` scales
    /// the result: recoloring per requested size would cost more *and* produce
    /// subtly different colours per size (`31 §4`).
    @MainActor
    private static func nativeTag(color: WPSColor?) -> NSImage? {
        guard let color else { return imageSync(named: "tag", size: nativeTagSize) }
        let key = colorKey(color) as NSString
        if let cached = tagNatives.cache.object(forKey: key) { return cached }
        guard let url = Bundle.main.url(forResource: "tag", withExtension: "png"),
              let data = try? Data(contentsOf: url),
              let recolored = recoloredTag(pngData: data, to: color)
        else { return imageSync(named: "tag", size: nativeTagSize) }
        tagNatives.cache.setObject(recolored, forKey: key)
        return recolored
    }

    /// The HSB transfer of `31 §4`, exposed for the invariant test.
    ///
    /// Every pixel keeps its alpha, including fully transparent ones. Hue is
    /// set to the target's; saturation and brightness are *scaled* by the
    /// target's ratio against the artwork's lit face rather than replaced,
    /// which is what keeps the lit and shaded faces distinct instead of
    /// collapsing the glyph to one flat shade. The result is blended back over
    /// the original by a smoothstep on the source saturation, so the near-gray
    /// keyring (and the antialiased boundary against it) is untouched and no
    /// colored fringe appears.
    public static func recoloredTag(pngData: Data, to color: WPSColor) -> NSImage? {
        guard let source = NSBitmapImageRep(data: pngData),
              source.bitsPerSample == 8, source.samplesPerPixel == 4,
              !source.isPlanar,
              source.bitmapFormat.contains(.alphaNonpremultiplied),
              !source.bitmapFormat.contains(.floatingPointSamples),
              let sourceBytes = source.bitmapData
        else { return nil }

        let width = source.pixelsWide, height = source.pixelsHigh
        let rowBytes = source.bytesPerRow
        var pixels = [UInt8](repeating: 0, count: rowBytes * height)
        pixels.withUnsafeMutableBytes {
            _ = memcpy($0.baseAddress!, sourceBytes, rowBytes * height)
        }

        let base = hsb(WPSTagPalette.base.red, WPSTagPalette.base.green, WPSTagPalette.base.blue)
        let target = hsb(color.red, color.green, color.blue)
        let saturationScale = base.saturation > 0 ? target.saturation / base.saturation : 1
        let brightnessScale = base.brightness > 0 ? target.brightness / base.brightness : 1

        // The artwork is flat art: a few hundred distinct RGBA values across
        // 262k pixels. Memoizing the per-pixel function by packed pixel turns
        // the HSB math into ~1,000 evaluations instead of 262,144.
        var transformed: [UInt32: UInt32] = [:]
        transformed.reserveCapacity(2048)

        pixels.withUnsafeMutableBufferPointer { buffer in
            for y in 0..<height {
                let row = y * rowBytes
                for x in 0..<width {
                    let i = row + x * 4
                    let alpha = buffer[i + 3]
                    if alpha == 0 { continue }
                    let packed = UInt32(buffer[i]) << 16 | UInt32(buffer[i + 1]) << 8
                        | UInt32(buffer[i + 2])
                    let result: UInt32
                    if let memoized = transformed[packed] {
                        result = memoized
                    } else {
                        result = recolor(
                            packed: packed, targetHue: target.hue,
                            saturationScale: saturationScale, brightnessScale: brightnessScale)
                        transformed[packed] = result
                    }
                    buffer[i] = UInt8(result >> 16 & 0xFF)
                    buffer[i + 1] = UInt8(result >> 8 & 0xFF)
                    buffer[i + 2] = UInt8(result & 0xFF)
                }
            }
        }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bitmapFormat: source.bitmapFormat,
            bytesPerRow: rowBytes, bitsPerPixel: 32),
            let destination = rep.bitmapData
        else { return nil }
        pixels.withUnsafeBytes { _ = memcpy(destination, $0.baseAddress!, rowBytes * height) }
        rep.size = NSSize(width: nativeTagSize, height: nativeTagSize)

        let image = NSImage(size: NSSize(width: nativeTagSize, height: nativeTagSize))
        image.addRepresentation(rep)
        return image
    }

    private static func recolor(
        packed: UInt32, targetHue: Double, saturationScale: Double, brightnessScale: Double
    ) -> UInt32 {
        let red = Double(packed >> 16 & 0xFF) / 255
        let green = Double(packed >> 8 & 0xFF) / 255
        let blue = Double(packed & 0xFF) / 255
        let source = hsb(red, green, blue)
        let weight = smoothstep(0.22, 0.45, source.saturation)
        guard weight > 0 else { return packed }
        let tinted = rgb(
            targetHue,
            min(source.saturation * saturationScale, 1),
            min(source.brightness * brightnessScale, 1))
        let out = (
            red + (tinted.red - red) * weight,
            green + (tinted.green - green) * weight,
            blue + (tinted.blue - blue) * weight)
        return UInt32(byte(out.0)) << 16 | UInt32(byte(out.1)) << 8 | UInt32(byte(out.2))
    }

    private static func byte(_ value: Double) -> UInt8 {
        UInt8(min(max((value * 255).rounded(), 0), 255))
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    static func hsb(
        _ red: Double, _ green: Double, _ blue: Double
    ) -> (hue: Double, saturation: Double, brightness: Double) {
        let maximum = max(red, green, blue), minimum = min(red, green, blue)
        let delta = maximum - minimum
        var hue = 0.0
        if delta > 0 {
            if maximum == red {
                hue = (green - blue) / delta
            } else if maximum == green {
                hue = 2 + (blue - red) / delta
            } else {
                hue = 4 + (red - green) / delta
            }
            hue /= 6
            if hue < 0 { hue += 1 }
        }
        return (hue, maximum == 0 ? 0 : delta / maximum, maximum)
    }

    static func rgb(
        _ hue: Double, _ saturation: Double, _ brightness: Double
    ) -> (red: Double, green: Double, blue: Double) {
        guard saturation > 0 else { return (brightness, brightness, brightness) }
        let sector = floor(hue * 6)
        let fraction = hue * 6 - sector
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - saturation * fraction)
        let t = brightness * (1 - saturation * (1 - fraction))
        switch Int(sector) % 6 {
        case 0: return (brightness, t, p)
        case 1: return (q, brightness, p)
        case 2: return (p, brightness, t)
        case 3: return (p, q, brightness)
        case 4: return (t, p, brightness)
        default: return (brightness, p, q)
        }
    }

    private static func colorKey(_ color: WPSColor) -> String {
        "\(byte(color.red)),\(byte(color.green)),\(byte(color.blue))"
    }

    /// `icons/tag.png` is 512×512; the recolor and both caches work in that
    /// space so the result is size-independent.
    static let nativeTagSize: CGFloat = 512

    private final class ImageCache: @unchecked Sendable {
        let cache = NSCache<NSString, NSImage>()
    }
    /// Keyed by colour only — the recolored native artwork.
    private static let tagNatives = ImageCache()
    /// Keyed by (size, colour); the key carries the colour, so nothing ever
    /// needs invalidating when a tag is recolored.
    private static let tagImages = ImageCache()

    /// WPS-style template icon: the paper-stack backdrop with the template's
    /// product icon composited onto the front page, reduced and offset to
    /// match `Template_Stack.png`'s printed page geometry.
    public static func templateComposite(product: NSImage?, size: CGFloat) async -> NSImage? {
        guard let stack = await image(named: "Template_Stack", size: size) else { return product }
        guard let product else { return stack }
        return await MainActor.run {
            let result = NSImage(size: NSSize(width: size, height: size))
            result.lockFocus()
            stack.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
            let productRect = NSRect(
                x: size * 0.075,
                y: size * 0.06,
                width: size * 0.7,
                height: size * 0.7)
            product.draw(in: productRect)
            result.unlockFocus()
            return result
        }
    }
}
