import SwiftUI

/// The transcript panel under the inspector, following the clip and word
/// currently under the playhead. Cuts go to `editor.applyCuts` in seconds of
/// the clip's file; clicking a word moves the playhead there.
struct TranscriptSlot: View {
    let editor: Editor

    @ViewState private var activeClipID: UUID?
    @ViewState private var activeWordIndex: Int?
    @ViewState private var timeListenerID: UUID?

    private var service: TranscriptionService { .shared }

    var body: some View {
        Group {
            if let project = editor.project {
                TranscriptPanel(
                    project: project,
                    activeClipID: activeClipID,
                    activeWordIndex: activeWordIndex,
                    store: editor.state.store,
                    onCut: { id, ranges in editor.applyCuts(clipID: id, ranges: ranges) },
                    onSeek: { id, seconds in
                        // The entry that plays that moment of the file (a split file has several).
                        guard let shown = project.clips.first(where: { $0.id == id }) else { return }
                        let clip = project.editedClips.first { $0.fileName == shown.fileName && $0.plays(seconds) } ?? shown
                        guard let start = editor.startTime(of: clip.id) else { return }
                        editor.player.seek(to: start + clip.editedOffset(ofSourceTime: seconds))
                    },
                    onClose: { editor.toggleTranscript() }
                )
            } else {
                Text("Record a clip to see its transcript.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            attachTimeListener()
        }
        .onDisappear {
            detachTimeListener()
        }
        .onChange(of: service.transcripts.count) { _, _ in
            editor.refreshCaptionsIfNeeded()
            updatePlaybackState(at: editor.player.time)
        }
        .onChange(of: editor.project?.editedClips) { _, _ in
            updatePlaybackState(at: editor.player.time)
        }
    }

    private func attachTimeListener() {
        detachTimeListener()
        timeListenerID = editor.player.addTimeListener { time in
            updatePlaybackState(at: time)
        }
    }

    private func detachTimeListener() {
        if let id = timeListenerID {
            editor.player.removeTimeListener(id)
            timeListenerID = nil
        }
    }

    private func updatePlaybackState(at time: Double) {
        guard let project = editor.project else {
            if activeClipID != nil { activeClipID = nil }
            if activeWordIndex != nil { activeWordIndex = nil }
            return
        }
        let clips = project.editedClips
        var start = 0.0
        var foundClip: Clip?
        var offset = 0.0
        for clip in clips {
            let end = start + clip.editedDuration
            if time < end || clip.id == clips.last?.id {
                foundClip = clip
                offset = min(max(time - start, 0), clip.editedDuration)
                break
            }
            start = end
        }
        let newClipID = foundClip?.id
        var newWordIndex: Int?
        if let clip = foundClip,
           let transcript = service.transcript(of: clip, in: project.id) {
            let sourceTime = clip.sourceTime(atEditedOffset: offset)
            newWordIndex = Self.wordIndex(at: sourceTime, in: transcript, clip: clip)
        }
        if activeClipID != newClipID { activeClipID = newClipID }
        if activeWordIndex != newWordIndex { activeWordIndex = newWordIndex }
    }

    private static func wordIndex(at sourceTime: Double, in transcript: ClipTranscript, clip: Clip) -> Int? {
        let words = transcript.words
        if let exact = words.firstIndex(where: { word in
            clip.plays((word.start + word.end) / 2) && sourceTime + 1e-6 >= word.start && sourceTime < word.end
        }) {
            return exact
        }
        return words.lastIndex(where: { word in
            clip.plays((word.start + word.end) / 2) && sourceTime >= word.start - 1e-6 && sourceTime <= word.end + 1e-6
        })
    }
}
