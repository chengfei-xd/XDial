import XCTest
@testable import XDial

final class iPadLayoutTests: XCTestCase {
    func testHomeLayoutResolvesPhonePadAndMultitaskingGeometries() {
        // iPhone portrait: single column, compact dial.
        let iphonePortrait = HomeLayout.resolve(size: CGSize(width: 393, height: 852))
        XCTAssertFalse(iphonePortrait.usesTwoColumns)
        XCTAssertFalse(iphonePortrait.isSpacious)
        XCTAssertEqual(iphonePortrait.horizontalPadding, 20)
        XCTAssertLessThanOrEqual(iphonePortrait.dialDiameter, 216)

        // iPhone landscape: two columns, compact height dial.
        let iphoneLandscape = HomeLayout.resolve(size: CGSize(width: 852, height: 393))
        XCTAssertTrue(iphoneLandscape.usesTwoColumns)
        XCTAssertFalse(iphoneLandscape.isSpacious)
        XCTAssertEqual(iphoneLandscape.horizontalPadding, 32)
        XCTAssertGreaterThanOrEqual(iphoneLandscape.dialDiameter, 170)
        XCTAssertLessThanOrEqual(iphoneLandscape.dialDiameter, 240)

        // Square-ish unfolded foldable: two columns.
        let unfolded = HomeLayout.resolve(size: CGSize(width: 760, height: 800))
        XCTAssertTrue(unfolded.usesTwoColumns)
        XCTAssertTrue(unfolded.isSpacious)

        // iPad Slide Over and 1/2 Split View: single column, compact.
        let slideOver = HomeLayout.resolve(size: CGSize(width: 320, height: 820))
        XCTAssertFalse(slideOver.usesTwoColumns)
        XCTAssertFalse(slideOver.isSpacious)

        let splitHalf = HomeLayout.resolve(size: CGSize(width: 580, height: 820))
        XCTAssertFalse(splitHalf.usesTwoColumns)
        XCTAssertFalse(splitHalf.isSpacious)

        // iPad mini and 11-inch portrait: spacious centered single column.
        for size in [CGSize(width: 744, height: 1133), CGSize(width: 820, height: 1180), CGSize(width: 834, height: 1194)] {
            let layout = HomeLayout.resolve(size: size)
            XCTAssertFalse(layout.usesTwoColumns, "Expected single column for \(size)")
            XCTAssertTrue(layout.isSpacious, "Expected spacious layout for \(size)")
            XCTAssertEqual(layout.maxContentWidth, 580)
            XCTAssertEqual(layout.rightColumnTopPadding, 0)
            XCTAssertGreaterThanOrEqual(layout.dialDiameter, 240)
            XCTAssertLessThanOrEqual(layout.dialDiameter, 256)
        }

        // iPad 11-inch landscape, 13-inch portrait, and 13-inch landscape: spacious two columns.
        for size in [CGSize(width: 1180, height: 820), CGSize(width: 1024, height: 1366), CGSize(width: 1366, height: 1024)] {
            let layout = HomeLayout.resolve(size: size)
            XCTAssertTrue(layout.usesTwoColumns, "Expected two columns for \(size)")
            XCTAssertTrue(layout.isSpacious, "Expected spacious layout for \(size)")
            XCTAssertEqual(layout.maxContentWidth, 1060)
            XCTAssertEqual(layout.columnSpacing, 44)
            XCTAssertGreaterThanOrEqual(layout.dialDiameter, 250)
            XCTAssertLessThanOrEqual(layout.dialDiameter, 268)
        }
    }

