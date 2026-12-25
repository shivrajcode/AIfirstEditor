import EditorCore
import EditorEngine
import SwiftUI

struct CaptionsPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "CaptionsPanel").padding(14) }
}

struct TranscriptPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "TranscriptPanel").padding(14) }
}
