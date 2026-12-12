import SwiftUI

/// The transcript panel under the inspector, for the selected clip (or all
/// clips when none is selected). Cuts go to `editor.applyCuts` in seconds of
/// the clip's file; clicking a word moves the playhead there.
struct TranscriptSlot: View {
    let editor: Editor

    var body: some View {
        if let project = editor.project {
            TranscriptPanel(project: project, selectedClipID: editor.selectedClipID, store: editor.state.store,
                            onCut: { id, ranges in editor.applyCuts(clipID: id, ranges: ranges) },
                            onSeek: { id, seconds in
                                // The entry that plays that moment of the file (a split file has several).
                                guard let shown = project.clips.first(where: { $0.id == id }) else { return }
                                let clip = project.editedClips.first { $0.fileName == shown.fileName && $0.plays(seconds) } ?? shown
                                guard let start = editor.startTime(of: clip.id) else { return }
                                editor.player.seek(to: start + clip.editedOffset(ofSourceTime: seconds))
                            })
        } else {
            Text("Record a clip to see its transcript.").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
