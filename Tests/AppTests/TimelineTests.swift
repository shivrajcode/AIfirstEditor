@testable import AIFirstEditor
import AppKit
import EditorCore
import EditorEngine
import Testing

/// Drives the real timeline view with synthetic mouse events in a window that is never shown.
@MainActor @Suite(.serialized) struct TimelineTests {
    let s: EditorSession, ui = EditorUI(), view: TimelineCanvas, window: NSWindow
    let scale = 40.0, header = 148.0

    init() throws {
        AppFolders.root = FileManager.default.temporaryDirectory.appending(path: "AppTests-\(UUID().uuidString)")
        s = EditorSession(Project(name: "Test"))
        let v = MediaAsset(name: "v.mov", path: "/nowhere/v.mov", kind: .video, duration: MediaTime(seconds: 20), width: 1920, height: 1080, fps: 30)
        let a = MediaAsset(name: "a.wav", path: "/nowhere/a.wav", kind: .audio, duration: MediaTime(seconds: 20))
        try s.edit("Setup") { p in
            p.assets = [v, a]
            let i = p.addTrack(.video)
            for (at, from) in [(0.0, 0.0), (4, 5), (8, 10)] { try p.add(p.makeClip(v, at: MediaTime(seconds: at), source: TimeSpan(start: from, end: from + 4)), track: i, kind: .video) }
            try p.add(p.makeClip(a, at: .zero, source: TimeSpan(start: 0, end: 6)), kind: .audio)
        }
        s.appear()   // seeking follows the project on screen
        ui.fitRequested = false; ui.pointsPerSecond = 40; ui.snapping = false; ui.ripple = false
        view = TimelineCanvas(s, ui)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
    }

    private var video: [Clip] { s.project.tracks[s.project.mainTrackIndex!].clips }
    private func starts(_ c: [Clip]) -> [Double] { c.map { ($0.start.seconds * 100).rounded() / 100 } }
    private func at(_ seconds: Double, row y: Double) -> CGPoint { CGPoint(x: header + seconds * scale, y: y) }
    private let videoRow = 60.0, audioRow = 115.0

