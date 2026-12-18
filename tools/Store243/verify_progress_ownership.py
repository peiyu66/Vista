#!/usr/bin/env python3
"""Run Vista’s real panel command and progress adapters with isolated host objects."""

from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
source = (ROOT / "VistaApp/VRPresentation.swift").read_text()
adapter = source[source.index("@MainActor @Observable private final class VRPlaybackPanelLifetime"):
                 source.index("@MainActor private final class ControllerVisualState")]
core = ROOT / "Sources/VistaCore/PlaybackScrubInteraction.swift"

fixture = r'''
import Foundation
import Observation

@MainActor private final class PlaybackController {
    var playbackGeneration = UUID()
    var progressPosition = 12.0
    var activeSyncIndex = PlaybackSyncIndex(times: [12, 36, 82], duration: 100)
    var scrubIndexDiagnosticState = 2
    var isPreparing = false
    var submissions = [Double]()
    var isPlaying = true
    var pauseToggles = 0
    var speedResets = 0
    var speedIncreases = 0
    var stops = 0
    func togglePause() { pauseToggles += 1 }
    func resetSpeed() { speedResets += 1 }
    func increaseSpeed() { speedIncreases += 1 }
    func stop() { stops += 1; playbackGeneration = UUID(); isPlaying = false }
    func seek(from target: PlaybackScrubInteraction.Selection) { submissions.append(target.position) }
}

@MainActor private final class VRPresentation {
    var player: PlaybackController?
    var scrubbing = false
    var active = true
    var controlsVisible = true
    var movingControls = false
    var stopping = false
    var holds = 0
    var reveals = 0
    var hidesScheduled = 0
    var settingsVisible = false
    var diagnosticsVisible = false
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    var onReplay: (() -> Void)?
    var onCancelNavigation: (() -> Void)?
    var onFormatChanged: (() -> Void)?
    var onClearFormat: (() -> Void)?
    var finishes = 0
    func scheduleHide() { hidesScheduled += 1 }
    func finishSession() { finishes += 1; stopping = false; player = nil }
    func holdControls() { holds += 1 }
    func revealControls() { reveals += 1 }
}

@MainActor private final class ControllerVisualState {
    final class Entity { var isEnabledInHierarchy = true }
    let entity: Entity? = Entity()
}

private enum PlaybackProgress {
    static func clamp(_ value: Double, duration: Double?) -> Double {
        min(max(0, value), duration ?? value)
    }
}

@MainActor private enum VRProgressInputSession {
    static var masks = [Int]()
    static func gate(request: UInt64, mask: Int, editing: Bool) { masks.append(mask) }
}
'''

