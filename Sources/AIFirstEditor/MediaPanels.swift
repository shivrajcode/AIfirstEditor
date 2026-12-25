import AVFoundation
import EditorCore
import EditorEngine
import SwiftUI
import UniformTypeIdentifiers

private func runtime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "—" }
    if seconds < 3 { return String(format: "%.2f s", seconds) }
    let n = Int(seconds.rounded())
    return String(format: "%d:%02d", n / 60, n % 60)
}

private struct MediaHint: View {
    let icon: String
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 26, weight: .light)).padding(.bottom, 5)
            Text(title).font(.headline).foregroundStyle(Theme.text)
            Text(detail).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center).foregroundStyle(Theme.muted).padding(14)
        .frame(maxWidth: .infinity)
    }
}

struct LibraryPanel: View {
    let session: EditorSession
    let ui: EditorUI
    @State private var search = ""
    @State private var removing: MediaAsset?

    private func remove(_ asset: MediaAsset) {
        session.attempt("Remove media") { $0.removeAsset(asset.id) }
    }

    var body: some View {
        let assets = session.project.assets.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        let used = Set(session.project.tracks.flatMap { $0.clips.compactMap(\.assetID) })
        VStack(spacing: 12) {
            PanelHeader(title: "Library")
            HStack(spacing: 7) {
                SearchField(prompt: "Search media", text: $search)
                Button {
                    let files = AppModel.shared.pickMedia()
                    Task { await session.importMedia(files, place: session.project.duration == .zero) }
                } label: { Label("Add", systemImage: "plus") }
                .buttonStyle(PillStyle()).fixedSize()
            }
            ScrollView {
                if assets.isEmpty {
                    if session.project.assets.isEmpty {
                        MediaHint(icon: "photo.on.rectangle.angled", title: "Drop media here",
                                  detail: "Drag in videos, photos or audio, or choose Add.")
                            .padding(.vertical, 20)
                            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, style: .init(dash: [5])) }
                    } else { Text("No matching media").foregroundStyle(Theme.muted) }
                }
                LazyVGrid(columns: [.init(.adaptive(minimum: 94), spacing: 8, alignment: .top)], spacing: 14) {
                    ForEach(assets) { asset in
                        AssetTile(asset: asset, used: used.contains(asset.id)) {
                            Actions(s: session, ui: ui).place(asset)
                        } append: {
                            session.attempt("Add to end") { _ = try $0.append(asset) }
                        } remove: {
                            if used.contains(asset.id) { removing = asset } else { remove(asset) }
                        }
                    }
                }
            }
        }
        .padding(14)
        .alert("Remove from project?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { asset in
            Button("Remove", role: .destructive) { remove(asset) }
            Button("Cancel", role: .cancel) {}
        } message: { asset in Text("This also removes every clip using “\(asset.name)” from the timeline. The original file stays on disk.") }
    }
}

private struct AssetTile: View {
    let asset: MediaAsset
    let used: Bool
    let place, append, remove: () -> Void
    @State private var hover = false
    @State private var frame: CGImage?
    @State private var missing = false
    @Environment(\.controlActiveState) private var active

    private func refresh() {
        missing = !FileManager.default.fileExists(atPath: asset.path)
        frame = missing ? nil : ThumbnailStore.shared.image(asset, second: 0)
    }

    private var artwork: some View {
        Color.clear.background(Theme.raised).overlay {
            if missing {
                VStack { Image(systemName: "exclamationmark.triangle"); Text("Missing").font(.caption) }
                    .foregroundStyle(.orange)
            } else if let frame {
                Image(decorative: frame, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: asset.kind == .audio ? "waveform" : "photo")
                    .font(.title).foregroundStyle(Theme.muted)
            }
        }.clipped()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            artwork.aspectRatio(asset.height > asset.width ? 9.0/16 : 1.35, contentMode: .fit)
                .overlay(alignment: .bottom) {
                    HStack(spacing: 1) {
                        Text(runtime(asset.duration.seconds)).monospacedDigit().padding(3).background(.black.opacity(0.75), in: Capsule())
                        Spacer(minLength: 0)
                        if used { Text("Added").padding(3).background(.black.opacity(0.75), in: Capsule()) }
                    }.font(.system(size: 10, weight: .medium)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.75).padding(4)
                }
                .overlay(alignment: .topTrailing) {
                    if hover && !missing {
                        IconButton("plus", "Add at playhead", size: 24, action: place)
                            .background(Theme.panel, in: Circle()).padding(4)
                    }
                }.clipShape(.rect(cornerRadius: 6))
            Text(asset.name).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(Theme.muted)
        }
        .help(asset.path).onHover { hover = $0 }
        .onAppear { refresh() }.onChange(of: active) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: ThumbnailStore.didUpdate)) { _ in
            if frame == nil && !missing && asset.kind != .audio { frame = ThumbnailStore.shared.image(asset, second: 0) }
        }
        .draggable("asset:\(asset.id.uuidString)") { artwork.frame(width: 90, height: 60).clipShape(.rect(cornerRadius: 6)) }
        .contextMenu {
            Button("Add to end", action: append).disabled(missing)
            Button("Add at playhead", action: place).disabled(missing)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([asset.url]) }.disabled(missing)
            Divider()
            Button("Remove from project", role: .destructive, action: remove)
        }
    }
}

