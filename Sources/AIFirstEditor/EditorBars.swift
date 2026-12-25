import EditorCore
import EditorEngine
import SwiftUI

struct EditorHeader: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "EditorHeader").padding(14) }
}

struct TimelineToolbar: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "TimelineToolbar").padding(14) }
}
