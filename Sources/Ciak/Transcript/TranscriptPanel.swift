import SwiftUI

/// The transcript of the clip currently under the playhead (falling back to
/// the first edited clip) with silences and filler words marked for cutting.
/// Cut ranges passed to `onCut` are in the clip file's own seconds (before
/// trims and speed changes); the editor converts them.
struct TranscriptPanel: View {
    let project: Project
    let activeClipID: UUID?
    var activeWordIndex: Int? = nil
    var canEdit: Bool = true
    var store = ProjectStore()
    @Binding var minSilence: Double
    /// Findings the user unticked ("<clip id>/<finding id>"); everything else is selected.
    @Binding var unticked: Set<String>
    let onCut: (UUID, [ClosedRange<Double>]) -> Void
    var onRestoreCut: ((UUID, ClipRange) -> Void)?
    var onClearCuts: ((UUID) -> Void)?
    var onSeek: ((UUID, Double) -> Void)?
    var onEditWord: ((Clip, Int, String) -> Void)?
    var onClose: (() -> Void)?

    init(project: Project,
         activeClipID: UUID? = nil,
         activeWordIndex: Int? = nil,
         canEdit: Bool = true,
         store: ProjectStore = ProjectStore(),
         minSilence: Binding<Double> = .constant(AnalysisSettings().minSilence),
         unticked: Binding<Set<String>> = .constant([]),
         onCut: @escaping (UUID, [ClosedRange<Double>]) -> Void,
         onRestoreCut: ((UUID, ClipRange) -> Void)? = nil,
         onClearCuts: ((UUID) -> Void)? = nil,
         onSeek: ((UUID, Double) -> Void)? = nil,
         onEditWord: ((Clip, Int, String) -> Void)? = nil,
         onClose: (() -> Void)? = nil) {
        self.project = project
        self.activeClipID = activeClipID
        self.activeWordIndex = activeWordIndex
        self.canEdit = canEdit
        self.store = store
        self._minSilence = minSilence
        self._unticked = unticked
        self.onCut = onCut
        self.onRestoreCut = onRestoreCut
        self.onClearCuts = onClearCuts
        self.onSeek = onSeek
        self.onEditWord = onEditWord
        self.onClose = onClose
    }

    private struct EditingTarget: Equatable {
        var clipID: UUID
        var wordIndex: Int
    }

    private var service: TranscriptionService { .shared }
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var editingTarget: EditingTarget?
    @ViewState private var editingText = ""

    private var analysisSettings: AnalysisSettings {
        var settings = AnalysisSettings()
        settings.minSilence = minSilence
        return settings
    }

    private var shownClipID: UUID? {
        let edited = project.editedClips
        if let activeClipID, edited.contains(where: { $0.id == activeClipID }) {
            return activeClipID
        }
        return edited.first?.id
    }

    private var clips: [Clip] {
        let edited = project.editedClips
        if let shownClipID, let clip = edited.first(where: { $0.id == shownClipID }) { return [clip] }
        return edited
    }

    private var activeWordScrollID: String? {
        guard let clipID = shownClipID, let activeWordIndex else { return nil }
        return Self.wordScrollID(clipID: clipID, wordIndex: activeWordIndex)
    }

    private static func wordScrollID(clipID: UUID, wordIndex: Int) -> String {
        "\(clipID.uuidString)/w\(wordIndex)"
    }

    private func transcript(_ clip: Clip) -> ClipTranscript? { service.transcript(of: clip, in: project.id) }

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

    /// Findings in the part of the file this entry plays (several entries
    /// share a file after a split; each shows and cuts only its own part).
    /// A finding belongs to the entry that plays its middle; its cut is
    /// limited to the entry's trim.
    private func findings(_ clip: Clip, settings: AnalysisSettings) -> [TranscriptFinding] {
        guard let transcript = transcript(clip) else { return [] }
        let kept = clip.keptRanges
        guard !kept.isEmpty else { return [] }
        return TranscriptAnalysis.findings(in: transcript, settings: settings).compactMap { finding in
            guard Self.isPlayed((finding.start + finding.end) / 2, in: kept) else { return nil }
            let lower = max(finding.cut.lowerBound, clip.trimIn), upper = min(finding.cut.upperBound, clip.playEnd)
            guard upper > lower else { return nil }
            var finding = finding
            finding.cut = lower...upper
            return finding
        }
    }

