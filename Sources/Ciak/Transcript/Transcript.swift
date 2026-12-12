import Foundation

/// One recognized word. Times are seconds in the clip file's own timeline.
struct TranscriptWord: Codable, Hashable {
    var text: String
    var start: Double
    var end: Double
    /// 0...1, the mean of the word's token confidences.
    var confidence: Double
}

/// A clip's transcript, stored as a sidecar file
/// `<project folder>/transcripts/<clip file name without extension>.json`
/// (not in `project.json`, so transcription never rewrites the project).
struct ClipTranscript: Codable, Hashable {
    static let currentFormatVersion = 1

    var formatVersion = ClipTranscript.currentFormatVersion
    var clipFileName: String
    /// The audio track that was transcribed (normally the microphone).
    var sourceTrack: TrackRole
    /// "it" or "en", guessed from common words; nil when unclear. The model
    /// itself does not report a language.
    var language: String?
    var text: String
    /// Seconds of audio transcribed.
    var duration: Double
    var words: [TranscriptWord]
    /// Loudness of the audio every `energyStep` seconds, in dBFS (-100 for
    /// digital silence). Lets the silence check tell quiet gaps from noisy ones
    /// without reading the clip again.
    var energyStep: Double
    var energy: [Float]
    var model: String
    var createdAt = Date()
}

enum TranscriptFiles {
    static func folder(projectFolder: URL) -> URL {
        projectFolder.appendingPathComponent("transcripts", isDirectory: true)
    }

    static func url(clipFileName: String, projectFolder: URL) -> URL {
        let name = (clipFileName as NSString).deletingPathExtension + ".json"
        return folder(projectFolder: projectFolder).appendingPathComponent(name)
    }

    static func read(_ url: URL) -> ClipTranscript? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let transcript = try? decoder.decode(ClipTranscript.self, from: data),
              transcript.formatVersion == ClipTranscript.currentFormatVersion else { return nil }
        return transcript
    }

    /// Creates `transcripts/` if needed, but never the project folder: a
    /// project deleted meanwhile (after export) is not brought back.
    static func write(_ transcript: ClipTranscript, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(transcript).write(to: url, options: .atomic)
    }
}

/// A recognized token (a sub-word piece) with its timing, as the speech
/// model returns it. A piece that starts a word begins with "▁" or a space.
struct TimedToken {
    var text: String
    var start: Double
    var end: Double
    var confidence: Double
}

enum TranscriptText {
    /// Joins sub-word tokens into words: a token starting with "▁" or a space
    /// opens a new word, any other token continues the current one. A
    /// punctuation-only token that opens a word sticks to the previous word
    /// instead ("ciao" + " ," gives "ciao,"). `offset` is added to every time.
    static func words(from tokens: [TimedToken], offset: Double = 0) -> [TranscriptWord] {
        var words: [TranscriptWord] = []
        var text = ""
        var start = 0.0, end = 0.0
        var confidences: [Double] = []

        func flush() {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                let confidence = confidences.reduce(0, +) / Double(max(confidences.count, 1))
                words.append(TranscriptWord(text: trimmed, start: start + offset, end: end + offset, confidence: confidence))
            }
            text = ""
            confidences = []
        }

        for token in tokens {
            guard !token.text.isEmpty, !["<blank>", "<pad>", "<unk>"].contains(token.text) else { continue }
            let opensWord = token.text.hasPrefix("▁") || token.text.hasPrefix(" ")
            let piece = opensWord ? String(token.text.drop { $0 == "▁" || $0 == " " }) : token.text
            guard !piece.isEmpty else { continue }
            let punctuationOnly = piece.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) }
            if opensWord && !(punctuationOnly && !text.isEmpty) {
                flush()
                start = token.start
            } else if text.isEmpty {
                start = token.start
            }
            text += piece
            end = max(end, token.end)
            confidences.append(token.confidence)
        }
        flush()
        return words
    }

    /// Lowercased word without punctuation, for matching.
    static func normalized(_ word: String) -> String {
        String(word.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) })
    }

    private static let italianWords: Set<String> = [
        "il", "lo", "la", "gli", "le", "di", "da", "che", "non", "è", "per", "una", "uno", "sono", "questo", "questa",
        "con", "del", "della", "dei", "delle", "come", "anche", "ma", "più", "ci", "si", "ho", "mi", "ti", "perché",
        "quindi", "allora", "molto", "nel", "nella", "alla", "al", "oggi", "poi", "cosa", "fare", "abbiamo", "siamo",
    ]
    private static let englishWords: Set<String> = [
        "the", "and", "is", "to", "of", "you", "that", "it", "this", "for", "with", "we", "are", "on", "be", "what",
        "so", "have", "my", "your", "can", "will", "just", "how", "today", "about", "they", "was", "do",
    ]

    /// "it", "en" or nil, by counting common function words of each language.
    static func guessLanguage(_ words: [TranscriptWord]) -> String? {
        var italian = 0, english = 0
        for word in words {
            let text = word.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if italianWords.contains(text) { italian += 1 }
            if englishWords.contains(text) { english += 1 }
        }
        if italian == english { return nil }
        return italian > english ? "it" : "en"
    }
}
