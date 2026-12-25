import EditorAI
import EditorEngine
import Security
import SwiftUI

struct ModelPicker: View {
    @State private var showing = false
    @Environment(\.openSettings) private var openSettings
    private let prefs = Prefs.shared
    private let models = Models.shared

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                Text(prefs.model.title).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.system(size: 12)).padding(.horizontal, 9).frame(height: 28)
            .background(Theme.selected, in: Capsule())
        }
        .buttonStyle(.plain).help(prefs.model.title)
        .popover(isPresented: $showing) {
            VStack(spacing: 10) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Provider.allCases) { provider in
                            let choices = models.choices.filter { $0.provider == provider }
                            let ready = models.state[provider] == .ready
                            Text(provider.title).font(.caption).foregroundStyle(Theme.muted).padding(.top, 8).padding(.leading, 8)
                            if choices.isEmpty {
                                Button(provider.usesKey ? "Add key" : "Sign in", action: manage).padding(6)
                            }
                            ForEach(choices) { choice in
                                let current = choice.id == prefs.model.id
                                Button {
                                    prefs.model = choice
                                    if ready { showing = false } else { manage() }
                                } label: {
                                    HStack {
                                        Text(choice.title).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        if !ready { Text(provider.usesKey ? "Add key" : "Sign in").foregroundStyle(Theme.muted) }
                                        if current { Image(systemName: "checkmark") }
                                    }
                                    .padding(.horizontal, 8).frame(height: 28)
                                    .background(current ? Theme.selected : .clear, in: .rect(cornerRadius: 8)).contentShape(.rect)
                                }.help(choice.title)
                            }
                        }
                    }
                }.frame(height: 315)
                Divider()
                HStack {
                    Text("Effort").foregroundStyle(Theme.muted)
                    Spacer()
                    Text(effortName(prefs.effort))
                }
                HStack(spacing: 0) {
                    ForEach(Effort.allCases, id: \.self) { step in
                        Button { prefs.effort = step } label: {
                            let active = step == prefs.effort
                            Circle().fill(active ? Theme.strong : Theme.muted)
                                .frame(width: active ? 22 : 4, height: active ? 22 : 4)
                                .frame(maxWidth: .infinity).frame(height: 30).contentShape(.rect)
                        }.help(effortName(step)).accessibilityLabel(effortName(step))
                    }
                }.background(Theme.window, in: Capsule())
                Divider()
                Button(action: manage) {
                    Label("Manage AI connections", systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                }
            }.buttonStyle(.plain).padding(14).frame(width: 286).background(Theme.raised)
        }
    }

    private func effortName(_ step: Effort) -> String { step == .xhigh ? "Extra high" : step.rawValue.capitalized }
    private func manage() { showing = false; openSettings() }
}

struct SettingsView: View {
    private enum Section: String, CaseIterable { case ai = "AI connections", editing = "Editing", about = "About" }
    @State private var section = Section.ai
    @Bindable private var prefs = Prefs.shared
    @State private var languages: [Locale] = []

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Logo(size: 26)
                Text("Settings").font(.title2.bold())
                Spacer()
                Picker("Settings", selection: $section) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            switch section {
            case .ai:
                Label("Prompts, transcripts and some video frames are sent to your chosen AI provider.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, alignment: .leading)
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(Provider.allCases) { Connection(provider: $0) }
                    }
                }
            case .editing:
                Form {
                    Picker("Preview quality", selection: $prefs.quality) {
                        ForEach(PreviewQuality.allCases, id: \.self) { Text($0.title) }
                    }.onChange(of: prefs.quality) { applyPreferences() }
                    Picker("Speech language", selection: $prefs.language) {
                        Text("System default").tag("")
                        if !prefs.language.isEmpty && !languages.contains(where: { $0.identifier == prefs.language }) {
                            Text(prefs.language).tag(prefs.language)
                        }
                        ForEach(languages, id: \.identifier) { locale in
                            Text(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier).tag(locale.identifier)
                        }
                    }.onChange(of: prefs.language) { applyPreferences() }
                    LabeledContent("Music folder") {
                        Text(prefs.musicFolder.isEmpty ? "None" : prefs.musicFolder).lineLimit(1).truncationMode(.middle)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK, let url = panel.url { prefs.musicFolder = url.path }
                        }
                        if !prefs.musicFolder.isEmpty { Button("Clear") { prefs.musicFolder = "" } }
                    }
                    Picker("Theme", selection: $prefs.dark) {
                        Text("Dark").tag(true)
                        Text("Light").tag(false)
                    }
                }.formStyle(.grouped).scrollContentBackground(.hidden)
                    .task { languages = await Transcriber.languages() }
            case .about:
                Spacer()
                Logo(size: 68)
                Text("AIFirstEditor").font(.title.bold())
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text("Version \(version)").foregroundStyle(Theme.muted)
                }
                Spacer()
            }
        }.padding(24).frame(width: 720, height: 620).background(Theme.window)
    }

    private func applyPreferences() {
        for id in AppModel.shared.windows.flatMap(\.tabs) {
            let session = try? ProjectStore.shared.session(id)
            session?.language = prefs.locale
            session?.playback.quality = prefs.quality
        }
    }
}