    private func key(_ clip: Clip, _ finding: TranscriptFinding) -> String { "\(clip.id)/\(finding.id)" }

    var body: some View {
        let _ = service.revision
        let theme = Theme(colorScheme: colorScheme)
        let settings = analysisSettings
        let currentClips = clips
        let clipFindings = currentClips.map { clip in
            (clip: clip, findings: findings(clip, settings: settings))
        }
        VStack(alignment: .leading, spacing: 0) {
            header(clipFindings: clipFindings)
            Rectangle().fill(theme.divider).frame(height: 1)
            if service.modelState == .missing || service.modelState == .downloading || isDownloadFailed {
                modelBanner
                Rectangle().fill(theme.divider).frame(height: 1)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(clipFindings, id: \.clip.id) { entry in
                            clipSection(entry.clip, findings: entry.findings)
                        }
                        if currentClips.isEmpty {
                            Text("No recorded clips yet.").foregroundStyle(.secondary)
                        }
                    }
                    .padding(12)
                }
                .scrollIndicators(.never)
                .onChange(of: activeWordScrollID) { _, newID in
                    guard let newID else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
        .frame(minWidth: 280)
        .onAppear { service.load(project: project, store: store) }
        .onChange(of: shownClipID) { _, _ in editingTarget = nil }
        .onChange(of: project.id) { _, _ in editingTarget = nil }
        .onChange(of: canEdit) { _, editable in if !editable { editingTarget = nil } }
        .onDisappear { editingTarget = nil }
        .onChange(of: project.clips) { service.load(project: project, store: store) }
    }

    private var isDownloadFailed: Bool {
        if case .downloadFailed = service.modelState { return true }
        return false
    }

    // MARK: Header

    private func header(clipFindings: [(clip: Clip, findings: [TranscriptFinding])]) -> some View {
        let selectedCount = count(in: clipFindings, kinds: [.silence, .filler], onlySelected: true)
        let silenceCount = count(in: clipFindings, kinds: [.silence], onlySelected: false)
        let silenceCutSeconds = clipFindings.reduce(0.0) { total, entry in
            let merged = TranscriptAnalysis.merged(
                entry.findings.filter { $0.kind == .silence }.map(\.cut)
            )
            let rawSeconds = merged.reduce(0.0) { $0 + ($1.upperBound - $1.lowerBound) }
            return total + rawSeconds / max(entry.clip.speed, 0.01)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("TRANSCRIPT")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
                if let onClose {
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Hide transcript (T)")
                }
            }
            HStack(spacing: 6) {
                Button("Cut all silences") { cut(in: clipFindings, kinds: [.silence], onlySelected: false) }
                    .disabled(!canEdit || silenceCount == 0)
                Spacer(minLength: 4)
                Button("Cut selected (\(selectedCount))") {
                    cut(in: clipFindings, kinds: [.silence, .filler], onlySelected: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canEdit || selectedCount == 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(String(format: "Pauses over %.1f s", minSilence))
                        .monospacedDigit()
                    if silenceCount > 0 {
                        Spacer(minLength: 4)
                        Text("\(silenceCount == 1 ? "1 pause" : "\(silenceCount) pauses") · −\(String(format: "%.1f s", silenceCutSeconds))")
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Slider(value: $minSilence, in: 0.3...3)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var modelBanner: some View {
        HStack(spacing: 8) {
            switch service.modelState {
            case .downloading:
                ProgressView().controlSize(.small)
                Text("Downloading the speech model…")
            case .downloadFailed(let message):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text("Download failed: \(message)").lineLimit(2)
                Spacer()
                Button("Retry") { service.downloadModel() }
            default:
                Text("Transcripts need the speech model.")
                Spacer()
                Button("Download speech model (~600 MB)") { service.downloadModel() }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(12)
    }

    // MARK: Clip

    private func clipTitle(_ clip: Clip) -> String {
        if let number = project.editedClips.firstIndex(where: { $0.id == clip.id }) {
            return "Clip \(number + 1)"
        }
        return (clip.fileName as NSString).deletingPathExtension
    }

    private func clipSection(_ clip: Clip, findings: [TranscriptFinding]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(clipTitle(clip)).font(.subheadline.weight(.semibold))
                Text(Self.time(clip.trimIn) + "–" + Self.time(clip.playEnd)).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                let inRangeCutCount = clip.cuts.filter { cut in
                    cut.end > clip.trimIn + 0.01 && cut.start < clip.playEnd - 0.01
                }.count
                if inRangeCutCount > 0, let onClearCuts {
                    Button("Restore all (\(inRangeCutCount))") {
                        onClearCuts(clip.id)
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .disabled(!canEdit)
                    .help("Restore all cut silences and fillers in this clip")
                }
                statusLabel(clip)
            }
            if let transcript = transcript(clip) {
                let items = items(transcript, findings, clip: clip)
                if items.isEmpty {
                    Text("No speech.").foregroundStyle(.secondary)
                } else {
                    FlowLayout(spacing: 2, lineSpacing: 6) {
                        ForEach(items, id: \.id) { item in itemView(item, clip: clip) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func statusLabel(_ clip: Clip) -> some View {
        switch service.status(of: clip, in: project.id) {
        case .queued?: Text("Waiting").foregroundStyle(.secondary)
        case .transcribing?: HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("Transcribing") }.foregroundStyle(.secondary)
        case .done?:
            if let language = transcript(clip)?.language { Text(language.uppercased()).foregroundStyle(.secondary) }
        case .failed(let message)?:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text("Failed").help(message)
                Button("Retry") { service.retranscribe(clip, in: project, store: store) }.controlSize(.mini)
            }
        case .modelMissing?: Text("Model missing").foregroundStyle(.secondary)
        case nil: EmptyView()
        }
    }

    // MARK: Transcript items

    private enum Item {
        case time(Int, Double)
        case word(Int, TranscriptWord)
        case finding(TranscriptFinding, TranscriptWord?)
        case restoredChip(id: String, label: String, range: ClipRange)

        var id: String {
            switch self {
            case .time(let index, let t): "t\(index)-\(t)"
            case .word(let index, _): "w\(index)"
            case .finding(let finding, _): finding.id
            case .restoredChip(let id, _, _): id
            }
        }
    }

    /// Maps each cut inside `clip.trimIn..<clip.playEnd` to the word slot where
    /// it occurred so cut silences/fillers stay visible inline as 1-click restore pills.
    private func cutChips(for clip: Clip, in transcript: ClipTranscript) -> [Int: [(id: String, label: String, range: ClipRange)]] {
        guard !clip.cuts.isEmpty else { return [:] }
        var grouped: [Int: [(id: String, label: String, range: ClipRange)]] = [:]
        let sortedCuts = clip.cuts.sorted { $0.start < $1.start }
        for (cutIdx, cut) in sortedCuts.enumerated() {
            let lower = max(cut.start, clip.trimIn)
            let upper = min(cut.end, clip.playEnd)
            guard upper > lower + 0.01 else { continue }
            let mid = (lower + upper) / 2
            let cutWords = transcript.words.filter { w in
                let wm = (w.start + w.end) / 2
                return wm >= lower && wm <= upper
            }
            let label: String
            if !cutWords.isEmpty {
                label = cutWords.map(\.text).joined(separator: " ")
            } else {
                label = String(format: "%.1f s", upper - lower)
            }
            // Place at the first word whose start >= mid (or end of transcript).
            let slot = transcript.words.firstIndex { $0.start >= mid } ?? transcript.words.count
            let chipID = "cut-\(cutIdx)-\(Int((lower * 1000).rounded()))"
            grouped[slot, default: []].append((id: chipID, label: label, range: cut))
        }
        return grouped
    }

    /// The words `clip` plays, in order, with silences, fillers, and reversible
    /// cut chips in place. A timestamp opens the transcript and follows every silence.
    private func items(_ transcript: ClipTranscript, _ findings: [TranscriptFinding], clip: Clip) -> [Item] {
        var items: [Item] = []
        let kept = clip.keptRanges
        let silences = Dictionary(grouping: findings.filter { $0.kind == .silence }, by: \.wordIndex)
        let fillers = Dictionary(uniqueKeysWithValues: findings.filter { $0.kind == .filler }.map { ($0.wordIndex, $0) })
        let cutsBySlot = cutChips(for: clip, in: transcript)
        var needsTime = true
        for index in 0...transcript.words.count {
            for silence in silences[index] ?? [] {
                items.append(.finding(silence, nil))
                needsTime = true
            }
            for cut in cutsBySlot[index] ?? [] {
                items.append(.restoredChip(id: cut.id, label: cut.label, range: cut.range))
                needsTime = true
            }
            guard index < transcript.words.count else { break }
            let word = transcript.words[index]
            let filler = fillers[index]
            guard filler != nil || Self.isPlayed((word.start + word.end) / 2, in: kept) else { continue }
            if needsTime { items.append(.time(index, word.start)) }
            needsTime = false
            items.append(filler.map { .finding($0, word) } ?? .word(index, word))
        }
        return items
    }

    private func beginEditing(clip: Clip, wordIndex: Int, text: String) {
        guard canEdit, onEditWord != nil else { return }
        editingText = text
        editingTarget = EditingTarget(clipID: clip.id, wordIndex: wordIndex)
    }

    private func commitEdit(clip: Clip, wordIndex: Int) {
        guard canEdit else {
            editingTarget = nil
            return
        }
        let trimmed = editingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            onEditWord?(clip, wordIndex, trimmed)
        }
        editingTarget = nil
    }

    private func editPopoverBinding(clipID: UUID, wordIndex: Int) -> Binding<Bool> {
        Binding(
            get: { editingTarget == EditingTarget(clipID: clipID, wordIndex: wordIndex) },
            set: { isPresented in
                if !isPresented && editingTarget == EditingTarget(clipID: clipID, wordIndex: wordIndex) {
                    editingTarget = nil
                }
            }
        )
    }

    @ViewBuilder
    private func itemView(_ item: Item, clip: Clip) -> some View {
        switch item {
        case .time(_, let seconds):
            Text(Self.time(seconds))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .padding(.trailing, 2)
        case .word(let index, let word):
            let isActive = (clip.id == shownClipID && activeWordIndex == index)
            Text(word.text)
                .fontWeight(isActive ? .semibold : .regular)
                .foregroundStyle(isActive ? Color.accentColor : (word.confidence < 0.5 ? .secondary : .primary))
                .padding(.horizontal, 3)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(isActive ? Color.accentColor.opacity(0.18) : Color.clear))
                .id(Self.wordScrollID(clipID: clip.id, wordIndex: index))
                .onTapGesture { onSeek?(clip.id, word.start) }
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    beginEditing(clip: clip, wordIndex: index, text: word.text)
                })
                .contextMenu {
                    if canEdit, onEditWord != nil {
                        Button("Edit word…") {
                            beginEditing(clip: clip, wordIndex: index, text: word.text)
                        }
                    }
                }
                .popover(isPresented: editPopoverBinding(clipID: clip.id, wordIndex: index), arrowEdge: .bottom) {
                    WordEditPopover(
                        text: $editingText,
                        onSave: { commitEdit(clip: clip, wordIndex: index) },
                        onCancel: { editingTarget = nil }
                    )
                }
                .help(canEdit && onEditWord != nil
                    ? String(format: "%.2f–%.2f s (double-click to edit)", word.start, word.end)
                    : String(format: "%.2f–%.2f s", word.start, word.end))
        case .finding(let finding, let word):
            let findingKey = key(clip, finding)
            let selected = !unticked.contains(findingKey)
            let isActive = (finding.kind == .filler && clip.id == shownClipID && activeWordIndex == finding.wordIndex)
            HStack(spacing: 3) {
                Button {
                    if selected { unticked.insert(findingKey) } else { unticked.remove(findingKey) }
                } label: {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                }
                .buttonStyle(.plain)
                .help(selected ? "Skip this cut" : "Include in cut")

                Button {
                    let target = max(clip.trimIn, finding.cut.lowerBound - 0.5)
                    onSeek?(clip.id, target)
                } label: {
                    if let word {
                        Text(word.text).fontWeight(isActive ? .semibold : .regular)
                    } else {
                        Text("⏸ " + String(format: "%.1f s", finding.length))
                    }
                }
                .buttonStyle(.plain)
                .help(String(format: "Preview %@ %.2f–%.2f s, cuts %.2f–%.2f s",
                             finding.kind == .silence ? "pause" : "filler",
                             finding.start, finding.end, finding.cut.lowerBound, finding.cut.upperBound))
            }
            .font(finding.kind == .silence ? .caption : .body)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(tint(finding.kind).opacity(selected ? 0.22 : 0.08)))
            .foregroundStyle(selected ? tint(finding.kind) : .secondary)
            .id(finding.kind == .filler
                ? Self.wordScrollID(clipID: clip.id, wordIndex: finding.wordIndex)
                : "\(clip.id.uuidString)/\(finding.id)")
            .contextMenu {
                if let word, canEdit, onEditWord != nil {
                    Button("Edit word…") {
                        beginEditing(clip: clip, wordIndex: finding.wordIndex, text: word.text)
                    }
                }
            }
            .popover(
                isPresented: word == nil ? .constant(false) : editPopoverBinding(clipID: clip.id, wordIndex: finding.wordIndex),
                arrowEdge: .bottom
            ) {
                WordEditPopover(
                    text: $editingText,
                    onSave: { commitEdit(clip: clip, wordIndex: finding.wordIndex) },
                    onCancel: { editingTarget = nil }
                )
            }
        case .restoredChip(_, let label, let range):
            Button {
                onRestoreCut?(clip.id, range)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 9, weight: .semibold))
                    Text(label)
                        .strikethrough()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 0.75, dash: [2.5, 2]))
                )
            }
            .buttonStyle(.plain)
            .disabled(!canEdit || onRestoreCut == nil)
            .help(String(format: "Cut %.2f–%.2f s — click to restore just this cut", range.start, range.end))
        }
    }

    private func tint(_ kind: TranscriptFinding.Kind) -> Color { kind == .silence ? .blue : .orange }

    // MARK: Cutting

    private func ranges(_ clip: Clip, findings: [TranscriptFinding], kinds: Set<TranscriptFinding.Kind>, onlySelected: Bool) -> [ClosedRange<Double>] {
        TranscriptAnalysis.merged(findings
            .filter { kinds.contains($0.kind) && (!onlySelected || !unticked.contains(key(clip, $0))) }
            .map(\.cut))
    }

    private func count(in clipFindings: [(clip: Clip, findings: [TranscriptFinding])], kinds: Set<TranscriptFinding.Kind>, onlySelected: Bool) -> Int {
        clipFindings.reduce(0) { total, entry in
            total + entry.findings.filter { kinds.contains($0.kind) && (!onlySelected || !unticked.contains(key(entry.clip, $0))) }.count
        }
    }

    private func cut(in clipFindings: [(clip: Clip, findings: [TranscriptFinding])], kinds: Set<TranscriptFinding.Kind>, onlySelected: Bool) {
        for entry in clipFindings {
            let ranges = ranges(entry.clip, findings: entry.findings, kinds: kinds, onlySelected: onlySelected)
            if !ranges.isEmpty { onCut(entry.clip.id, ranges) }
        }
    }

    static func time(_ seconds: Double) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let total = Int(clamped.rounded(.down))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct WordEditPopover: View {
    @Binding var text: String
    let onSave: () -> Void
    let onCancel: () -> Void

    @FocusState private var isFocused: Bool

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Edit word")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("Word", text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
                .focused($isFocused)
                .onSubmit {
                    if canSave { onSave() }
                }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: onSave)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .controlSize(.small)
        .padding(10)
        .onAppear { isFocused = true }
    }
}

/// Lays children out left to right, wrapping to a new line when full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Without a proposed width, wrap at a panel-like width rather than one endless line.
        let frames = frames(width: proposal.width ?? 360, subviews: subviews)
        let width = frames.map(\.maxX).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        var line: [Int] = []

        // Centers the items of a finished line vertically.
        func closeLine() {
            for index in line { frames[index].origin.y = y + (lineHeight - frames[index].height) / 2 }
            line = []
        }

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                closeLine()
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            line.append(frames.count)
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        closeLine()
        return frames
    }
}
