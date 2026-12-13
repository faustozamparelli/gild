import SwiftUI

/// The transcript of the clip currently under the playhead (falling back to
/// the first edited clip) with silences and filler words marked for cutting.
/// Cut ranges passed to `onCut` are in the clip file's own seconds (before
/// trims and speed changes); the editor converts them.
struct TranscriptPanel: View {
    let project: Project
    let activeClipID: UUID?
    var activeWordIndex: Int? = nil
    var store = ProjectStore()
    let onCut: (UUID, [ClosedRange<Double>]) -> Void
    var onSeek: ((UUID, Double) -> Void)?
    var onClose: (() -> Void)?

    init(project: Project,
         activeClipID: UUID? = nil,
         activeWordIndex: Int? = nil,
         store: ProjectStore = ProjectStore(),
         onCut: @escaping (UUID, [ClosedRange<Double>]) -> Void,
         onSeek: ((UUID, Double) -> Void)? = nil,
         onClose: (() -> Void)? = nil) {
        self.project = project
        self.activeClipID = activeClipID
        self.activeWordIndex = activeWordIndex
        self.store = store
        self.onCut = onCut
        self.onSeek = onSeek
        self.onClose = onClose
    }

    private var service: TranscriptionService { .shared }
    @ViewState private var settings = AnalysisSettings()
    /// Findings the user unticked ("<clip id>/<finding id>"); everything else is selected.
    @ViewState private var unticked: Set<String> = []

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

    /// Findings in the part of the file this entry plays (several entries
    /// share a file after a split; each shows and cuts only its own part).
    /// A finding belongs to the entry that plays its middle; its cut is
    /// limited to the entry's trim.
    private func findings(_ clip: Clip) -> [TranscriptFinding] {
        guard let transcript = transcript(clip) else { return [] }
        return TranscriptAnalysis.findings(in: transcript, settings: settings).compactMap { finding in
            guard clip.plays((finding.start + finding.end) / 2) else { return nil }
            let lower = max(finding.cut.lowerBound, clip.trimIn), upper = min(finding.cut.upperBound, clip.playEnd)
            guard upper > lower else { return nil }
            var finding = finding
            finding.cut = lower...upper
            return finding
        }
    }

    private func key(_ clip: Clip, _ finding: TranscriptFinding) -> String { "\(clip.id)/\(finding.id)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if service.modelState == .missing || service.modelState == .downloading || isDownloadFailed {
                modelBanner
                Divider()
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(clips) { clip in clipSection(clip) }
                        if clips.isEmpty {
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
        .onChange(of: project.clips) { service.load(project: project, store: store) }
    }

    private var isDownloadFailed: Bool {
        if case .downloadFailed = service.modelState { return true }
        return false
    }

    // MARK: Header

    private var header: some View {
        let selectedCount = count(kinds: [.silence, .filler], onlySelected: true)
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
                Button("Cut all silences") { cut(kinds: [.silence], onlySelected: false) }
                    .disabled(count(kinds: [.silence], onlySelected: false) == 0)
                Spacer(minLength: 4)
                Button("Cut selected (\(selectedCount))") {
                    cut(kinds: [.silence, .filler], onlySelected: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedCount == 0)
            }
            HStack(spacing: 8) {
                Text("Pauses over")
                Slider(value: $settings.minSilence, in: 0.3...3)
                Text(String(format: "%.1f s", settings.minSilence))
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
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

    private func clipSection(_ clip: Clip) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(clipTitle(clip)).font(.subheadline.weight(.semibold))
                Text(Self.time(clip.trimIn) + "–" + Self.time(clip.playEnd)).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                statusLabel(clip)
            }
            if let transcript = transcript(clip) {
                let items = items(transcript, findings(clip), clip: clip)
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
        case time(Double)
        case word(Int, TranscriptWord)
        case finding(TranscriptFinding, TranscriptWord?)

        var id: String {
            switch self {
            case .time(let t): "t\(t)"
            case .word(let index, _): "w\(index)"
            case .finding(let finding, _): finding.id
            }
        }
    }

    /// The words `clip` plays, in order, with silences between them and
    /// fillers in place of their word. A timestamp opens the transcript and
    /// follows every silence.
    private func items(_ transcript: ClipTranscript, _ findings: [TranscriptFinding], clip: Clip) -> [Item] {
        var items: [Item] = []
        let silences = Dictionary(grouping: findings.filter { $0.kind == .silence }, by: \.wordIndex)
        let fillers = Dictionary(uniqueKeysWithValues: findings.filter { $0.kind == .filler }.map { ($0.wordIndex, $0) })
        var needsTime = true
        for index in 0...transcript.words.count {
            for silence in silences[index] ?? [] {
                items.append(.finding(silence, nil))
                needsTime = true
            }
            guard index < transcript.words.count else { break }
            let word = transcript.words[index]
            let filler = fillers[index]
            guard filler != nil || clip.plays((word.start + word.end) / 2) else { continue }
            if needsTime { items.append(.time(word.start)) }
            needsTime = false
            items.append(filler.map { .finding($0, word) } ?? .word(index, word))
        }
        return items
    }

    @ViewBuilder
    private func itemView(_ item: Item, clip: Clip) -> some View {
        switch item {
        case .time(let seconds):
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
                .help(String(format: "%.2f–%.2f s", word.start, word.end))
        case .finding(let finding, let word):
            let selected = !unticked.contains(key(clip, finding))
            let isActive = (finding.kind == .filler && clip.id == shownClipID && activeWordIndex == finding.wordIndex)
            Button {
                if selected { unticked.insert(key(clip, finding)) } else { unticked.remove(key(clip, finding)) }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                    if let word {
                        Text(word.text).fontWeight(isActive ? .semibold : .regular)
                    } else {
                        Text("⏸ " + String(format: "%.1f s", finding.length))
                    }
                }
                .font(finding.kind == .silence ? .caption : .body)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(tint(finding.kind).opacity(selected ? 0.22 : 0.08)))
                .foregroundStyle(selected ? tint(finding.kind) : .secondary)
            }
            .buttonStyle(.plain)
            .id(finding.kind == .filler
                ? Self.wordScrollID(clipID: clip.id, wordIndex: finding.wordIndex)
                : "\(clip.id.uuidString)/\(finding.id)")
            .help(String(format: "%@ %.2f–%.2f s, cuts %.2f–%.2f s", finding.kind == .silence ? "Pause" : "Filler",
                         finding.start, finding.end, finding.cut.lowerBound, finding.cut.upperBound))
        }
    }

    private func tint(_ kind: TranscriptFinding.Kind) -> Color { kind == .silence ? .blue : .orange }

    // MARK: Cutting

    private func ranges(_ clip: Clip, kinds: Set<TranscriptFinding.Kind>, onlySelected: Bool) -> [ClosedRange<Double>] {
        TranscriptAnalysis.merged(findings(clip)
            .filter { kinds.contains($0.kind) && (!onlySelected || !unticked.contains(key(clip, $0))) }
            .map(\.cut))
    }

    private func count(kinds: Set<TranscriptFinding.Kind>, onlySelected: Bool) -> Int {
        clips.reduce(0) { total, clip in
            total + findings(clip).filter { kinds.contains($0.kind) && (!onlySelected || !unticked.contains(key(clip, $0))) }.count
        }
    }

    private func cut(kinds: Set<TranscriptFinding.Kind>, onlySelected: Bool) {
        for clip in clips {
            let ranges = ranges(clip, kinds: kinds, onlySelected: onlySelected)
            if !ranges.isEmpty { onCut(clip.id, ranges) }
        }
    }

    static func time(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", total / 60, total % 60)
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
