import EditorCore
import EditorEngine
import SwiftUI

struct LibraryPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "LibraryPanel").padding(14) }
}

struct StylesPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "StylesPanel").padding(14) }
}

struct AudioPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "AudioPanel").padding(14) }
}
