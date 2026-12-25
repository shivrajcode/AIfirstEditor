import EditorCore
import EditorEngine
import SwiftUI

struct TextPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "TextPanel").padding(14) }
}

struct EffectsPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "EffectsPanel").padding(14) }
}

struct AdjustPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "AdjustPanel").padding(14) }
}
