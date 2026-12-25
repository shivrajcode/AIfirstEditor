import EditorCore
import EditorEngine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct HomeView: View {
    let w: WindowModel
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""
    @State private var kind = "All"
    @State private var prompt = ""
    @State private var files: [URL] = []
    @State private var targeted = false
    @State private var sending = false
    @State private var renameID: UUID?
    @State private var newName = ""
    @FocusState private var composing: Bool

    private var projects: [ProjectStore.Summary] {
        ProjectStore.shared.summaries.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            switch w.homeSection {
            case .dashboard: dashboard
            case .projects: library(styles: false)
            case .styles: library(styles: true)
            }
        }
        .alert("Rename project", isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } }), presenting: renameID) { id in
            TextField("Project name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                ProjectStore.shared.rename(id, to: newName)
            }.disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack { Logo(size: 28); Text("AIFirstEditor").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text) }
                .padding(.leading, 7).padding(.bottom, 14)
            SearchField(prompt: w.homeSection == .styles ? "Search styles" : "Search projects", text: $query)
                .onChange(of: query) { _, value in
                    if !value.isEmpty && w.homeSection == .dashboard { w.homeSection = .projects }
                }.padding(.bottom, 9)
            nav("Dashboard", "square.grid.2x2", .dashboard)
            nav("Projects", "folder", .projects)
            nav("Styles", "movieclapper", .styles)
            Spacer()
            let count = Models.shared.readyCount
            Button { openSettings() } label: {
                HStack {
                    Circle().fill(count > 0 ? Theme.accent : Theme.muted).frame(width: 7, height: 7)
                    Text(count == 1 ? "1 AI ready" : "\(count) AIs ready")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption2)
                }.padding(12).overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line) }
            }.padding(.bottom, 6)
            Button { openSettings() } label: {
                Label("Settings", systemImage: "gearshape").padding(10).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }
            if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !version.isEmpty {
                Text("Version \(version)").font(.caption).padding(.leading, 10)
            }
        }
        .buttonStyle(.plain).foregroundStyle(Theme.muted).padding(.horizontal, 13).padding(.vertical, 22)
        .frame(width: 220).background(Theme.panel)
    }

    private func nav(_ title: String, _ icon: String, _ section: HomeSection) -> some View {
        let active = w.homeSection == section
        return Button {
            query = ""
            kind = "All"
            w.homeSection = section
        } label: {
            HStack(spacing: 10) { Image(systemName: icon).frame(width: 16); Text(title); Spacer() }
                .padding(10).foregroundStyle(active ? Theme.text : Theme.muted)
                .background(active ? Theme.selected : .clear, in: .rect(cornerRadius: 9)).contentShape(.rect)
        }
    }

    private let suggestions = [
        ("Talking head", "Tight talk"), ("Reel", "Punchy reel"), ("Podcast clip", "Podcast clip"),
        ("Vlog", "Day in the life"), ("Montage", "Montage"), ("Explainer", "Explainer"), ("Product demo", "Product demo")
    ]

    private var dashboard: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 0) {
                    Text("What video are we making today?")
                        .font(.system(size: 41, design: .serif)).tracking(-1).padding(.top, 48).id("top")
                    Text("Describe your video or bring in your media to get started.")
                        .foregroundStyle(Theme.muted).padding(.top, 10)
                    composer.frame(maxWidth: 700).padding(.top, 42)
                    Flow(spacing: 8, centered: true) {
                        ForEach(suggestions, id: \.0) { title, name in
                            Button(title) {
                                fill(VideoStyle.all.first { $0.name == name }?.prompt ?? "Make a \(title.lowercased()) video.")
                            }.buttonStyle(PillStyle()).fixedSize()
                        }
                    }.frame(maxWidth: 660).padding(.top, 20).padding(.bottom, 42)
                    if !projects.isEmpty {
                        shelf("Recent projects", .projects) {
                            ForEach(projects.prefix(10)) { project in projectCard(project).frame(width: 208) }
                        }.padding(.bottom, 18)
                    }
                    shelf("Styles", .styles) {
                        ForEach(VideoStyle.all) { style in styleCard(style).frame(width: 164) }
                    }
                }.padding(.horizontal, 24).padding(.bottom, 24)
            }
            .onChange(of: composing) { _, active in if active { reader.scrollTo("top", anchor: .top) } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
        .overlay { if targeted { RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.accent, lineWidth: 2).padding(8).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in
            let media = urls.filter { url in
                guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return false }
                return MediaImporter.types.contains { type.conforms(to: $0) }
            }
            attach(media)
            return !media.isEmpty
        } isTargeted: { targeted = $0 }
    }

    private func shelf<Cards: View>(_ title: String, _ section: HomeSection, @ViewBuilder cards: () -> Cards) -> some View {
        VStack(spacing: 16) {
            HStack {
                Text(title).font(.system(size: 16, weight: .semibold))
                Spacer()
                Button("View all") { w.homeSection = section }.buttonStyle(.plain).foregroundStyle(Theme.muted)
            }.padding(.horizontal, 20)
            ScrollView(.horizontal) { LazyHStack(alignment: .top, spacing: 14) { cards() }.padding(.horizontal, 20) }
        }.padding(.vertical, 20).background(Theme.panel, in: .rect(cornerRadius: 18))
    }

    private func fill(_ text: String) {
        query = ""
        w.homeSection = .dashboard
        prompt = text
        composing = true
    }

    private func attach(_ urls: [URL]) {
        for url in urls where !files.contains(url) { files.append(url) }
    }

    private var message: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { !sending && (!message.isEmpty || !files.isEmpty) }

    private func send() {
        guard canSend, w.active == nil else { return }
        sending = true
        let text = message, urls = files
        let name = String(text.split(whereSeparator: \.isWhitespace).prefix(7).joined(separator: " ").prefix(48))
        let session = w.newProject(name: name.isEmpty ? nil : name)
        Task {
            if !urls.isEmpty { await session.importMedia(urls, place: true) }
            if !text.isEmpty && w.tabs.contains(session.id) { Prefs.shared.showChat = true; Chats.of(session).send(text) }
        }
    }

    private var composer: some View {
        VStack(spacing: 10) {
            TextField("Describe your video, or drop footage…", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(3...8).focused($composing)
                .onKeyPress(keys: [.return], phases: .down) { key in
                    if key.modifiers.contains(.shift) {
                        return NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil) ? .handled : .ignored
                    }
                    send()
                    return .handled
                }
                .onSubmit(send).padding(6)
            if files.isEmpty {
                HStack(spacing: 14) {
                    Image(systemName: "photo.on.rectangle.angled").font(.title2).foregroundStyle(Theme.muted)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Drop your footage here").fontWeight(.medium)
                        Text("Video, audio or pictures").font(.caption).foregroundStyle(Theme.muted)
                    }
                    Spacer()
                    Button("Browse") { attach(AppModel.shared.pickMedia()) }.buttonStyle(PillStyle())
                }.padding(14).background(targeted ? Theme.accent.opacity(0.1) : Theme.text.opacity(0.025), in: .rect(cornerRadius: 12))
                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(targeted ? Theme.accent : Theme.muted.opacity(0.4), style: StrokeStyle(dash: [4, 3])) }
            } else {
                ScrollView(.horizontal) {
                    LazyHStack {
                        ForEach(files, id: \.self) { url in
                            HStack(spacing: 5) {
                                Image(systemName: "doc")
                                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 150)
                                IconButton("xmark", "Remove \(url.lastPathComponent)", size: 23) { files.removeAll { $0 == url } }
                            }.padding(6).background(Theme.selected, in: .rect(cornerRadius: 9)).help(url.path)
                        }
                    }
                }.frame(height: 48)
            }
            HStack {
                IconButton("paperclip", "Attach media", size: 32) { attach(AppModel.shared.pickMedia()) }
                Menu {
                    ForEach(VideoStyle.all) { style in Button(style.name) { fill(style.prompt) } }
                } label: { Image(systemName: "wand.and.stars").frame(width: 28, height: 28) }
                .menuStyle(.borderlessButton).tint(Theme.muted).menuIndicator(.hidden).fixedSize().help("Choose a style").accessibilityLabel("Choose a style")
                Spacer()
                ModelPicker()
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.onStrong).frame(width: 34, height: 34).background(Theme.strong, in: .circle)
                }.buttonStyle(.plain).disabled(!canSend).opacity(canSend ? 1 : 0.45)
                    .help("Create project").accessibilityLabel("Create project")
            }
        }.padding(13).background(Theme.raised, in: .rect(cornerRadius: 19))
            .overlay { RoundedRectangle(cornerRadius: 19).strokeBorder(composing ? Theme.muted : Theme.line) }
    }

    private func library(styles: Bool) -> some View {
        let matches = VideoStyle.all.filter {
            (kind == "All" || kind == $0.kind) && (query.isEmpty || "\($0.name) \($0.line) \($0.kind)".localizedCaseInsensitiveContains(query))
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(styles ? "Styles" : "Projects").font(.system(size: 34, design: .serif))
                if styles {
                    Flow {
                        ForEach(VideoStyle.kinds, id: \.self) { item in
                            Button(item) { kind = item }.buttonStyle(PillStyle(strong: kind == item)).fixedSize()
                        }
                    }
                }
                if styles ? matches.isEmpty : projects.isEmpty {
                    let filtered = !query.isEmpty || styles
                    ContentUnavailableView {
                        Label(filtered ? "No matches" : "No projects yet", systemImage: filtered ? "magnifyingglass" : "film")
                    } description: {
                        Text(filtered ? "Try a different search or clear your filters." : "Start with a description or drop footage on the dashboard.")
                    } actions: {
                        Button(filtered ? "Clear filters" : "Go to dashboard") {
                            query = ""
                            kind = "All"
                            if !filtered { w.homeSection = .dashboard }
                        }.buttonStyle(PillStyle())
                    }.padding(.top, 80)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: styles ? 170 : 220), spacing: 18)], spacing: 24) {
                        if styles { ForEach(matches) { styleCard($0) } }
                        else { ForEach(projects) { projectCard($0) } }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(36)
        }.id(styles)
    }

    private func projectCard(_ project: ProjectStore.Summary) -> some View {
        Button { w.open(project.id) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HomePoster(project: project)
                Text(project.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(project.modifiedAt.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(Theme.muted)
            }.contentShape(.rect)
        }.buttonStyle(.plain).help(project.name)
            .contextMenu {
                Button("Open") { w.open(project.id) }
                Button("Rename…") { newName = project.name; renameID = project.id }
                Divider()
                Button("Move to Trash…", role: .destructive) {
                    guard AppModel.shared.confirm("Move “\(project.name)” to Trash?", "The original media files will stay in place.", "Move to Trash") else { return }
                    let owner = AppModel.shared.windows.first { $0.tabs.contains(project.id) } ?? w
                    owner.close(project.id)
                    guard !owner.tabs.contains(project.id) else { return }
                    ProjectStore.shared.delete(project.id)
                }
            }
    }

    private func styleCard(_ style: VideoStyle) -> some View {
        Button { fill(style.prompt) } label: {
            VStack(alignment: .leading, spacing: 8) {
                StylePrint(style: style)
                Text(style.name).fontWeight(.medium)
            }.contentShape(.rect)
        }.buttonStyle(.plain).help(style.line)
    }
}

