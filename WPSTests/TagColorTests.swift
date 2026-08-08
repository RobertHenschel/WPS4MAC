import AppKit
import XCTest
@testable import WPSKit

/// `31-tag-colors.md §9`. The interesting test is the recolor invariant: the
/// output histogram must be the input histogram, hue-shifted — same two faces
/// in the source's proportion, the keyring byte-identical, alpha untouched.
/// Everything else in this feature is a consequence of that transform being
/// right.
@MainActor
final class TagColorTests: XCTestCase {
    private let blue = WPSColor(hex: 0x28_69_C8)

    // MARK: - The artwork

    /// `WPSStockIcon` reads the stock icons out of `Bundle.main`, which is the
    /// host app under a scheme-hosted run and the `xctest` tool itself under
    /// the direct-bundle run this sandbox has to use (`testmanagerd` is
    /// unreachable here). The pixel tests do not need the host app: they read
    /// the same artwork out of the built `WPS.app` sitting next to the test
    /// bundle, so the invariant is covered either way.
    private func tagArtworkData() throws -> Data {
        if let url = Bundle.main.url(forResource: "tag", withExtension: "png") {
            return try Data(contentsOf: url)
        }
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let url = products.appendingPathComponent("WPS.app/Contents/Resources/tag.png")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("no host app and no built WPS.app beside the test bundle")
        }
        return try Data(contentsOf: url)
    }

    /// The two tests that go through the `NSImage` API rather than the pixel
    /// transform genuinely need `Bundle.main` to be the app.
    private func requireHostApp() throws {
        try XCTSkipIf(
            Bundle.main.url(forResource: "tag", withExtension: "png") == nil,
            "WPSStockIcon loads from Bundle.main; run scheme-hosted to cover this")
    }

    private func pixels(_ image: NSImage) throws -> (
        rep: NSBitmapImageRep, bytes: [UInt8]
    ) {
        let rep = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
        let data = try XCTUnwrap(rep.bitmapData)
        let count = rep.bytesPerRow * rep.pixelsHigh
        return (rep, Array(UnsafeBufferPointer(start: data, count: count)))
    }

    private func histogram(_ rep: NSBitmapImageRep, _ bytes: [UInt8]) -> [UInt32: Int] {
        var counts: [UInt32: Int] = [:]
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                let i = y * rep.bytesPerRow + x * 4
                let packed = UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16
                    | UInt32(bytes[i + 2]) << 8 | UInt32(bytes[i + 3])
                counts[packed, default: 0] += 1
            }
        }
        return counts
    }

    private func packed(_ red: UInt8, _ green: UInt8, _ blue: UInt8) -> UInt32 {
        UInt32(red) << 24 | UInt32(green) << 16 | UInt32(blue) << 8 | 0xFF
    }

    /// The transform maps the artwork's lit face onto the picked colour, so a
    /// re-cut of `tag.png` with different oranges would silently mis-map every
    /// colour. Fail here instead (`31 §11`).
    func testShippedArtworkStillCarriesTheBaseReferenceColor() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try tagArtworkData()))
        let bytes = try XCTUnwrap(rep.bitmapData)
        let counts = histogram(rep, Array(
            UnsafeBufferPointer(start: bytes, count: rep.bytesPerRow * rep.pixelsHigh)))
        XCTAssertEqual(rep.pixelsWide, 512)
        XCTAssertEqual(rep.pixelsHigh, 512)
        XCTAssertEqual(counts[packed(243, 123, 42)], 47_382, "lit face #F37B2A")
        XCTAssertEqual(counts[packed(229, 103, 34)], 49_961, "shaded face #E56722")
        XCTAssertEqual(counts[packed(201, 210, 217)], 12_325, "lit keyring #C9D2D9")
        XCTAssertEqual(counts[packed(183, 196, 204)], 7_943, "shaded keyring #B7C4CC")
        XCTAssertEqual(
            WPSStockIcon.hsb(
                WPSTagPalette.base.red, WPSTagPalette.base.green, WPSTagPalette.base.blue
            ).brightness,
            243.0 / 255,
            accuracy: 1e-9)
    }

    /// The whole feature in one assertion: two faces in the source's
    /// proportion, the picked colour landing exactly on the lit face, the
    /// shaded face proportionally darker, the keyring byte-identical, and alpha
    /// untouched pixel-for-pixel.
    func testRecolorPreservesBothFacesTheKeyringAndAlpha() throws {
        let sourceData = try tagArtworkData()
        let sourceRep = try XCTUnwrap(NSBitmapImageRep(data: sourceData))
        let sourceBytes = try XCTUnwrap(sourceRep.bitmapData)
        let source = Array(UnsafeBufferPointer(
            start: sourceBytes, count: sourceRep.bytesPerRow * sourceRep.pixelsHigh))

        let recolored = try XCTUnwrap(WPSStockIcon.recoloredTag(pngData: sourceData, to: blue))
        let (rep, bytes) = try pixels(recolored)
        XCTAssertEqual(rep.pixelsWide, sourceRep.pixelsWide)
        XCTAssertEqual(rep.pixelsHigh, sourceRep.pixelsHigh)
        XCTAssertEqual(rep.bytesPerRow, sourceRep.bytesPerRow)

        let counts = histogram(rep, bytes)
        // The lit face lands exactly on the requested colour…
        XCTAssertEqual(counts[packed(40, 105, 200)], 47_382, "lit face is the picked colour")
        // …and the shaded face stays a distinct, darker second shade, in the
        // source's proportion. One antialiased pixel rounds across the
        // boundary, so this is a tolerance, not an equality (`31 §4`).
        let shaded = try XCTUnwrap(counts[packed(33, 96, 188)], "shaded face #2160BC")
        XCTAssertEqual(shaded, 49_961, accuracy: 4)

        let lit = WPSStockIcon.hsb(40 / 255, 105 / 255, 200 / 255)
        let dark = WPSStockIcon.hsb(33 / 255, 96 / 255, 188 / 255)
        XCTAssertLessThan(dark.brightness, lit.brightness, "the shaded face must stay darker")
        // The source's own relationship, preserved rather than invented:
        // 0.898 / 0.953 brightness and 0.8515 / 0.8272 saturation.
        XCTAssertEqual(dark.brightness / lit.brightness, 0.898 / 0.953, accuracy: 0.01)
        XCTAssertEqual(dark.saturation / lit.saturation, 0.8515 / 0.8272, accuracy: 0.01)

        // The keyring and the white hole are neutral hardware and never recolor.
        XCTAssertEqual(counts[packed(201, 210, 217)], 12_325)
        XCTAssertEqual(counts[packed(183, 196, 204)], 7_943)

        // Alpha is never modified, transparent pixels included.
        var alphaMismatches = 0
        for i in stride(from: 3, to: source.count, by: 4) where source[i] != bytes[i] {
            alphaMismatches += 1
        }
        XCTAssertEqual(alphaMismatches, 0, "alpha must be untouched pixel-for-pixel")

        // Fully transparent pixels keep their colour bytes too.
        var transparentTouched = 0
        for i in stride(from: 0, to: source.count, by: 4) where source[i + 3] == 0 {
            if Array(source[i..<(i + 4)]) != Array(bytes[i..<(i + 4)]) { transparentTouched += 1 }
        }
        XCTAssertEqual(transparentTouched, 0)
    }

    /// Every curated entry must produce two distinct chromatic shades in the
    /// source's proportion — including Graphite, the least saturated one, where
    /// a naive transform flattens the glyph.
    func testEveryPaletteEntryKeepsTwoShadesAndTheKeyring() throws {
        let sourceData = try tagArtworkData()
        for entry in WPSTagPalette.entries {
            let recolored = try XCTUnwrap(
                WPSStockIcon.recoloredTag(pngData: sourceData, to: entry.color))
            let (rep, bytes) = try pixels(recolored)
            let counts = histogram(rep, bytes)
            let chromatic = counts
                .filter { $0.key & 0xFF == 0xFF && $0.value > 1_000 }
                .filter { $0.key != packed(201, 210, 217) && $0.key != packed(183, 196, 204) }
                .sorted { $0.value > $1.value }
            XCTAssertEqual(chromatic.count, 2, "\(entry.name) should keep exactly two faces")
            let shadedCount = chromatic.first?.value ?? 0
            let litCount = chromatic.last?.value ?? 0
            XCTAssertEqual(shadedCount, 49_961, accuracy: 20, entry.name)
            XCTAssertEqual(litCount, 47_382, accuracy: 20, entry.name)

            let lit = try XCTUnwrap(chromatic.last?.key)
            XCTAssertEqual(
                lit, packed(
                    UInt8((entry.color.red * 255).rounded()),
                    UInt8((entry.color.green * 255).rounded()),
                    UInt8((entry.color.blue * 255).rounded())),
                "\(entry.name)'s lit face must be exactly the picked colour")
            XCTAssertEqual(counts[packed(201, 210, 217)], 12_325, entry.name)
            XCTAssertEqual(counts[packed(183, 196, 204)], 7_943, entry.name)
        }
    }

    func testNilColorIsTheUntouchedArtwork() throws {
        try requireHostApp()
        let plain = try XCTUnwrap(WPSStockIcon.imageSync(named: "tag", size: 64))
        let defaulted = try XCTUnwrap(WPSStockIcon.tagImage(size: 64, color: nil))
        let (plainRep, plainBytes) = try pixels(plain)
        let (defaultRep, defaultBytes) = try pixels(defaulted)
        XCTAssertEqual(plainRep.pixelsWide, defaultRep.pixelsWide)
        XCTAssertEqual(plainBytes, defaultBytes)
        XCTAssertEqual(defaulted.size, NSSize(width: 64, height: 64))
    }

    /// The cache is the design, not an optimization: without it a 262k-pixel
    /// transform would run per icon per row (`31 §4`, `§12`).
    func testImagesAreCachedPerSizeAndColorAndDoNotCollide() throws {
        try requireHostApp()
        let first = try XCTUnwrap(WPSStockIcon.tagImage(size: 32, color: blue))
        let second = try XCTUnwrap(WPSStockIcon.tagImage(size: 32, color: blue))
        XCTAssertTrue(first === second)

        let otherSize = try XCTUnwrap(WPSStockIcon.tagImage(size: 48, color: blue))
        XCTAssertFalse(first === otherSize)
        XCTAssertEqual(otherSize.size, NSSize(width: 48, height: 48))

        let otherColor = try XCTUnwrap(
            WPSStockIcon.tagImage(size: 32, color: WPSColor(hex: 0xD6_3A_30)))
        XCTAssertFalse(first === otherColor)
        let (_, blueBytes) = try pixels(first)
        let (_, redBytes) = try pixels(otherColor)
        XCTAssertNotEqual(blueBytes, redBytes)
    }

    // MARK: - Palette

    func testPaletteMatchesThePlanAndExcludesOrange() {
        XCTAssertEqual(
            WPSTagPalette.entries.map(\.name),
            ["Red", "Amber", "Green", "Teal", "Blue", "Purple", "Graphite"])
        XCTAssertEqual(WPSTagPalette.entries.first?.color, WPSColor(hex: 0xD6_3A_30))
        XCTAssertEqual(WPSTagPalette.base, WPSColor(hex: 0xF3_7B_2A))
        // Orange is Default; offering both would imply a difference that does
        // not exist (`31` decisions 6 and 7).
        XCTAssertFalse(WPSTagPalette.entries.contains { $0.color == WPSTagPalette.base })
    }

    /// "Other…" clamps rather than refuses, silently (`31 §11`, ADR-0080).
    func testOtherColorsAreClampedIntoTheRangeWhereTheGlyphStillReads() {
        let nearBlack = WPSTagPalette.clamped(WPSColor(red: 0.02, green: 0.02, blue: 0.05))
        let dark = WPSStockIcon.hsb(nearBlack.red, nearBlack.green, nearBlack.blue)
        XCTAssertEqual(dark.brightness, WPSTagPalette.minimumBrightness, accuracy: 1e-9)

        // A bright neutral is the other degenerate pick: near-white faces
        // vanish against a light canvas, so neutrals are capped.
        let white = WPSTagPalette.clamped(WPSColor(red: 1, green: 1, blue: 1))
        let capped = WPSStockIcon.hsb(white.red, white.green, white.blue)
        XCTAssertEqual(capped.brightness, WPSTagPalette.maximumNeutralBrightness, accuracy: 1e-9)

        // A saturated colour is never capped, however bright: the shipped
        // orange itself sits at brightness 0.95.
        XCTAssertEqual(WPSTagPalette.clamped(WPSTagPalette.base), WPSTagPalette.base)

        // Every curated entry survives the clamp untouched — Graphite included,
        // at saturation 0.08, which a naive saturation floor would have moved.
        for entry in WPSTagPalette.entries {
            XCTAssertEqual(WPSTagPalette.clamped(entry.color), entry.color, entry.name)
        }
        let graphite = try? XCTUnwrap(WPSTagPalette.entries.last?.color)
        let graphiteHSB = WPSStockIcon.hsb(
            graphite?.red ?? 0, graphite?.green ?? 0, graphite?.blue ?? 0)
        XCTAssertLessThan(graphiteHSB.saturation, WPSTagPalette.neutralSaturation)
        XCTAssertLessThan(graphiteHSB.brightness, WPSTagPalette.maximumNeutralBrightness)
    }

    /// Pill text is picked by *contrast ratio*, not by a luminance threshold
    /// (`31 §8`). Every curated colour must clear WCAG AA at 4.5:1 — Amber and
    /// Graphite would not under a naive `luminance > 0.5` rule.
    func testEveryPaletteColorGetsReadablePillText() {
        for entry in WPSTagPalette.entries + [WPSTagPaletteEntry(
            name: "Orange", color: WPSTagPalette.base)]
        {
            let foreground = entry.color.preferredForeground
            XCTAssertTrue(
                foreground == WPSColor(red: 0, green: 0, blue: 0)
                    || foreground == WPSColor(red: 1, green: 1, blue: 1),
                "\(entry.name) must resolve to plain black or white")
            let fill = entry.color.relativeLuminance
            let text = foreground.relativeLuminance
            let ratio = (max(fill, text) + 0.05) / (min(fill, text) + 0.05)
            XCTAssertGreaterThan(ratio, 4.5, "\(entry.name) pill text contrast")
        }

        // The rule is "whichever contrasts better", so both extremes flip.
        XCTAssertEqual(
            WPSColor(red: 1, green: 1, blue: 1).preferredForeground,
            WPSColor(red: 0, green: 0, blue: 0))
        XCTAssertEqual(
            WPSColor(red: 0, green: 0, blue: 0).preferredForeground,
            WPSColor(red: 1, green: 1, blue: 1))
    }

    /// The owner reported uncoloured tags drawing **grey** pills beside their
    /// own **orange** icons (ADR-0106). Both surfaces now resolve nil through
    /// one rule, so the pill of a tag that has never been coloured is exactly
    /// the colour its glyph already paints.
    func testAnUncolouredTagPaintsTheDefaultOrange() {
        XCTAssertEqual(WPSTagPalette.effectiveColor(nil), WPSTagPalette.base)
        XCTAssertEqual(WPSTagPalette.effectiveColor(WPSTagPalette.base), WPSTagPalette.base)
        for entry in WPSTagPalette.entries {
            XCTAssertEqual(WPSTagPalette.effectiveColor(entry.color), entry.color, entry.name)
        }
        // And it stays legible: the default is the one fill that used to get
        // `.labelColor` text regardless of appearance.
        let foreground = WPSTagPalette.effectiveColor(nil).preferredForeground
        let fill = WPSTagPalette.base.relativeLuminance
        let text = foreground.relativeLuminance
        XCTAssertGreaterThan((max(fill, text) + 0.05) / (min(fill, text) + 0.05), 4.5)
    }

    /// A canary against an unintended bump. 8 is plan 49's deliberate one
    /// (`ProviderCalendarEvent.calendarID`, a struct-layout change across the
    /// bundle boundary); tag colours themselves still add nothing to the
    /// contract.
    func testKitAPIVersionIsTheDeliberateOne() {
        XCTAssertEqual(WPSKitInfo.apiVersion, 9)
    }
}

