import SwiftUI

/// Space for the transcript panel under the inspector. The panel removes
/// words by calling `editor.applyCuts(clipID:ranges:)` with stretches in
/// seconds of the clip's file.
struct TranscriptSlot: View {
    let editor: Editor

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Transcript").font(.headline)
            Text("The transcript of the selected clip will appear here; deleting words will cut them from the video.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
