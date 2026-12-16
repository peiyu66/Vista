import SwiftUI
import CoreImage

struct PlaybackView: View {
    @Environment(VRPresentation.self) private var vr
    @Environment(\.openImmersiveSpace) private var openVR
    @Environment(\.dismissImmersiveSpace) private var dismissVR
    let selection: PlaybackSelection
    let source: (any MediaByteSource)?
    var sourceFactory:(@MainActor (MediaFile) throws -> any MediaByteSource)? = nil
    let isDemo: Bool
    let preferenceSource: VRPreferenceSource
    var directImmersive=false
    var nextFile: @MainActor (PlaybackSelection) async throws -> PlaybackSelection? = {_ in nil}
    var hasNext: @MainActor (PlaybackSelection) -> Bool = {_ in false}
    var previousFile: @MainActor (PlaybackSelection) async throws -> PlaybackSelection? = {_ in nil}
    var hasPrevious: @MainActor (PlaybackSelection) -> Bool = {_ in false}
    var close: () -> Void
    @State private var replacement: PlaybackSelection?
    @State private var advanceTask: Task<Void, Never>?
    @State private var autoplayReplacement = false
    @State private var replayAfterPreparation = false
    @State private var preparedSource:(any MediaByteSource)?
    @State private var preparedSourceUsed=false
    @State private var preparationID=UUID()
    private var playingSelection: PlaybackSelection { replacement ?? selection }
    @State private var inspection: MediaInspection?
    @State private var inspectionFailed = false
    @State private var preferenceMessage: String?
    @State private var rememberedFormat: VRFormatDimensions?
    @State private var appliedSettings=VRSettings()
    @State private var preferencesReady = false
    @State private var formatChoice = VRFormatChoice()
    @State private var attempt = 0
    @State private var player = PlaybackController()
    @State private var scrubTime = 0.0
    @State private var isScrubbing = false
    @State private var scrubInteraction = PlaybackScrubInteraction()
    @State private var pixelPreview:CGImage?
    @State private var previewContext=CIContext()
    private var previewImage:CGImage? {player.frame?.image ?? pixelPreview}
    private struct PreviewKey:Hashable {let pixel:ObjectIdentifier?;let immersive:Bool}
    var body: some View {
        Group {
        if directImmersive {
            VStack(spacing:16) {
                Button(VistaL10n.text("返回檔案"),systemImage:"chevron.left") {Task {await stopAndReturn()}}.accessibilityIdentifier("returnToBrowser")
                if inspectionFailed {
                    Text(VistaL10n.text("無法讀取影片，請確認連線與檔案後重試。"))
                    Button(VistaL10n.text("重試")) {attempt += 1}
                } else {ProgressView(VistaL10n.text("準備影片…"))}
                if let message=vr.message {Text(message)}
                if let preferenceMessage {Text(preferenceMessage)}
            }.padding(24).accessibilityIdentifier("directPlaybackPreparation")
        } else {
        VStack(spacing: 16) {
            HStack {
                Button(VistaL10n.text("返回檔案"), systemImage: "chevron.left", action: {Task {await stopAndReturn()}})
                    .accessibilityLabel(VistaL10n.text("返回檔案")).accessibilityIdentifier("returnToBrowser")
                Spacer()
                Text(VistaL10n.text("視訊播放器")).font(.headline)
                if PlaybackDecodingPolicy.simulatorSoftwareTest {Text(VistaL10n.text("模擬器解碼測試・非實機效能")).font(.caption).accessibilityIdentifier("simulatorDecodeNotice")}
            }
            Divider()
            ScrollView {
                VStack(spacing: 16) {
                    if let image = previewImage {
                        Image(image, scale: 1, label: Text(VistaL10n.text("影片畫面"))).resizable().scaledToFit()
                            .frame(maxHeight: 220).accessibilityIdentifier("decodedVideoFrame")
                    } else { Image(systemName: "play.rectangle").font(.system(size: 60)).foregroundStyle(.secondary) }
                    Text(playingSelection.file.name).font(.title2).multilineTextAlignment(.center)
                    if isDemo { Text(VistaL10n.text("示範資料")).font(.caption) }
                    if PlaybackDecodingPolicy.simulatorSoftwareTest {
                        #if VISTA_NATIVE_PLAYER_EXPERIMENT
                        Text(VistaL10n.text("AVPlayer・解碼方式未知")).accessibilityIdentifier("nativeDecodeMode")
                        #else
                        Text(VistaL10n.text("模擬器軟體解碼測試版・非實機效能")).foregroundStyle(.orange).accessibilityIdentifier("simulatorDecodeMode")
                        #endif
                    }
                    if let inspection {
                        Text(VistaL10n.text("檔案大小：%@" , String(describing: ByteCountFormatter.string(fromByteCount: Int64(clamping: inspection.fileSize), countStyle: .file))))
                        Text(VistaL10n.text("檔頭：%@" , String(describing: VistaL10n.text(inspection.headerKind.rawValue)))).accessibilityIdentifier("mediaHeader")
                    } else if inspectionFailed {
                        Text(VistaL10n.text("無法讀取檔案資訊。請確認連線與檔案後重試。"))
                        Button(VistaL10n.text("重試")) { attempt += 1 }
                    } else { ProgressView(VistaL10n.text("讀取檔案資訊…")) }
                    if let trackInfo = player.trackInfo {
                        let scrubOwner = player.playbackGeneration
                        Text(VistaL10n.text("%@ · %@ × %@" , String(describing: trackInfo.codec), String(describing: trackInfo.width), String(describing: trackInfo.height))).accessibilityIdentifier("videoTrackInfo")
                        Slider(value: Binding(get: { scrubTime }, set: { value in
                            guard player.playbackGeneration == scrubOwner else { return }
                            scrubInteraction.update(value, owner:scrubOwner,initialPosition:scrubTime,syncIndex:player.activeSyncIndex,indexState:player.scrubIndexDiagnosticState)
                            scrubTime = scrubInteraction.position; isScrubbing = true
                        }), in: 0...trackInfo.duration, onEditingChanged: { editing in
                            guard player.playbackGeneration == scrubOwner else { return }
                            if editing {
                                scrubInteraction.begin(owner:scrubOwner,position:scrubTime,syncIndex:player.activeSyncIndex,indexState:player.scrubIndexDiagnosticState)
                                isScrubbing = true
                            } else {
                                isScrubbing = false
                                if let selection=scrubInteraction.finishSelection(owner:scrubOwner) {player.seek(from:selection)}
                                else {scrubTime=player.progressPosition}
                            }
                        })
                            .id(scrubOwner)
                            .onDisappear {
                                if scrubInteraction.owner == scrubOwner {scrubInteraction.cancel();isScrubbing=false}
                            }
                            .accessibilityLabel(VistaL10n.text("播放位置")).accessibilityIdentifier("playbackPosition")
                        Text("\(timeLabel(isScrubbing ? scrubTime : player.progressPosition)) / \(timeLabel(trackInfo.duration))")
                            .monospacedDigit().accessibilityIdentifier("playbackTime")
                    }
                    VRSettingsView(presentation: vr, edited: chooseManualFormat).disabled(!preferencesReady)
                    if !formatChoice.hasManual {
                        if let metadata = formatChoice.metadata {
                            Text(metadata.message).font(.callout).accessibilityIdentifier("vrMetadataStatus")
                        } else if preferencesReady {
                            ProgressView(VistaL10n.text("讀取格式標記…"))
                        }
                        if preferencesReady && !formatChoice.confirmed {
                            Button(VistaL10n.text("使用目前格式"), action: chooseManualFormat).accessibilityIdentifier("confirmVRFormat")
                        }
                    }
                    if rememberedFormat != nil {
                        Button(VistaL10n.text("清除此片格式")) {
                            clearSavedFormat()
                        }
                            .accessibilityIdentifier("clearVRFormat")
                    }
                    if let preferenceMessage { Text(preferenceMessage).accessibilityIdentifier("vrPreferenceError") }
                    HStack {
                        Button(VistaL10n.text("進入 VR")) { Task { await enterVR(testPattern: false) } }
                            .disabled((player.frame == nil && player.pixelFrame == nil) || !formatChoice.confirmed || vr.active || vr.opening).accessibilityIdentifier("openVR")
                        if isDemo {
                            Button(VistaL10n.text("投影測試圖")) { Task { await enterVR(testPattern: true) } }
                                .disabled(vr.active || vr.opening).accessibilityIdentifier("openVRTest")
                        }
                    }
                    if let message = vr.message { Text(message) }
                    if let trackInfo = player.trackInfo, !trackInfo.hasAudio { Text(VistaL10n.text("影片無音軌")).font(.caption) }
                    PlaybackSpeedIndicator(status:player.speedStatus,identifier:"flatPlaybackSpeed",buffering:player.isBuffering && !player.isPaused)
                    if player.speedStatus.ready,!player.speedStatus.supportsFastForward {Text(VistaL10n.text("此影片最高 2×")).font(.caption2)}
                    if let message=player.speedMessage {Text(message).font(.caption)}
                    if !player.isBuffering, let playbackMessage = player.message { Text(playbackMessage).accessibilityIdentifier("playbackStatus") }
                    HStack {
                        if player.trackInfo != nil {
                            Button(VistaL10n.text("恢復 1 倍速")) { player.resetSpeed() }
                                .disabled(!player.canResetSpeed).accessibilityIdentifier("skipBackward")
                            Button(VistaL10n.text("加速 0.5 倍"), systemImage: "forward.fill") { player.increaseSpeed() }
                                .disabled(!player.canIncreaseSpeed).labelStyle(.iconOnly).accessibilityIdentifier("skipForward")
                        }
                        if player.isPlaying {
                            Button(player.isPaused ? VistaL10n.text("繼續") : VistaL10n.text("暫停"), action: player.togglePause)
                                .disabled(player.isPreparing).accessibilityIdentifier("pauseResumeVideo")
                            Button(VistaL10n.text("停止")) { Task { await stopAndReturn() } }.accessibilityIdentifier("stopVideo")
                        } else {
                            Button(VistaL10n.text("播放"), action: startPlayback).accessibilityIdentifier("playVideo")
                                .disabled(!preferencesReady || !formatChoice.confirmed || vr.opening)
                        }
                    }
                }.frame(maxWidth: .infinity).padding(.vertical, 16)
            }
        }.padding(24).frame(maxWidth: 680, maxHeight: .infinity)
        }
        }
        .task(id:PreviewKey(pixel:player.pixelFrame.map(ObjectIdentifier.init),immersive:vr.active)) {
            // Flat preview retains the original packed 2D image; immersive rendering never pays this conversion.
            guard !vr.active,let frame=player.pixelFrame else {pixelPreview=nil;return}
            let flow=PlaybackFlowTrace.begin(.preview,parent:frame.flow);defer{PlaybackFlowTrace.end(flow,.preview,a:Task.isCancelled ? 1:0)}
            let image=frame.makeImage(context:previewContext)
            guard !Task.isCancelled else{return}
            pixelPreview=image
        }
        .onAppear { vr.settings = VRSettings(); vr.message = nil }
        .onDisappear {
            scrubInteraction.cancel();isScrubbing=false
            advanceTask?.cancel(); vr.openRequest = nil
            cancelPreparedSource();player.stop()
            if vr.active { Task { await dismissVR() } }
        }
        .onChange(of: player.playbackGeneration) { _, owner in
            scrubInteraction.retainOnly(owner: owner);isScrubbing=scrubInteraction.isActive
            if !isScrubbing {scrubTime=player.progressPosition}
        }
        .onChange(of: player.progressPosition) { _, position in
            if !isScrubbing { scrubTime = position }
        }
        .task(id: playingSelection.id + "#" + String(attempt)) {
            guard !Task.isCancelled else{return}
            cancelPreparedSource()
            let owner=UUID();preparationID=owner

            let currentSelection=playingSelection
            preferencesReady = false;vr.canClearFormat=false
            formatChoice = VRFormatChoice();formatChoice.filename=playingSelection.file.name; rememberedFormat = nil
            inspection = nil
            inspectionFailed = false
            if directImmersive && !vr.active {
                await enterVR(testPattern: false, preparing: true)
                guard vr.active, !Task.isCancelled else { return }
            }
            if directImmersive { vr.advancing = true; vr.holdControls() }
            do {
                try await player.awaitPreparedSourceCleanup()
                try Task.checkCancellation()
                guard preparationID==owner else{throw CancellationError()}
                #if DEBUG
                if isDemo && ProcessInfo.processInfo.arguments.contains("--slow-media-preparation") {
                    try await Task.sleep(for: .seconds(30))
                }
                if isDemo && ProcessInfo.processInfo.arguments.contains("--failed-media-preparation") {
                    throw MediaInspectionError.unavailable
                }
                #endif
                try Task.checkCancellation()
                guard preparationID==owner else{throw CancellationError()}
                guard let source else { throw MediaInspectionError.unavailable }
                let file = try MediaFile(components: currentSelection.directory.components + [currentSelection.file.name])
                let prepared=try sourceFactory?(file) ?? source
                preparedSource=prepared;preparedSourceUsed=false
                player.bindPreparedSource(prepared)
                let result = try await MediaInspector.inspect(file, source: prepared)
                try Task.checkCancellation()
                guard preparationID==owner else{throw CancellationError()}
                inspection = result
                do {
                    let saved = try VRPreferenceStore.local.get().loadDimensions(source: preferenceSource, file: file, revision: result.revision)
                    rememberedFormat = saved
                    formatChoice.manualDimensions = saved
                    vr.settings = formatChoice.format.applying(to:vr.settings)
                    preferenceMessage = nil
                } catch { preferenceMessage = VistaL10n.text("無法讀取已存格式；仍可手動設定。") }
                preferencesReady = true;vr.canClearFormat=rememberedFormat != nil
                let metadata = try await VRMetadataInspector.inspect(file, source: prepared)
                try Task.checkCancellation()
                guard preparationID==owner else{throw CancellationError()}
                formatChoice.metadata = metadata
                vr.settings = formatChoice.format.applying(to:vr.settings);appliedSettings=vr.settings

                if autoplayReplacement {finishReplacementPreparation()}
                else if replayAfterPreparation {
                    replayAfterPreparation=false;vr.advancing=false
                    vr.requiresFormatConfirmation = !formatChoice.confirmed
                    if formatChoice.confirmed {startPlayback()} else {vr.holdControls()}
                }
                else if directImmersive {
                    vr.advancing = false
                    vr.requiresFormatConfirmation = !formatChoice.confirmed
                    vr.settingsVisible = !formatChoice.confirmed
                    if formatChoice.confirmed { startPlayback() }
                    else { vr.holdControls() }
                }
            } catch {
                if !Task.isCancelled,!(error is CancellationError),preparationID==owner {
                    cancelPreparedSource()
                    let cleanupFailed=(error as? PlaybackController.PreparationFailure) == .sourceCleanup
                    player.persistDiagnostics(event:.failed,rendererValues:[.failureKind:1])

                    inspectionFailed = true; preferencesReady = true; formatChoice.metadata = .unavailable
                    preferenceMessage = VistaL10n.text("無法確認檔案；本次格式不會保存。")
                    autoplayReplacement = false;replayAfterPreparation=false
                    vr.advancing = false
                    vr.message = cleanupFailed ? VistaL10n.text("無法確認先前來源已完成清理，已停止準備影片。請停止返回檔案列表。"):VistaL10n.text("無法讀取影片，請停止返回檔案列表，確認連線與檔案後再試。")
                    vr.holdControls()
                }
            }
        }
    }
    private func chooseManualFormat() {
        guard preferencesReady else { return }
        var changed=formatChoice.manualDimensions ?? .init()
        if vr.settings.projection != appliedSettings.projection {changed.projection=vr.settings.projection}
        if vr.settings.layout != appliedSettings.layout {changed.layout=vr.settings.layout}
        if changed.isEmpty {changed = .init(VRFormat(vr.settings))}
        formatChoice.manualDimensions=changed;appliedSettings=vr.settings
        _ = saveFormat(changed)
        vr.requiresFormatConfirmation = !formatChoice.confirmed
    }
    private func clearSavedFormat() {
        guard saveFormat(nil) else {vr.message=preferenceMessage;return}
        formatChoice.manualDimensions=nil;formatChoice.manual=nil
        let fallback=formatChoice.format.settings
        vr.settings.projection=fallback.projection;vr.settings.layout=fallback.layout
        appliedSettings=vr.settings;vr.requiresFormatConfirmation = !formatChoice.confirmed
    }
    @discardableResult private func saveFormat(_ format: VRFormatDimensions?) -> Bool {
        guard let inspection,
              let file = try? MediaFile(components: playingSelection.directory.components + [playingSelection.file.name]) else { return false }
        do {
            try VRPreferenceStore.local.get().saveDimensions(format, source: preferenceSource, file: file, revision: inspection.revision)
            rememberedFormat = format; preferenceMessage = nil; vr.canClearFormat = format != nil
            return true
        } catch { preferenceMessage = VistaL10n.text("無法保存格式；本次設定仍可使用。"); return false }
    }
    private func timeLabel(_ value: Double) -> String {
        let seconds = Int(max(0, min(value, Double(Int.max / 2))))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
    private func configureImmersiveCallbacks() {
        vr.fileTitle = playingSelection.file.name
        vr.canAdvance = hasNext(playingSelection)
        vr.canGoBack = hasPrevious(playingSelection)
        vr.onStop = { advanceTask?.cancel(); cancelPreparedSource();player.stop(); close() }
        vr.onCancelNavigation = { advanceTask?.cancel() }
        vr.onNext = { advanceToAdjacent(backward:false) }
        vr.onPrevious = { advanceToAdjacent(backward:true) }
        vr.onReplay = startPlayback
        vr.onFormatChanged = chooseManualFormat
        vr.onClearFormat = clearSavedFormat
        vr.canClearFormat = rememberedFormat != nil
    }
    private func finishReplacementPreparation() {
        guard autoplayReplacement else { return }
        autoplayReplacement = false
        guard vr.active else { return }
        configureImmersiveCallbacks()
        vr.advancing = false
        vr.requiresFormatConfirmation = !formatChoice.confirmed
        // Preserve expansion during this immersive session; confirmation is shown independently.
        if !formatChoice.confirmed {vr.endControllerNavigation(showError:true)}
        vr.holdControls()
        if formatChoice.confirmed { startPlayback() }
    }
    private func advanceToAdjacent(backward:Bool) {

        guard vr.active, !vr.stopping, !vr.advancing else { return }
        vr.beginControllerNavigation()
        vr.advancing = true; vr.message = nil; vr.holdControls()
        let previous = playingSelection
        advanceTask = Task {
            do {
                let next = try await (backward ? previousFile(previous) : nextFile(previous))
                guard !Task.isCancelled, vr.active, !vr.stopping else { return }
                guard let next else {

                    vr.advancing = false
                    if backward { vr.canGoBack = false } else { vr.canAdvance = false }
                    vr.endControllerNavigation()
                    return
                }

    #if os(visionOS)
                let retire = !backward && next.id != previous.id && player.displayRetirementMode != .baseline
                let retireJobs=retire ? player.captureDisplayRetirement():[]
    #endif
                vr.calibration.retainCenterForAdjacentFile()
                cancelPreparedSource();player.stop(discardTrackInfo:true)
    #if os(visionOS)
                if retire {
                    let stoppedOwner=player.playbackGeneration
                    let outcome=await player.awaitDisplayRetirement(retireJobs)
                    guard !Task.isCancelled,vr.active,!vr.stopping,player.playbackGeneration==stoppedOwner else{return}
                    guard outcome == .completed else {
                        vr.advancing=false;vr.endControllerNavigation(showError:true)
                        vr.message=VistaL10n.text("無法完成播放清理，請停止返回檔案列表。")
                        return
                    }
                }
    #endif
                autoplayReplacement = true;replayAfterPreparation=false
                replacement = next

            } catch {
                guard !Task.isCancelled, vr.active, !vr.stopping else { return }

                vr.advancing = false; vr.endControllerNavigation(showError:true);vr.message = VistaL10n.text("無法切換影片，請稍後重試。")
            }
        }
    }
    private func stopAndReturn() async {
        advanceTask?.cancel(); vr.openRequest = nil; cancelPreparedSource();player.stop()
        if vr.active { await dismissVR() }
        vr.finishSession()
        close()
    }
    private func enterVR(testPattern: Bool, preparing: Bool = false) async {
        guard !vr.active, !vr.opening, preparing || testPattern || formatChoice.confirmed else { return }
        let request = UUID(); vr.openRequest = request
        vr.opening = true; vr.message = nil
        // A newly opened immersive space belongs to a fresh browser entry.
        // In-player navigation stays in the existing space and never uses this path.
        vr.calibration.resetForNewFile()
        vr.settings=VRFormat(vr.settings).settings
        if testPattern { player.stop(); vr.onStop = nil }
        else { configureImmersiveCallbacks() }
        vr.player = player; vr.testPattern = testPattern
        vr.advancing = preparing
        vr.controlsVisible = true; vr.settingsVisible = false
        let result = await openVR(id: "VistaVR")
        guard vr.openRequest == request else {
            if case .opened = result { await dismissVR() }
            return
        }
        switch result {
        case .opened: vr.active = true; vr.revealControls()
        case .userCancelled: vr.player = nil; vr.testPattern = false; vr.advancing = false; player.stop(); vr.message = VistaL10n.text("已取消進入沉浸空間。")
        default: vr.player = nil; vr.testPattern = false; vr.advancing = false; player.stop(); vr.message = VistaL10n.text("無法開啟 VR 空間。")
        }
        vr.opening = false
    }
    private func cancelPreparedSource() {

        preparationID=UUID()
        (preparedSource as? any PlaybackRecoveryControlling)?.cancelPlayback()
        player.bindPreparedSource(nil)
        preparedSource=nil;preparedSourceUsed=false
    }
    private func startPlayback() {
        guard preferencesReady, !inspectionFailed, formatChoice.confirmed, !vr.opening, !vr.advancing,
              let file = try? MediaFile(components: playingSelection.directory.components + [playingSelection.file.name]) else { return }
        // A stopped/failed/ended source is permanently closed. Replay prepares metadata
        // and playback against a new file-bound wrapper instead of reviving that object.
        if sourceFactory != nil && (preparedSourceUsed || preparedSource == nil) {
            cancelPreparedSource();player.stop()
            replayAfterPreparation=true;attempt += 1
            return
        }
        guard let source=preparedSource else{return}
        let owner=preparationID
        configureImmersiveCallbacks()
        vr.requiresFormatConfirmation = false
        if vr.active || !directImmersive {
            preparedSourceUsed=true
            player.play(file: file, source: source, sourceKind:isDemo ? .synthetic : source is LocalDirectoryProvider ? .local : .smb); vr.revealControls()
        } else {
            Task {
                await enterVR(testPattern: false)
                guard vr.active, !Task.isCancelled,preparationID==owner else { return }
                preparedSourceUsed=true
                player.play(file: file, source: source, sourceKind:isDemo ? .synthetic : source is LocalDirectoryProvider ? .local : .smb); vr.revealControls()
            }
        }
    }
}

/// The flat player keeps its compact, accessible waiting indicator beside the rate.
struct PlaybackSpeedIndicator:View {
    let status:PlaybackSpeedStatus
    let identifier:String
    var buffering:Bool?=nil
    var body:some View {
        HStack(spacing:6) {
            Text(status.text).font(.caption.monospacedDigit()).accessibilityIdentifier(identifier)
            // Reserve the same slot while hidden so the speed text never shifts.
            ZStack {
                if buffering ?? status.showsBufferingIndicator {
                    ProgressView().controlSize(.mini)
                        .accessibilityLabel(VistaL10n.text("等待播放"))
                        .accessibilityIdentifier(identifier + "Buffering")
                }
            }.frame(width:14,height:14)
        }
    }
}