    private func event(_ t: NSEvent.EventType, _ p: CGPoint, _ mods: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: t, location: view.convert(p, to: nil), modifierFlags: mods, timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }
    private func drag(_ a: CGPoint, _ b: CGPoint, _ mods: NSEvent.ModifierFlags = []) {
        view.mouseDown(with: event(.leftMouseDown, a, mods))
        for i in 1...5 { let k = Double(i) / 5; view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k), mods)) }
        view.mouseUp(with: event(.leftMouseUp, b, mods))
    }
    private func click(_ p: CGPoint, _ mods: NSEvent.ModifierFlags = []) { view.mouseDown(with: event(.leftMouseDown, p, mods)); view.mouseUp(with: event(.leftMouseUp, p, mods)) }

    @Test func movesTheLastClip() {
        drag(at(10, row: videoRow), at(12, row: videoRow))
        #expect(starts(video) == [0, 4, 10])
        #expect(s.undo()); #expect(starts(video) == [0, 4, 8])
    }

    @Test func draggingIsOneUndoStepAndLeftIsClampedAtZero() {
        drag(at(1, row: audioRow), at(-3, row: audioRow))
        #expect(s.project.tracks.last!.clips[0].start == .zero)
        #expect(s.undoName == "Setup")
        drag(at(1, row: audioRow), at(3, row: audioRow))
        #expect(starts(s.project.tracks.last!.clips) == [2])
        s.undo(); #expect(s.undoName == "Setup")
    }

    @Test func trimsBothEdges() {
        drag(at(12, row: videoRow).applying(.init(translationX: -4, y: 0)), at(11, row: videoRow))
        #expect(abs(video[2].end.seconds - 11) < 0.05)
        drag(at(8, row: videoRow).applying(.init(translationX: 3, y: 0)), at(9, row: videoRow))
        #expect(abs(video[2].start.seconds - 9) < 0.05)
        #expect(abs(video[2].sourceStart.seconds - 11) < 0.05)
    }

    @Test func snapsToTheNeighbouringCut() {
        ui.snapping = true
        // Six points short of the first clip's end, which is inside the magnet's reach.
        drag(at(3, row: audioRow), CGPoint(x: at(3, row: audioRow).x + 4 * scale - 6, y: audioRow))
        #expect(starts(s.project.tracks.last!.clips) == [4])
    }

    @Test func selectsWithClicksAndMarquee() {
        click(at(1, row: videoRow)); #expect(s.selection == [video[0].id])
        click(at(5, row: videoRow), .shift); #expect(s.selection.count == 2)
        click(at(5, row: videoRow), .shift); #expect(s.selection.count == 1)
        drag(at(14, row: 170), at(3, row: 45)); #expect(s.selection.count == 4)
        click(at(14, row: 170)); #expect(s.selection.isEmpty)
        #expect(abs(s.playhead.seconds - 12) < 0.01)   // stops at the end of the project
    }

    @Test func scrubsOnTheRuler() {
        drag(at(1, row: 10), at(6, row: 10))
        #expect(abs(s.playhead.seconds - 6) < 0.05)
    }

    @Test func draggingUpMakesANewLayer() {
        drag(at(10, row: videoRow), at(1, row: 28))
        #expect(s.project.tracks.filter { $0.kind == .video }.count == 2)
        #expect(video.count == 2)
    }

    @Test func headerButtonsHideAndMute() {
        click(CGPoint(x: header - 15, y: videoRow)); #expect(s.project.tracks[0].isHidden)
        click(CGPoint(x: header - 37, y: videoRow)); #expect(s.project.tracks[0].isMuted)
        click(CGPoint(x: header - 15, y: audioRow)); #expect(s.project.tracks.last!.isMuted)
    }

    @Test func addedTracksStayWhenEmptyAndTakeClips() {
        click(CGPoint(x: 40, y: 12)); click(CGPoint(x: 108, y: 12))
        #expect(s.project.tracks.map(\.kind) == [.video, .video, .audio, .audio])
        #expect(s.project.tracks[s.project.mainTrackIndex!].clips.count == 3)
        // The new video row is on top now, so the main row moved down by one row and its gap.
        drag(at(10, row: videoRow + 61), at(10, row: videoRow))
        #expect(s.project.tracks[1].clips.count == 1); #expect(video.count == 2)
        // Emptying it again keeps the row, and unrelated edits do too.
        drag(at(10, row: videoRow), at(10, row: videoRow + 61))
        s.selection = [video[0].id]; Actions(s: s, ui: ui).delete()
        #expect(s.project.tracks.count == 4)
        Actions(s: s, ui: ui).deleteTrack(s.project.tracks[1].id)
        #expect(s.project.tracks.count == 3)
        s.undo(); #expect(s.project.tracks.count == 4)
    }

    @Test func actionsFollowTheRippleSwitch() {
        let a = Actions(s: s, ui: ui)
        s.selection = [video[1].id]; a.delete()
        #expect(starts(video) == [0, 8])
        s.undo(); ui.ripple = true
        s.selection = [video[1].id]; a.delete()
        #expect(starts(video) == [0, 4])
        s.undo()
        s.playback.seek(MediaTime(seconds: 5)); s.selection = []
        a.trim(.start)
        #expect(starts(video) == [0, 4, 7]); #expect(s.playhead.seconds == 4)
        s.undo(); s.playback.seek(MediaTime(seconds: 5)); a.split()
        #expect(video.count == 4)
    }

    @Test func copiesAndPastesAtThePlayhead() {
        let a = Actions(s: s, ui: ui)
        s.selection = [video[0].id]; a.copy()
        s.playback.seek(s.project.duration); a.paste()
        #expect(starts(video) == [0, 4, 8, 12])
        #expect(s.selection == [video[3].id])
        a.cut(); #expect(video.count == 3)
    }

    @Test func drawsAtEveryZoomWithoutTrouble() throws {
        for z in [0.5, 3, 40, 400] {
            ui.pointsPerSecond = z
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        #expect(view.accessibilityChildren()?.isEmpty == false)
    }
}