/// The write path (`31 §6`): the payload field, the deliberate absence of a
/// `lastUsedAt` bump, and the snapshot deletion without which a desktop shadow
/// of a recolored tag paints the old colour out of SQLite on the next cold
/// start.
@MainActor
final class TagColorWriteTests: XCTestCase {
    private let blue = WPSColor(hex: 0x28_69_C8)

    /// Tags created before this slice have no `color` key and must keep
    /// decoding — with the schema version still 1, since an optional field
    /// does not warrant a bump (`31 §3`).
    func testPayloadWithoutColorDecodesAsDefaultOrange() throws {
        let legacy: [String: Any] = [
            "schemaVersion": 1,
            "lastUsedAt": Date(timeIntervalSinceReferenceDate: 500),
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: legacy, format: .binary, options: 0)
        let payload = try WPTagPayload.decode(data)
        XCTAssertNil(payload.color)
        XCTAssertEqual(payload.lastUsedAt, Date(timeIntervalSinceReferenceDate: 500))
        XCTAssertTrue(payload.groupByType)
        XCTAssertEqual(payload.schemaVersion, 1)
        XCTAssertEqual(WPTagPayload.currentSchemaVersion, 1)
    }

    func testColorRoundTripsThroughThePayload() throws {
        var payload = WPTagPayload()
        payload.color = blue
        let decoded = try WPTagPayload.decode(try payload.encoded())
        XCTAssertEqual(decoded.color, blue)
        XCTAssertEqual(decoded.schemaVersion, 1)

        payload.color = nil
        XCTAssertNil(try WPTagPayload.decode(try payload.encoded()).color)
    }