// A request reads its key asynchronously before it reads the service address.
@MainActor @Observable final class AddressChange {
    static let shared = AddressChange()
    var busy = false
}

private struct Connection: View {
    let provider: Provider
    @State private var key = ""
    @State private var address = Prefs.shared.baseURL
    @State private var busy = false
    @State private var removalFailed = false
    private let models = Models.shared
    private var state: Models.State { models.state[provider] ?? .checking }
    private var compatible: Bool { provider == .compatible }
    // Reads `state` too, so the button updates when a key is saved or removed.
    private var hasKey: Bool { state != .checking && UserDefaults.standard.bool(forKey: "hasKey." + provider.rawValue) }
    private var activeReply: Bool {
        AppModel.shared.windows.flatMap(\.tabs).contains { Chats.isWorking($0) }
    }
    private var changed: Bool { compatible && address != Prefs.shared.baseURL }
    private let presets = [
        ("Gemini", "https://generativelanguage.googleapis.com/v1beta/openai"),
        ("OpenRouter", "https://openrouter.ai/api/v1"),
        ("Ollama", "http://localhost:11434/v1"),
        ("LM Studio", "http://localhost:1234/v1")
    ]

    private var status: String {
        if busy { return "Checking…" }
        switch state {
        case .ready: return "Connected"
        case .checking: return "Checking…"
        case .missing: return provider.usesKey ? "Not connected" : "Not installed"
        case .signedOut: return "Signed out"
        case .failed: return "Connection failed"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(provider.title).fontWeight(.semibold)
                        Circle().fill(state == .ready ? Theme.accent : Theme.muted).frame(width: 6, height: 6)
                        Text(status).font(.caption).foregroundStyle(Theme.muted)
                    }
                    if !provider.usesKey {
                        if state == .missing {
                            let claude = provider == .claudeCLI
                            Link(claude ? "Install Claude Code at claude.com/claude-code" : "Install Codex at openai.com/codex",
                                 destination: URL(string: claude ? "https://claude.com/claude-code" : "https://openai.com/codex")!)
                                .font(.caption)
                        } else {
                            Text(state == .ready ? "Uses your own sign-in on this Mac." : "Sign in through Terminal, then check again.").font(.caption).foregroundStyle(Theme.muted)
                        }
                    }
                }
                Spacer()
                if !provider.usesKey {
                    if state == .signedOut { Button("Sign in") { models.signIn(provider) } }
                    Button("Check again") {
                        busy = true
                        Task { await models.check(provider); busy = false }
                    }
                }
            }
            if compatible {
                HStack {
                    TextField("Base URL", text: $address).onChange(of: address) { key = ""; removalFailed = false }
                    Menu("Presets") {
                        ForEach(presets, id: \.0) { item in Button(item.0) { address = item.1 } }
                    }.fixedSize()
                    Button("Apply address") { save("", changingAddress: true) }
                        .disabled(!changed || !validAddress || state == .checking || activeReply)
                }
                if changed {
                    Text(activeReply ? "Wait for active replies to finish before changing the address." : "Applying a new address removes the previous key. Enter a new key afterwards if required.")
                        .font(.caption).foregroundStyle(Theme.muted)
                }
            }
            if provider.usesKey {
                HStack {
                    SecureField(compatible ? "API key (optional for local services)" : "API key", text: $key)
                    Button("Save key") { save(key) }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if hasKey { Button("Remove") { save("") } }
                }.disabled(changed || (compatible && address.isEmpty))
            }
            if removalFailed { Text("Couldn’t remove the previous key. The address hasn’t changed.").foregroundStyle(.red) }
            if case .failed(let reason) = state {
                Text(reason).textSelection(.enabled).font(.caption).foregroundStyle(Theme.muted)
            }
        }.buttonStyle(PillStyle()).disabled(busy || (compatible && AddressChange.shared.busy)).padding(13).background(Theme.panel, in: .rect(cornerRadius: 12))
    }

    private var validAddress: Bool {
        guard let url = URLComponents(string: address), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        return url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host))
    }

    private func save(_ value: String, changingAddress: Bool = false) {
        if compatible {
            guard !AddressChange.shared.busy, !changingAddress || !activeReply else { return }
            AddressChange.shared.busy = true
        }
        busy = true
        key = ""
        Task {
            defer {
                busy = false
                if compatible { AddressChange.shared.busy = false }
            }
            if changingAddress {
                // Keychain.write(nil) ignores deletion errors. Fail closed before switching hosts.
                let result = await Task.detached {
                    SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "AIFirstEditor",
                                   kSecAttrAccount: Provider.compatible.rawValue] as CFDictionary)
                }.value
                removalFailed = result != errSecSuccess && result != errSecItemNotFound
                guard !removalFailed else { return }
                Prefs.shared.baseURL = address
            }
            await models.saveKey(provider, value)
        }
    }
}