tests = r'''
@main private struct Test {
    @MainActor static func main() async {
        await testPanel()
        testProgress()
    }

    @MainActor static func testPanel() async {
        let lifetime = VRPlaybackPanelLifetime()
        var player: PlaybackController? = PlaybackController()
        var scene: VRPresentation? = VRPresentation()
        scene!.player = player
        var previous=0, next=0, replay=0, formats=0, clears=0, cancels=0, dismisses=0
        scene!.onPrevious = { previous += 1 }; scene!.onNext = { next += 1 }
        scene!.onReplay = { replay += 1 }; scene!.onCancelNavigation = { cancels += 1 }
        scene!.onFormatChanged = { formats += 1 }; scene!.onClearFormat = { clears += 1 }
        let actions = VRPlaybackPanelActions(presentation:scene!, lifetime:lifetime, dismiss:{ dismisses += 1 })
        let pending: [() -> Void] = [actions.previous, actions.next, actions.togglePlayback,
            actions.resetSpeed, actions.increaseSpeed, actions.toggleSettings, actions.toggleDiagnostics,
            actions.changeFormat, actions.confirmFormat, actions.clearFormat]
        pending.forEach { $0() }
        actions.hover(true); actions.hover(false)
        precondition(previous==1 && next==1 && replay==1 && formats==2 && clears==1)
        precondition(player!.pauseToggles==1 && player!.speedResets==1 && player!.speedIncreases==1)
        precondition(scene!.settingsVisible && scene!.diagnosticsVisible && scene!.hidesScheduled==1)
        player!.isPlaying=false; actions.togglePlayback()
        precondition(replay==2 && player!.pauseToggles==1)
        // Old callback cannot drive changed playback or another mounted scene.
        player!.playbackGeneration=UUID(); pending.forEach { $0() }; actions.stop()
        precondition(next==1 && replay==2 && cancels==0 && player!.stops==0)
        let beforeExit = VRPlaybackPanelActions(presentation:scene!, lifetime:lifetime, dismiss:{ dismisses += 1 })
        lifetime.invalidate(); lifetime.activate(); beforeExit.next(); beforeExit.stop()
        precondition(next==1 && cancels==0)
        let live = VRPlaybackPanelActions(presentation:scene!, lifetime:lifetime, dismiss:{ dismisses += 1 })
        live.stop(); live.stop()
        precondition(cancels==1 && player!.stops==1 && scene!.stopping)
        for _ in 0..<100 where scene!.finishes==0 { await Task.yield() }
        precondition(dismisses==1 && scene!.finishes==1 && scene!.player==nil)

        // A late dismissal from the retired scene must not finish the new scene.
        scene!.player=player
        var ready = false
        var release: CheckedContinuation<Void, Never>?
        var finishingSameTask = false
        let suspended = VRPlaybackPanelActions(presentation:scene!,lifetime:lifetime,dismiss:{
            await withCheckedContinuation { continuation in release=continuation; ready=true }
            finishingSameTask=true
        })
        suspended.stop()
        for _ in 0..<100 where !ready { await Task.yield() }
        precondition(ready)
        lifetime.invalidate(); lifetime.activate()
        let replacement=PlaybackController()
        scene!.player=replacement
        release?.resume()
        for _ in 0..<100 where !finishingSameTask { await Task.yield() }
        precondition(finishingSameTask && scene!.finishes==1 && scene!.player===replacement)

        weak var playerWitness=player
        weak var sceneWitness=scene
        player=nil; scene=nil
        precondition(playerWitness==nil && sceneWitness==nil)
        pending.forEach { $0() }; suspended.stop()
        precondition(next==1 && cancels==2)
        print("Panel actions: detached targets deallocate; live controls, stale scope and asynchronous stop passed.")
    }

    @MainActor static func testProgress() {
        var player: PlaybackController? = PlaybackController()
        var presentation: VRPresentation? = VRPresentation()
        var visuals: ControllerVisualState? = ControllerVisualState()
        let state = VRPlaybackProgressState()
        presentation!.player = player
        let first = VRPlaybackProgressCallbacks(player: player!, presentation: presentation!, visuals: visuals!,
            state: state, owner: player!.playbackGeneration, duration: 100, enabled: true)

        // Exercise the bound methods as the SwiftUI attachment holds them.
        let read = { first.value }
        let write = first.update
        let edit = first.edit
        let cancel = first.cancel
        let diagnostic = { first.diagnosticContext }
        precondition(read() == 12 && diagnostic() & 1538 == 1538)
        precondition(diagnostic() & 256 == 256)
        edit(true, 1); edit(false, 1)
        precondition(player!.submissions.isEmpty && VRProgressInputSession.masks.last == 4)
        write(32); edit(true, 2)
        precondition(read() == 36)
        edit(false, 2)
        precondition(player!.submissions == [36] && !presentation!.scrubbing)

        // Cancellation never seeks and a stale attachment cannot consume the next gesture.
        edit(true, 3); write(78); cancel(); edit(false, 3)
        precondition(player!.submissions == [36])
        player!.playbackGeneration = UUID()
        let next = VRPlaybackProgressCallbacks(player: player!, presentation: presentation!, visuals: visuals!,
            state: state, owner: player!.playbackGeneration, duration: 100, enabled: true)
        next.edit(true, 4); next.update(80)
        write(32); edit(false, 3); cancel()
        precondition(next.value == 82 && presentation!.scrubbing)
        next.edit(false, 4)
        precondition(player!.submissions == [36, 82])

        // The same generation is not sufficient if the session has a different player.
        let replacement = PlaybackController()
        replacement.playbackGeneration = player!.playbackGeneration
        presentation!.player = replacement
        next.update(32); next.edit(false, 5)
        precondition(player!.submissions == [36, 82] && replacement.submissions.isEmpty)
        precondition(VRProgressInputSession.masks.last == 1)

        // All of the escaped closures remain callable while the old playback state deallocates.
        weak var playerWitness = player
        weak var presentationWitness = presentation
        weak var visualsWitness = visuals
        player = nil; presentation = nil; visuals = nil
        precondition(playerWitness == nil && presentationWitness == nil && visualsWitness == nil)
        precondition(read() == 0 && diagnostic() == 128)
        write(38); edit(true, 6); cancel()
        precondition(VRProgressInputSession.masks.last == 3 && !state.interaction.isActive)
        print("Progress callbacks: detached targets deallocate; live, cancelled and stale gestures passed.")
    }
}
'''

with tempfile.TemporaryDirectory(prefix="vista-progress-ownership-") as work:
    path = Path(work) / "Checks.swift"
    path.write_text(fixture + adapter + tests)
    for flags in ([], ["-DVISTA_DIAGNOSTICS", "-DVISTA_SEEK_LATENCY258"]):
        binary = Path(work) / "checks"
        subprocess.run(["swiftc", "-swift-version", "6", "-O", "-module-cache-path", str(Path(work) / "ModuleCache"), *flags, str(core), str(path), "-o", str(binary)], check=True)
        subprocess.run([str(binary)], check=True)
