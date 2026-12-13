import Foundation

/// Something worth cutting in a clip: a silence or a filler word. Times are
/// seconds in the clip file's own timeline.
struct TranscriptFinding: Hashable, Identifiable {
    enum Kind: String { case silence, filler }

    var kind: Kind
    var start: Double
    var end: Double
    /// What to remove: the finding minus a short pad of silence on each side,
    /// so the cut does not sound clipped.
    var cut: ClosedRange<Double>
    /// Position in the transcript: the finding comes right before this word
    /// (`words.count` for the end of the clip). For a filler, the filler itself.
    var wordIndex: Int

    var id: String { "\(kind.rawValue)-\(Int((start * 1000).rounded()))" }
    var length: Double { end - start }
}

struct AnalysisSettings: Hashable {
    /// Gaps between words longer than this are silences.
    var minSilence = 0.7
    /// Silence left on each side of a cut.
    var pad = 0.15
    /// Loud stretches shorter than this inside a gap (a click, a breath) do
    /// not split the silence.
    var maxBlip = 0.15
}

enum TranscriptAnalysis {
    private struct ThresholdKey: Hashable {
        var clipFileName: String
        var createdAt: Date
        var duration: Double
        var energyStep: Double
        var energyCount: Int
        var wordCount: Int
    }

    private struct FindingsKey: Hashable {
        var clipFileName: String
        var createdAt: Date
        var duration: Double
        var text: String
        var settings: AnalysisSettings
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var thresholds: [ThresholdKey: Float?] = [:]
        private var findings: [FindingsKey: [TranscriptFinding]] = [:]

        func threshold(for key: ThresholdKey, compute: () -> Float?) -> Float? {
            lock.lock()
            if let cached = thresholds[key] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let value = compute()
            lock.lock()
            if thresholds.count >= 64 { thresholds.removeAll(keepingCapacity: true) }
            thresholds[key] = value
            lock.unlock()
            return value
        }

        func findings(for key: FindingsKey, compute: () -> [TranscriptFinding]) -> [TranscriptFinding] {
            lock.lock()
            if let cached = findings[key] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let value = compute()
            lock.lock()
            if findings.count >= 128 { findings.removeAll(keepingCapacity: true) }
            findings[key] = value
            lock.unlock()
            return value
        }
    }

    private static let cache = Cache()

    static func findings(in transcript: ClipTranscript, settings: AnalysisSettings = AnalysisSettings()) -> [TranscriptFinding] {
        cachedFindings(for: transcript, settings: settings)
    }

    static func cachedFindings(for transcript: ClipTranscript, settings: AnalysisSettings = AnalysisSettings()) -> [TranscriptFinding] {
        let findingsKey = FindingsKey(
            clipFileName: transcript.clipFileName,
            createdAt: transcript.createdAt,
            duration: transcript.duration,
            text: transcript.text,
            settings: settings
        )
        return cache.findings(for: findingsKey) {
            let thresholdKey = ThresholdKey(
                clipFileName: transcript.clipFileName,
                createdAt: transcript.createdAt,
                duration: transcript.duration,
                energyStep: transcript.energyStep,
                energyCount: transcript.energy.count,
                wordCount: transcript.words.count
            )
            let threshold = cache.threshold(for: thresholdKey) {
                quietThreshold(words: transcript.words, energy: transcript.energy, energyStep: transcript.energyStep)
            }
            let words = threshold.map { trimmed(transcript.words, energy: transcript.energy, step: transcript.energyStep, below: $0) }
                ?? transcript.words
            let silences = silences(words: words, duration: transcript.duration, energy: transcript.energy,
                                    energyStep: transcript.energyStep, threshold: threshold, settings: settings)
            return (silences + fillers(words: words, duration: transcript.duration, settings: settings))
                .sorted { $0.start < $1.start }
        }
    }

    /// Word times shrunk to their loud part. The model's timings come in
    /// 80 ms steps and the word before a pause often runs into the pause
    /// ("Mac." lasting 1.2 s when the voice stops after 0.3 s), which would
    /// hide the silence.
    static func trimmed(_ words: [TranscriptWord], energy: [Float], step: Double, below threshold: Float) -> [TranscriptWord] {
        words.map { word in
            let first = max(0, Int(word.start / step)), last = min(energy.count - 1, Int((word.end / step).rounded(.up)) - 1)
            guard first <= last, let loudFirst = (first...last).first(where: { energy[$0] >= threshold }),
                  let loudLast = (first...last).last(where: { energy[$0] >= threshold }) else { return word }
            var word = word
            word.start = max(word.start, Double(loudFirst) * step)
            word.end = max(word.start, min(word.end, Double(loudLast + 1) * step))
            return word
        }
    }

    // MARK: Fillers

    /// Hesitation sounds in Italian and English. Matched on the whole word
    /// (letters only, lowercased), so real words such as "e", "a", "ma",
    /// "ehi" or "oh" never match.
    private static let fillerPatterns = [
        "^e+h+m*$",   // eh, ehh, ehm, ehmm
        "^e+m+$",     // em, emm
        "^u+h*m+$",   // um, umm, uhm
        "^u+h+$",     // uh, uhh
        "^h*m{2,}$",  // mm, mmm, hmm
        "^h+m+$",     // hm
        "^e+r+m*$",   // er, erm
        "^a+h+$",     // ah, ahh
    ].map { try! NSRegularExpression(pattern: $0) }

