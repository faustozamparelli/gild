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
                    canEdit: editor.canEdit,
                    store: editor.state.store,
                    minSilence: Binding(get: { editor.minSilence }, set: { editor.minSilence = $0 }),
                    unticked: Binding(get: { editor.untickedFindings }, set: { editor.untickedFindings = $0 }),
                    onCut: { id, ranges in editor.applyCuts(clipID: id, ranges: ranges) },
                    onRestoreCut: { id, range in editor.restoreCut(clipID: id, range: range) },
                    onClearCuts: { id in editor.clearAllCuts(clipID: id) },
                    onSeek: { id, seconds in
                        // The entry that plays that moment of the file (a split file has several).
                        guard let shown = project.clips.first(where: { $0.id == id }) else { return }
                        let clip = project.editedClips.first { $0.fileName == shown.fileName && $0.plays(seconds) } ?? shown
                        guard let start = editor.startTime(of: clip.id) else { return }
                        editor.player.seek(to: start + clip.editedOffset(ofSourceTime: seconds))
                    },
                    onEditWord: { clip, wordIndex, newText in
                        TranscriptionService.shared.updateWord(
                            at: wordIndex,
                            to: newText,
                            clipFileName: clip.fileName,
                            projectID: project.id,
                            projectFolder: editor.state.store.folder(for: project.id)
                        )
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
            updatePlaybackState(at: editor.player.time)
        }
        .onDisappear {
            detachTimeListener()
        }
        .onChange(of: service.revision) { _, _ in
            updatePlaybackState(at: editor.player.time)
        }
        .onChange(of: editor.project?.editedClips) { _, _ in
            updatePlaybackState(at: editor.player.time)
        }
    }

    private func attachTimeListener() {
        detachTimeListener()
        let activeClipBinding = $activeClipID
        let activeWordBinding = $activeWordIndex
        timeListenerID = editor.player.addTimeListener { [weak editor] time in
            guard let editor else { return }
            Self.updatePlaybackState(
                at: time,
                editor: editor,
                activeClipID: activeClipBinding,
                activeWordIndex: activeWordBinding
            )
        }
    }

    private func detachTimeListener() {
        if let id = timeListenerID {
            editor.player.removeTimeListener(id)
            timeListenerID = nil
        }
    }

    private func updatePlaybackState(at time: Double) {
        Self.updatePlaybackState(
            at: time,
            editor: editor,
            activeClipID: $activeClipID,
            activeWordIndex: $activeWordIndex
        )
    }

    private static func updatePlaybackState(
        at time: Double,
        editor: Editor,
        activeClipID: Binding<UUID?>,
        activeWordIndex: Binding<Int?>
    ) {
        guard let project = editor.project else {
            if activeClipID.wrappedValue != nil { activeClipID.wrappedValue = nil }
            if activeWordIndex.wrappedValue != nil { activeWordIndex.wrappedValue = nil }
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
           let transcript = TranscriptionService.shared.transcript(of: clip, in: project.id) {
            let sourceTime = clip.sourceTime(atEditedOffset: offset)
            newWordIndex = Self.wordIndex(at: sourceTime, in: transcript, clip: clip)
        }
        if activeClipID.wrappedValue != newClipID { activeClipID.wrappedValue = newClipID }
        if activeWordIndex.wrappedValue != newWordIndex { activeWordIndex.wrappedValue = newWordIndex }
    }

    private static func isPlayed(_ time: Double, in ranges: [ClipRange]) -> Bool {
        var lo = 0
        var hi = ranges.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if ranges[mid].end <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo < ranges.count else { return false }
        return time >= ranges[lo].start && time < ranges[lo].end
    }

    private static func wordIndex(at sourceTime: Double, in transcript: ClipTranscript, clip: Clip) -> Int? {
        let words = transcript.words
        guard !words.isEmpty else { return nil }
        let ranges = clip.keptRanges
        guard !ranges.isEmpty else { return nil }

        let eps = 1e-6
        // Words are sorted by `start`; find the first word starting after `sourceTime + eps`.
        var lo = 0
        var hi = words.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if words[mid].start <= sourceTime + eps {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        // Scan backward across candidates covering `sourceTime` (typically 1–2 words).
        var exactMatch: Int?
        var fallbackMatch: Int?
        var index = lo - 1
        while index >= 0 {
            let word = words[index]
            if word.end < sourceTime - eps { break }
            if isPlayed((word.start + word.end) / 2, in: ranges) {
                if sourceTime < word.end {
                    exactMatch = index
                }
                if fallbackMatch == nil {
                    fallbackMatch = index
                }
            }
            index -= 1
        }
        return exactMatch ?? fallbackMatch
    }
}
