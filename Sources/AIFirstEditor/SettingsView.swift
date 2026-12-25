import EditorAI
import SwiftUI

struct SettingsView: View {
    var body: some View { Text("Settings").frame(width: 560, height: 480) }
}

/// Pill that shows the current model and opens the model menu.
struct ModelPicker: View {
    var body: some View { Text(Prefs.shared.model.title) }
}