    private struct Harness {
        let ini: WPINIStore
        let handles: WPHandleRegistry
        let abstracts: WPAbstractObjectService
        let snapshots: WPSnapshotStore
        let shadows: WPShadowService
        let service: WPTagService
    }

    private func makeHarness() async throws -> Harness {
        let ini = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: ini)
        let active = WPActiveObjectTable()
        let manager = WPClassManager(
            handleRegistry: handles, activeObjects: active, store: ini)
        let abstracts = WPAbstractObjectService(
            store: ini, handleRegistry: handles, classManager: manager)
        let snapshots = WPSnapshotStore(store: ini)
        let creation = WPObjectCreationService(
            classManager: manager, handleRegistry: handles,
            abstractObjects: abstracts, providerResolver: { _ in nil })
        let shadows = WPShadowService(
            classManager: manager, creation: creation,
            abstractObjects: abstracts, snapshots: snapshots)
        let runtime = WPSRuntime(
            store: ini, handleRegistry: handles, classManager: manager,
            activeObjects: active, uriProviderResolver: { _ in nil },
            objectProviderResolver: { _ in nil })
        // Shadow awaken is offline (`29 §4`): the shell supplies target state
        // from the resolution service, so wire it as `WorkspaceController` does.
        await manager.registerBuiltInShellClasses(
            store: ini,
            snapshots: snapshots,
            shadowState: { [weak shadows] handle in await shadows?.state(for: handle) })
        await manager.register(WPClassDescriptor(
            className: ShellClassName.tag,
            parentClassName: "WPAbstractFolder",
            providerID: shellProviderID,
            defaultCapabilities: [.open, .container],
            awaken: { identity, handle in
                guard case .abstract(let recordID) = identity,
                      let record = try await ini.abstractRecord(withID: recordID)
                else { throw WPSRuntimeError.invalidStoredIdentity }
                let state = try WPAbstractStateEnvelope.decode(
                    properties: record.properties, className: record.className)
                return WPTag(
                    recordID: recordID, title: state.title, handle: handle,
                    style: state.style, presentation: state.containerPresentation,
                    payload: try WPTagPayload.decode(state.providerPayload))
            }))
        return Harness(
            ini: ini, handles: handles, abstracts: abstracts, snapshots: snapshots,
            shadows: shadows,
            service: WPTagService(
                shadows: shadows, abstractObjects: abstracts, store: ini,
                handles: handles, runtime: runtime, classManager: manager,
                snapshots: snapshots))
    }

    private func makeTag(
        _ harness: Harness, title: String = "Work", lastUsedAt: Date? = nil,
        in location: WPHandle? = nil
    ) async throws -> WPTag {
        let created = try await harness.abstracts.create(
            className: ShellClassName.tag,
            locationHandle: location,
            state: WPAbstractStateEnvelope(
                title: title,
                providerPayload: try WPTagPayload(lastUsedAt: lastUsedAt).encoded()))
        return try XCTUnwrap(created as? WPTag)
    }

    func testSetColorPersistsWithoutBumpingLastUsedAndClearsBackToDefault() async throws {
        let harness = try await makeHarness()
        let used = Date(timeIntervalSinceReferenceDate: 1_000)
        let tag = try await makeTag(harness, lastUsedAt: used)
        XCTAssertNil(tag.payload.color)

        try await harness.service.setColor(blue, on: tag)
        var stored = try WPTagPayload.decode(
            try await harness.abstracts.state(for: tag.recordID).providerPayload)
        XCTAssertEqual(stored.color, blue)
        // Recoloring a tag is not *using* it (`27` decision 5).
        XCTAssertEqual(stored.lastUsedAt, used)
        XCTAssertTrue(stored.groupByType)
        let read = try await harness.service.color(recordID: tag.recordID)
        XCTAssertEqual(read, blue)

        // The re-awakened object carries the colour into its icon request.
        let resolved = try await harness.service.tag(withRecordID: tag.recordID)
        let reawakened = try XCTUnwrap(resolved)
        XCTAssertEqual(reawakened.payload.color, blue)

        try await harness.service.setColor(nil, on: reawakened)
        stored = try WPTagPayload.decode(
            try await harness.abstracts.state(for: tag.recordID).providerPayload)
        XCTAssertNil(stored.color)
        XCTAssertEqual(stored.lastUsedAt, used)
    }

    /// The trap of `31 §6.3`. `WPShadow.icon` falls back to the persisted
    /// snapshot for an unresolved target, so a colour write that leaves the
    /// snapshot behind looks correct until the next cold start and then never
    /// self-heals.
    func testSetColorDeletesTheTagsSnapshot() async throws {
        let harness = try await makeHarness()
        let tag = try await makeTag(harness, lastUsedAt: nil)
        let handle = try XCTUnwrap(tag.handle)

        try await harness.snapshots.capture(
            tag, columnIDs: [], iconPNG: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        let captured = try await harness.snapshots.snapshot(for: handle)
        XCTAssertNotNil(captured)

        try await harness.service.setColor(blue, on: tag)
        let afterWrite = try await harness.snapshots.snapshot(for: handle)
        XCTAssertNil(
            afterWrite,
            "a stale snapshot would repaint the old colour on the next cold start")
    }

    /// The in-session half of the same trap (ADR-0081). `WPShadowService`
    /// caches the resolved target *instance*; a colour write leaves every
    /// shadow of the tag pointing at the pre-write `WPTag` until that cache
    /// entry is dropped, so a desktop favourite would keep its old colour for
    /// the rest of the session however often its window reloads.
    func testSetColorDropsTheResolvedTargetHeldForShadowsOfTheTag() async throws {
        let harness = try await makeHarness()
        let tag = try await makeTag(harness)
        let destination = try await makeTag(harness, title: "Elsewhere")
        let handle = try XCTUnwrap(tag.handle)

        let shadow = try await harness.shadows.createShadow(of: tag, in: destination)
        XCTAssertEqual(shadow.target?.uri, tag.uri)
        let cachedState = await harness.shadows.state(for: handle)
        guard case .resolved(let cached)? = cachedState else {
            return XCTFail("the shadow's target should be resolved for this session")
        }
        XCTAssertNil((cached as? WPTag)?.payload.color)

        try await harness.service.setColor(blue, on: tag)

        // Re-resolution is a background task, so the entry is either gone or
        // already replaced by an instance carrying the new colour — never the
        // pre-write one.
        var staleColor = true
        for _ in 0..<50 {
            guard case .resolved(let current)? = await harness.shadows.state(for: handle) else {
                staleColor = false
                break
            }
            staleColor = (current as? WPTag)?.payload.color == nil
            if !staleColor { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(staleColor, "shadows of the tag would keep drawing the old colour")
    }

    /// `31 §8`: the colour reaches a row's pills out of the same envelope the
    /// name comes from, keyed by the tagged object's URI.
    func testTagLabelsCarryEachTagsColorOrderedByName() async throws {
        let harness = try await makeHarness()
        let tagsFolder = try await harness.handles.mint(for: .abstract(recordID: "tags-folder"))
        try await harness.handles.bindWellKnown(.tags, to: tagsFolder)

        let purdue = try await makeTag(harness, title: "Purdue", in: tagsFolder)
        let tSystems = try await makeTag(harness, title: "T-Systems", in: tagsFolder)
        let plain = try await makeTag(harness, title: "Archive", in: tagsFolder)
        // Something to tag. Any abstract with a durable handle will do.
        let tagged = try await makeTag(harness, title: "Tagged Object")

        try await harness.service.setColor(blue, on: purdue)
        try await harness.service.setColor(WPSColor(hex: 0xD6_3A_30), on: tSystems)
        for tag in [purdue, tSystems, plain] {
            let resolved = try await harness.service.tag(withRecordID: tag.recordID)
            let fresh = try XCTUnwrap(resolved)
            _ = try await harness.shadows.createShadow(of: tagged, in: fresh)
        }

        let labels = try await harness.service.tagLabels(forDisplayIn: [tagged])
        let rowLabels = try XCTUnwrap(labels[tagged.uri])
        XCTAssertEqual(rowLabels.map(\.name), ["Archive", "Purdue", "T-Systems"])
        XCTAssertNil(rowLabels[0].color, "a tag with no colour keeps the neutral pill")
        XCTAssertEqual(rowLabels[1].color, blue)
        XCTAssertEqual(rowLabels[2].color, WPSColor(hex: 0xD6_3A_30))
    }

    /// A no-op write must stay a no-op: it would otherwise churn the record and
    /// throw away a perfectly good snapshot on every menu pick of the current
    /// colour.
    func testSettingTheSameColorTwiceDoesNothingTheSecondTime() async throws {
        let harness = try await makeHarness()
        let tag = try await makeTag(harness, lastUsedAt: nil)
        let handle = try XCTUnwrap(tag.handle)
        try await harness.service.setColor(blue, on: tag)

        try await harness.snapshots.capture(tag, columnIDs: [], iconPNG: Data([1]))
        try await harness.service.setColor(blue, on: tag)
        let kept = try await harness.snapshots.snapshot(for: handle)
        XCTAssertNotNil(kept)
    }
}