struct StylesPanel: View {
    let session: EditorSession
    let ui: EditorUI
    @State private var search = ""
    @State private var kind = "All"

    var body: some View {
        let styles = VideoStyle.all.filter {
            (kind == "All" || kind == $0.kind) && (search.isEmpty || "\($0.name) \($0.line)".localizedCaseInsensitiveContains(search))
        }
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader(title: "Styles")
            Text("Pick a style to draft a chat prompt.").font(.callout).foregroundStyle(Theme.muted)
            SearchField(prompt: "Search styles", text: $search)
            ScrollView {
                Flow {
                    ForEach(VideoStyle.kinds, id: \.self) { item in
                        Button(item) { kind = item }
                            .buttonStyle(.plain).font(.callout).padding(.horizontal, 10).padding(.vertical, 5)
                            .foregroundStyle(kind == item ? Theme.onStrong : Theme.muted)
                            .background(kind == item ? Theme.strong : Color.clear, in: Capsule())
                            .overlay { Capsule().strokeBorder(Theme.line) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 6)
                if styles.isEmpty { Text("No matching styles").foregroundStyle(Theme.muted) }
                LazyVGrid(columns: [.init(.adaptive(minimum: 98), spacing: 10, alignment: .top)], spacing: 16) {
                    ForEach(styles) { style in
                        let selected = Chats.of(session).draft == style.prompt
                        Button {
                            Chats.of(session).draft = style.prompt
                            Prefs.shared.showChat = true
                            session.notice = "“\(style.name)” is in your chat draft. Review it before sending."
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                StyleArt(style: style).overlay(alignment: .topTrailing) {
                                    if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .black).padding(6) }
                                }
                                Text(style.name).font(.system(size: 12, weight: .semibold))
                                Text(selected ? "In chat draft" : style.line).font(.caption).foregroundStyle(Theme.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help(style.prompt)
                    }
                }
            }
        }.padding(14)
    }
}

private struct StyleArt: View {
    let style: VideoStyle
    var body: some View {
        let ink = Color(hue: style.hue, saturation: 0.66, brightness: 0.94)
        LinearGradient(colors: [ink, ink.mix(with: .black, by: 0.76)], startPoint: .topLeading, endPoint: .bottomTrailing)
            .aspectRatio(1.45, contentMode: .fit)
            .overlay {
                Canvas { context, size in
                    context.translateBy(x: size.width / 2, y: size.height / 2)
                    context.rotate(by: .degrees(style.hue * 180))
                    for i in 1...14 {
                        let w = CGFloat(i) * size.width / 10
                        let h = w * (0.4 + style.hue)
                        let rect = CGRect(x: -w/2, y: -h/2, width: w, height: h)
                        let path = style.kind == "Social" ? Path(rect) : Path(ellipseIn: rect)
                        context.stroke(path, with: .color(.white.opacity(0.24)), lineWidth: 1)
                        context.rotate(by: .degrees(style.hue * 9))
                    }
                }
                Image(systemName: style.icon).font(.system(size: 28, weight: .semibold)).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 5)
            }.clipShape(.rect(cornerRadius: 9))
    }
}