    static func isFiller(_ word: String) -> Bool {
        // "'em" (them) and other elisions are words.
        guard !word.contains("'"), !word.contains("’") else { return false }
        let text = TranscriptText.normalized(word)
        guard !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return fillerPatterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    /// Each filler, cut together with the silence around it down to `pad` on each side.
    static func fillers(words: [TranscriptWord], duration: Double, settings: AnalysisSettings) -> [TranscriptFinding] {
        words.indices.compactMap { index in
            let word = words[index]
            guard isFiller(word.text) else { return nil }
            let before = index > 0 ? words[index - 1].end : 0
            let after = index + 1 < words.count ? words[index + 1].start : duration
            let cutStart = word.start - before > settings.pad ? before + settings.pad : word.start
            let cutEnd = after - word.end > settings.pad ? after - settings.pad : word.end
            guard cutEnd > cutStart else { return nil }
            return TranscriptFinding(kind: .filler, start: word.start, end: word.end, cut: cutStart...cutEnd, wordIndex: index)
        }
    }

    // MARK: Silences

    /// Gaps between words (and before the first and after the last) longer
    /// than `minSilence`. With an energy envelope, only the quiet part of a gap
    /// counts: a gap filled with loud non-speech (a laugh, music, typing) is
    /// split or dropped.
    static func silences(words: [TranscriptWord], duration: Double, energy: [Float], energyStep: Double,
                         threshold: Float?, settings: AnalysisSettings) -> [TranscriptFinding] {
        var gaps: [(start: Double, end: Double, before: Int)] = []
        var previousEnd = 0.0
        for (index, word) in words.enumerated() {
            gaps.append((previousEnd, word.start, index))
            previousEnd = max(previousEnd, word.end)
        }
        gaps.append((previousEnd, duration, words.count))

        var result: [TranscriptFinding] = []
        for gap in gaps where gap.end - gap.start >= settings.minSilence {
            let quiet = threshold.map { quietRuns(in: gap.start...gap.end, energy: energy, step: energyStep, below: $0, maxBlip: settings.maxBlip) }
                ?? [gap.start...gap.end]
            for run in quiet where run.upperBound - run.lowerBound >= settings.minSilence {
                // No pad at the clip's own edges: nothing to join there.
                let cutStart = run.lowerBound <= 0.001 ? 0 : run.lowerBound + settings.pad
                let cutEnd = run.upperBound >= duration - 0.001 ? duration : run.upperBound - settings.pad
                guard cutEnd - cutStart > 0.05 else { continue }
                result.append(TranscriptFinding(kind: .silence, start: run.lowerBound, end: run.upperBound,
                                                cut: cutStart...cutEnd, wordIndex: gap.before))
            }
        }
        return result
    }

    /// Loudness (dBFS) below which audio counts as quiet: 40% of the way from
    /// the noise floor (10th percentile of the clip) to the typical speech
    /// level (median during words), at least 6 dB above the floor. Nil without
    /// an envelope or without speech to compare with.
    static func quietThreshold(words: [TranscriptWord], energy: [Float], energyStep: Double) -> Float? {
        guard !energy.isEmpty, energyStep > 0, !words.isEmpty else { return nil }
        let sorted = energy.sorted()
        let floor = sorted[sorted.count / 10]
        var speech: [Float] = []
        for word in words {
            let first = max(0, Int(word.start / energyStep)), last = min(energy.count - 1, Int(word.end / energyStep))
            if first <= last { speech.append(contentsOf: energy[first...last]) }
        }
        guard !speech.isEmpty else { return nil }
        let level = speech.sorted()[speech.count / 2]
        return floor + max(6, 0.4 * (level - floor))
    }

    /// Stretches of `range` whose frames are below `threshold`, joining runs
    /// separated by loud blips no longer than `maxBlip`. Frames past the end
    /// of the envelope count as quiet.
    static func quietRuns(in range: ClosedRange<Double>, energy: [Float], step: Double, below threshold: Float,
                          maxBlip: Double) -> [ClosedRange<Double>] {
        let first = max(0, Int((range.lowerBound / step).rounded(.down)))
        let last = max(first, Int((range.upperBound / step).rounded(.up)) - 1)
        var runs: [ClosedRange<Double>] = []
        var runStart: Double?
        for frame in first...last {
            let frameStart = max(range.lowerBound, Double(frame) * step)
            let frameEnd = min(range.upperBound, Double(frame + 1) * step)
            let quiet = frame >= energy.count || energy[frame] < threshold
            if quiet, runStart == nil { runStart = frameStart }
            if !quiet, let start = runStart {
                runs.append(start...frameStart)
                runStart = nil
            }
            if frame == last, let start = runStart { runs.append(start...frameEnd) }
        }
        var joined: [ClosedRange<Double>] = []
        for run in runs {
            if let previous = joined.last, run.lowerBound - previous.upperBound <= maxBlip + 0.001 {
                joined[joined.count - 1] = previous.lowerBound...run.upperBound
            } else {
                joined.append(run)
            }
        }
        return joined
    }

    // MARK: Cuts

    /// Sorted ranges with overlapping or touching ones joined.
    static func merged(_ ranges: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let previous = result.last, range.lowerBound <= previous.upperBound {
                result[result.count - 1] = previous.lowerBound...max(previous.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }
}