    func testSettingsSplitViewThresholdAdaptsBetweenCompactAndWideSheets() {
        XCTAssertFalse(HomeLayout.usesSplitSettings(sheetWidth: 679, horizontalSizeClass: .regular, isPad: true))
        XCTAssertTrue(HomeLayout.usesSplitSettings(sheetWidth: 680, horizontalSizeClass: .regular, isPad: true))
        XCTAssertFalse(HomeLayout.usesSplitSettings(sheetWidth: 740, horizontalSizeClass: .compact, isPad: true))
        XCTAssertFalse(HomeLayout.usesSplitSettings(sheetWidth: 852, horizontalSizeClass: .compact, isPad: false))
        XCTAssertFalse(HomeLayout.usesSplitSettings(sheetWidth: 932, horizontalSizeClass: .regular, isPad: false))
    }

    func testDeviceCopyUsesPadSpecificTerminologyOnIPadAndPhoneOnIPhone() {
        for zh in [true, false] {
            let padLive = MobileDeviceCopy.liveActivityToggleTitle(isChinese: zh, isPad: true)
            XCTAssertFalse(padLive.contains("灵动岛"))
            XCTAssertFalse(padLive.contains("Dynamic Island"))

            let phoneLive = MobileDeviceCopy.liveActivityToggleTitle(isChinese: zh, isPad: false)
            XCTAssertTrue(phoneLive.contains(zh ? "灵动岛" : "Dynamic Island"))

            let padKeychain = MobileDeviceCopy.keychainStorageNote(isChinese: zh, isPad: true)
            XCTAssertTrue(padKeychain.contains("iPad"))
            XCTAssertFalse(padKeychain.contains("手机"))
            XCTAssertFalse(padKeychain.contains("iPhone"))

            let padUnlock = MobileDeviceCopy.unlockDeviceToSaveError(isChinese: zh, isPad: true)
            XCTAssertTrue(padUnlock.contains("iPad"))
            XCTAssertFalse(padUnlock.contains("手机"))
            XCTAssertFalse(padUnlock.contains("iPhone"))

            let padTailscaleHome = MobileDeviceCopy.tailscaleHomeSignInNote(isChinese: zh, isPad: true)
            XCTAssertFalse(padTailscaleHome.contains("手机"))

            let padTailscaleSignOut = MobileDeviceCopy.tailscaleSignOutMessage(isChinese: zh, isPad: true)
            XCTAssertFalse(padTailscaleSignOut.contains("手机"))

            let padFooter = MobileDeviceCopy.connectionFooter(isChinese: zh, isPad: true)
            XCTAssertTrue(padFooter.contains("iPadOS"))

            let phoneFooter = MobileDeviceCopy.connectionFooter(isChinese: zh, isPad: false)
            XCTAssertTrue(phoneFooter.contains("iOS"))
            XCTAssertFalse(phoneFooter.contains("iPadOS"))
        }

        XCTAssertEqual(MobileDeviceCopy.storageSectionSymbol(isPad: true), "ipad")
        XCTAssertEqual(MobileDeviceCopy.storageSectionSymbol(isPad: false), "iphone")

        let padNotice = DataUseNotice.sections(isChinese: true, companyPreset: false, isPad: true)
        XCTAssertEqual(padNotice.first(where: { $0.title == "数据存储与同步" })?.symbol, "ipad")
        let phoneNotice = DataUseNotice.sections(isChinese: true, companyPreset: false, isPad: false)
        XCTAssertEqual(phoneNotice.first(where: { $0.title == "数据存储与同步" })?.symbol, "iphone")
    }

    func testBuiltAppBundleDeclaresUniversalDeviceFamilyAndIPadOrientations() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        let families = info["UIDeviceFamily"] as? [Int]
        XCTAssertEqual(families, [1, 2])

        let padOrientations = Set((info["UISupportedInterfaceOrientations~ipad"] as? [String]) ?? [])
        XCTAssertEqual(
            padOrientations,
            Set([
                "UIInterfaceOrientationPortrait",
                "UIInterfaceOrientationPortraitUpsideDown",
                "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight",
            ])
        )

        let manifest = info["UIApplicationSceneManifest"] as? [String: Any]
        XCTAssertEqual(manifest?["UIApplicationSupportsMultipleScenes"] as? Bool, false)
    }
}