struct AudioPanel: View {
    let session: EditorSession
    let ui: EditorUI
    @State private var effects = false
    @State private var search = ""
    @State private var files: [URL] = []
    @State private var loading = true
    @State private var error: String?
    @State private var player = AVPlayer()
    @State private var current: URL?
    @State private var playing = false
    @State private var revision = 0

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.prompt = "Choose folder"
        if picker.runModal() == .OK, let url = picker.url {
            Prefs.shared.musicFolder = url.path
            revision += 1
        }
    }

    @concurrent private static func scan(_ path: String) async throws -> [URL] {
        guard !path.isEmpty else { return [] }
        guard let items = FileManager.default.enumerator(at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { throw CocoaError(.fileReadNoPermission) }
        var result: [URL] = []
        while let url = items.nextObject() as? URL {
            try Task.checkCancellation()
            if items.level >= 6 { items.skipDescendants() }
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            result.append(url)
            if result.count == 5000 { break }
        }
        return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        playing = false
    }

    private func toggle(_ url: URL) {
        if current == url && playing {
            player.pause()
            playing = false
        } else {
            if current != url {
                player.replaceCurrentItem(with: AVPlayerItem(url: url))
                current = url
            }
            player.play()
            playing = true
        }
    }

    var body: some View {
        let folder = Prefs.shared.musicFolder
        let matches = files.filter { search.isEmpty || $0.lastPathComponent.localizedCaseInsensitiveContains(search) }
        VStack(spacing: 12) {
            Picker("Audio", selection: $effects) {
                Text("Music").tag(false)
                Text("Sound effects").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            Divider()
            HStack(spacing: 6) {
                SearchField(prompt: effects ? "Search effects" : "Search music", text: $search)
                if !effects && !folder.isEmpty { IconButton("folder", "Choose music folder", action: chooseFolder) }
            }
            ScrollView {
                if loading {
                    ProgressView().controlSize(.small).padding()
                } else if files.isEmpty {
                    if effects {
                        MediaHint(icon: "waveform", title: "Can’t load effects", detail: error ?? "Try again.")
                        Button("Retry") { revision += 1 }.buttonStyle(PillStyle())
                    } else {
                        MediaHint(icon: "music.note.list", title: folder.isEmpty ? "Your music" : "No music found",
                                  detail: error ?? "Choose a folder of music you have the rights to use. We’ll include subfolders too.")
                        Button("Choose folder", action: chooseFolder).buttonStyle(PillStyle(strong: true))
                    }
                } else if matches.isEmpty {
                    Text("No matching sounds").foregroundStyle(Theme.muted)
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(matches, id: \.self) { url in
                            AudioRow(url: url, playing: current == url && playing, locked: session.playback.isPlaying) {
                                toggle(url)
                            } add: {
                                Actions(s: session, ui: ui).importAndPlace([url], at: session.playhead)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .task(id: "\(effects)-\(revision)-\(folder)") {
            stop()
            loading = true
            files = []
            error = nil
            do {
                let found = effects ? try await SoundEffects.files() : try await Self.scan(folder)
                guard !Task.isCancelled else { return }
                files = found
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
        .onChange(of: effects) { search = "" }
        .onChange(of: session.playback.isPlaying) { if session.playback.isPlaying { stop() } }
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { note in
            if let item = note.object as? AVPlayerItem, item === player.currentItem { stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification)) { note in
            if let item = note.object as? AVPlayerItem, item === player.currentItem {
                stop()
                session.notice = "Couldn’t preview this file."
            }
        }
    }
}

private struct AudioRow: View {
    let url: URL
    let playing, locked: Bool
    let preview, add: () -> Void
    @State private var duration = "…"
    @State private var hover = false

    var body: some View {
        HStack(spacing: 9) {
            IconButton(playing ? "pause" : "play", playing ? "Pause preview" : "Play preview",
                       size: 32, action: preview)
                .background(Theme.raised, in: Circle()).disabled(locked)
            VStack(alignment: .leading, spacing: 3) {
                Text(url.deletingPathExtension().lastPathComponent).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                Text(duration + " · " + url.pathExtension.uppercased()).font(.caption).monospacedDigit().foregroundStyle(Theme.muted)
            }.frame(maxWidth: .infinity, alignment: .leading).help(url.path)
            IconButton("plus", "Add at playhead", action: add)
                .overlay { Circle().strokeBorder(Theme.line).allowsHitTesting(false) }
        }
        .padding(6).background(hover ? Theme.selected : Color.clear, in: .rect(cornerRadius: 8))
        .onHover { hover = $0 }
        .draggable(url)
        .task(id: url) {
            let time = try? await AVURLAsset(url: url).load(.duration)
            if !Task.isCancelled { duration = time.map { runtime($0.seconds) } ?? "Unavailable" }
        }
    }
}
