import Testing
@testable import VistaCore
struct VRFilenameTests {
    @Test func dimensionsResolveIndependently() {
        let value=VRDimensionResolver.resolve(manual:.init(layout:.overUnder),metadata:.init(projection:.equirectangular360),filename:"sample_SBS_VR180.mp4")
        #expect(value.values == .init(projection:.equirectangular360,layout:.overUnder))
        #expect(value.layoutOrigin == .manual && value.projectionOrigin == .metadata)
        let partial=VRDimensionResolver.resolve(metadata:.init(layout:.mono),filename:"sample_SBS_VR180.mp4")
        #expect(partial.values.layout == .mono && partial.values.projection == .equirectangular180)
    }
    @Test func explicitTokensAndChinese() {
        for name in ["旅程_上下_VR360.mp4","film.OU.360.mp4","film-TB-360.mp4"] {
            let value=VRFilenameHints.parse(name)
            #expect(value.values.layout == .overUnder && value.values.projection == .equirectangular360)
        }
        #expect(VRFilenameHints.parse("film_[SBS]_[180°].mp4").values == .init(projection:.equirectangular180,layout:.sideBySide))
    }
    @Test func titleNumbersDoNotBecomeProjection() {
        for name in ["電影 180.mp4","360 天.mp4","movie180.mp4","film_1800.mp4","about.mp4","上下班日記.mp4"] {
            let value=VRDimensionResolver.resolve(filename:name)
            #expect(VRFilenameHints.parse(name).values.projection == nil)
            #expect(value.values.projection == .equirectangular180 && value.projectionOrigin == .fallback)
            #expect(value.values.layout == .sideBySide && value.layoutOrigin == .fallback)
        }
    }
    @Test func conflictingSignalsStayUnresolvedUnlessHigherPriorityWins() {
        let value=VRDimensionResolver.resolve(filename:"film_SBS_TB_VR180_VR360.mp4")
        #expect(value.values.layout == nil && value.values.projection == nil)
        let explicit=VRDimensionResolver.resolve(metadata:.init(projection:.equirectangular360,layout:.mono),filename:"SBS_OU_180_360.mp4")
        #expect(explicit.values.projection == .equirectangular360 && explicit.values.layout == .mono)
    }
    @Test func fishEyeTokensAndCompatible180Labels() {
        for name in ["film.FISHEYE.mp4", "影片_魚眼.mp4", "film_fisheye_VR180.mp4", "film_fisheye_180°.mp4", "film_fisheye_180.mp4"] {
            let value=VRDimensionResolver.resolve(filename:name)
            #expect(value.values.projection == .equidistantFisheye180)
            #expect(value.values.layout == .sideBySide)
            #expect(value.projectionOrigin == .filename && value.layoutOrigin == .fallback)
        }
        let over=VRDimensionResolver.resolve(filename:"film_fisheye_TB.mp4")
        #expect(over.values == .init(projection:.equidistantFisheye180,layout:.overUnder))
        for name in ["myfisheye.mp4", "魚眼鏡頭.mp4", "film.fisheye"] {
            #expect(VRFilenameHints.parse(name).values.projection == nil)
        }
    }
    @Test func fishEyeConflictsWith360ButDoesNotBlockLayout() {
        for name in ["film_fisheye_VR360_MONO.mp4", "film_fisheye_360°_MONO.mp4", "film_魚眼_360_MONO.mp4"] {
            let value=VRDimensionResolver.resolve(filename:name)
            #expect(value.values.projection == nil && value.projectionOrigin == .unresolved)
            #expect(value.values.layout == .mono && value.layoutOrigin == .filename)
        }
    }
    @Test func playbackChoiceCanOpenFishEyeWithoutSavingManualFormat() {
        var choice=VRFormatChoice()
        choice.filename="film_fisheye_SBS.mp4"
        #expect(choice.confirmed && !choice.hasManual)
        #expect(choice.format.settings.projection == .equidistantFisheye180)
        choice.filename="film_fisheye_360_SBS.mp4"
        #expect(!choice.confirmed)
        choice.manualDimensions = .init(projection:.equidistantFisheye180)
        #expect(choice.confirmed && choice.hasManual)
    }
    @Test func fishEyeDoesNotOverrideMetadataOrSavedManualProjection() {
        let metadata=VRDimensionResolver.resolve(metadata:.init(projection:.equirectangular360),filename:"film_fisheye_OU.mp4")
        #expect(metadata.values == .init(projection:.equirectangular360,layout:.overUnder))
        #expect(metadata.projectionOrigin == .metadata)
        let manual=VRDimensionResolver.resolve(manual:.init(projection:.equirectangular180),
                                                metadata:.init(projection:.equirectangular360),filename:"film_魚眼_360_MONO.mp4")
        #expect(manual.values == .init(projection:.equirectangular180,layout:.mono))
        #expect(manual.projectionOrigin == .manual)
    }
}

import Foundation
extension VRFilenameTests {
    @Test @MainActor func partialManualChoicesSurviveReloadAndDoNotMaskOtherDimensions() throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:folder)}
        let url=folder.appendingPathComponent("formats.json"),file=try MediaFile(components:["synthetic.mp4"])
        let store=try VRPreferenceStore(url:url)
        try store.saveDimensions(.init(layout:.overUnder),source:.demo,file:file,revision:"one")
        let loaded=try VRPreferenceStore(url:url).loadDimensions(source:.demo,file:file,revision:"one")
        #expect(loaded == .init(layout:.overUnder))
        #expect(VRDimensionResolver.resolve(manual:loaded!,metadata:.init(projection:.equirectangular360),filename:"SBS_180.mp4").values.projection == .equirectangular360)
        try store.save(VRFormat(VRSettings()),source:.demo,file:file,revision:"legacy")
        #expect(try VRPreferenceStore(url:url).loadDimensions(source:.demo,file:file,revision:"legacy") == VRFormatDimensions(VRFormat(VRSettings())))
    }
}