private struct HomePoster: View {
    let project: ProjectStore.Summary
    @State private var image: CGImage?

    var body: some View {
        Theme.raised.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                else { Image(systemName: "film").font(.title).foregroundStyle(Theme.muted) }
            }
            .overlay(alignment: .bottomTrailing) {
                Text(project.duration.clock).font(.caption.monospacedDigit()).foregroundStyle(.white)
                    .padding(4).background(.black.opacity(0.7), in: .rect(cornerRadius: 5)).padding(7)
            }.clipShape(.rect(cornerRadius: 11))
            .task(id: project) {
                let url = project.poster
                let work = Task.detached(priority: .utility) { () -> CGImage? in
                    guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: 540
                    ] as CFDictionary)
                }
                let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                if !Task.isCancelled { image = result }
            }
    }
}

private struct StylePrint: View {
    let style: VideoStyle

    var body: some View {
        Color.clear.aspectRatio(0.82, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    let scale = geo.size.width / 164
                    ZStack {
                        LinearGradient(colors: [Color(hue: style.hue, saturation: 0.65, brightness: 0.88),
                                                Color(hue: style.hue + 0.05, saturation: 0.83, brightness: 0.21)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        printArt
                    }.frame(width: 164, height: 200).foregroundStyle(.white)
                        .scaleEffect(scale, anchor: .topLeading)
                }
            }.clipShape(.rect(cornerRadius: 12)).accessibilityHidden(true)
    }

    @ViewBuilder private var printArt: some View {
        switch style.name {
        case "Tight talk":
            ForEach(0..<12) { i in
                Circle().stroke(.mint.opacity(0.42), lineWidth: 1.5).frame(width: CGFloat(66 + i * 14)).offset(x: -35, y: 30)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Say it").padding(5).background(.black)
                Text("clearly.").foregroundStyle(.black).padding(5).background(.mint)
            }.font(.system(size: 25, weight: .bold))
        case "Punchy reel":
            ZStack {
                ForEach(0..<5) { i in
                    Text("HOOK").font(.system(size: 52, weight: .black)).tracking(-3)
                        .foregroundStyle(i == 2 ? .yellow : .white.opacity(0.23)).offset(y: CGFloat(i - 2) * 42)
                }
            }.rotationEffect(.degrees(-13))
        case "Podcast clip":
            HStack(spacing: 3) {
                ForEach(0..<31) { i in
                    Capsule().fill(.pink.gradient).frame(width: 3, height: 12 + 98 * abs(sin(Double(i) * 1.7) * sin(Double(i) / 10)))
                }
            }
            Image(systemName: "mic.fill").font(.title).padding(15).background(.black.opacity(0.8), in: .circle)
        case "Explainer":
            Color(red: 1, green: 0.94, blue: 0.78)
            VStack(alignment: .leading, spacing: 5) {
                Image(systemName: "arrow.down.right").font(.largeTitle)
                Text("How it").font(.system(size: 27, design: .serif))
                Text("works.").font(.system(size: 32, weight: .bold, design: .serif)).background(.yellow)
            }.foregroundStyle(.black).offset(x: -9)
        case "Day in the life":
            Circle().fill(.yellow.gradient).frame(width: 100).offset(y: -26)
            ForEach(0..<4) { i in
                Ellipse().fill(Color(hue: 0.04, saturation: 0.65, brightness: 0.75 - Double(i) * 0.15))
                    .frame(width: 290, height: 135).offset(x: i.isMultiple(of: 2) ? -60 : 60, y: CGFloat(75 + 18 * i))
            }
            Text("Sunday").font(.system(size: 30, design: .serif)).italic().offset(y: 32)
        case "Montage":
            ForEach(0..<6) { i in
                RoundedRectangle(cornerRadius: 7).fill(Color(hue: 0.55 + Double(i) * 0.08, saturation: 0.7, brightness: 0.95).gradient)
                    .frame(width: 96, height: 115).overlay { Text("0\(i + 1)").font(.system(size: 46, weight: .heavy)) }
                    .rotationEffect(.degrees(Double(i * 9 - 25))).offset(x: CGFloat(i * 19 - 48), y: CGFloat(i * 19 - 48))
            }
        case "Product demo":
            Ellipse().fill(.white.opacity(0.35)).frame(width: 118, height: 26).offset(y: 52).blur(radius: 6)
            Image(systemName: "cube.fill").font(.system(size: 83)).foregroundStyle(.white.gradient).shadow(radius: 15).offset(y: -10)
        case "Split screen":
            VStack(spacing: 3) {
                ForEach(0..<2) { i in
                    Text(i == 0 ? "A" : "B").font(.system(size: 75, weight: .black))
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(i == 0 ? Color.black.opacity(0.78) : .clear)
                }
            }
        case "Film look":
            RadialGradient(colors: [.orange, .brown, .clear], center: .leading, startRadius: 0, endRadius: 130)
            HStack {
                ForEach(0..<2) { i in
                    if i == 1 { Spacer() }
                    VStack { ForEach(0..<10) { _ in Rectangle().frame(width: 7, height: 11) } }
                }
            }.padding(7).opacity(0.6)
            Text("35 mm").font(.system(size: 31, design: .serif)).italic()
        default:
            ForEach(0..<10) { i in
                Ellipse().stroke(.white.opacity(0.38)).frame(width: 48, height: 210).rotationEffect(.degrees(Double(i * 18)))
            }
            Text("GO").font(.system(size: 56, weight: .black)).italic().shadow(radius: 6)
        }
    }
}
