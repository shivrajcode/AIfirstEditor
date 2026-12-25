import EditorCore
import EditorEngine
import SwiftUI

struct ChatView: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View { PanelHeader(title: "ChatView").padding(14) }
}
