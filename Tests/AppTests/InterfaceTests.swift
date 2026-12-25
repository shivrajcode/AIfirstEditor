@testable import AIFirstEditor
import AppKit
import EditorCore
import EditorEngine
import Testing

@MainActor struct InterfaceTests {
    private func project() throws -> (Project, main: UUID, over: UUID, text: UUID) {
        var p = Project(name: "Test")
        let v = MediaAsset(name: "v.mov", path: "/nowhere/v.mov", kind: .video, duration: MediaTime(seconds: 20), width: 2560, height: 1440, fps: 30, hasAudio: true)
        p.assets = [v]
        let main = try p.append(v)
        let over = try p.add(p.makeClip(v, at: .zero, source: TimeSpan(start: 0, end: 5)), kind: .video, overlay: true)
        try p.update([over]) { $0.look.frame = NormRect(0, 0, 1, 0.5) }
        let text = try p.add(Clip(content: .text(TextContent("Hello")), start: .zero, duration: MediaTime(seconds: 3)), kind: .text)
        return (p, main, over, text)
    }

    @Test func clicksOnThePictureFindTheRightThing() throws {
        let (p, main, over, text) = try project()
        let items = PreviewMath.items(p, at: MediaTime(seconds: 1), canvas: CGSize(width: 360, height: 640))
        #expect(items.map(\.id) == [text, over, main])
        #expect(PreviewMath.clickTarget(items, at: CGPoint(x: 0.5, y: 0.5))?.id == text)
        #expect(PreviewMath.clickTarget(items, at: CGPoint(x: 0.5, y: 0.1))?.id == over)
        // The main clip fills the frame, so a click on it plays instead of selecting.
        #expect(PreviewMath.clickTarget(items, at: CGPoint(x: 0.5, y: 0.9)) == nil)
        #expect(PreviewMath.dragTarget(items, at: CGPoint(x: 0.5, y: 0.9), selection: [main])?.id == main)
    }

    @Test func draggingTextMovesItAndSnapsToTheCentre() throws {
        var (p, _, _, text) = try project()
        let item = try #require(PreviewMath.items(p, at: .zero, canvas: CGSize(width: 360, height: 640)).first { $0.id == text })
        let near = CGPoint(x: 0.02, y: 0.02)
        let far = PreviewMath.moved(item, by: CGPoint(x: 0.2, y: 0.01), snap: near)
        #expect(abs(far.centre.x - 0.7) < 1e-9); #expect(far.centre.y == 0.5); #expect(far.guideY == 0.5 && far.guideX == nil)
        try PreviewMath.place(item, at: far.centre, in: &p)
        #expect(try #require(p.clip(text)?.text?.x) == Double(far.centre.x))
        let lost = PreviewMath.moved(item, by: CGPoint(x: 9, y: -9), snap: near).centre
        #expect(lost.x <= 1 && lost.y >= 0)
    }

    @Test func splitIsOfferedOnlyWhereItCanWork() throws {
        AppFolders.root = FileManager.default.temporaryDirectory.appending(path: "AppTests-\(UUID().uuidString)")
        let (p, main, _, _) = try project()
        let s = EditorSession(p); s.appear()
        let a = Actions(s: s, ui: EditorUI())
        #expect(!ToolState(a).split)
        s.playback.seek(MediaTime(seconds: 10))
        #expect(ToolState(a).split); #expect(ToolState(a).detach); #expect(!ToolState(a).picked)
        a.split()
        #expect(s.project.tracks[0].clips.count == 2)
        s.selection = [main]; #expect(ToolState(a).picked)
        s.playback.tearDown()
    }

    @Test func exportNamesAndWarnings() throws {
        #expect(ExportMath.fileName("a/b: c\n") == "a-b- c")
        #expect(ExportMath.fileName("../..") == "Video"); #expect(ExportMath.fileName("  ") == "Video")
        #expect(ExportMath.fileName(String(repeating: "x", count: 300)).count == 80)
        let (p, _, _, _) = try project()
        #expect(ExportMath.enlarges(p, shortSide: 2160)?.width == 2560)
        #expect(ExportMath.enlarges(p, shortSide: 1080) == nil)
        #expect(ExportMath.hasSound(p))
    }

    @Test func zoomSliderRoundTrips() {
        for z in [0.5, 7, 40, 400] { #expect(abs(ZoomScale.pointsPerSecond(ZoomScale.position(z)) - z) < 1e-6) }
    }
}

@MainActor struct WindowTests {
    @Test func windowsPartlyOffScreenAreBroughtBack() throws {
        let area = try #require(NSScreen.main?.visibleFrame)
        let w = NSWindow(contentRect: CGRect(x: area.maxX - 300, y: area.minY, width: 1080, height: 640), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        WindowAccessor.Probe.fit(w)
        #expect(area.contains(w.frame))
        let inside = CGRect(x: area.minX + 10, y: area.minY + 10, width: 700, height: 500)
        w.setFrame(inside, display: false)
        WindowAccessor.Probe.fit(w)
        #expect(w.frame == inside)
    }
}
