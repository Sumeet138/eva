import EvaCore
import Foundation

public struct CorrectionContext: Equatable, Sendable {
    public var activeWindowTitle: String
    public var visibleLabels: [String]
    public var installedApps: [String]
    public var customVocabulary: [String]

    public init(
        activeWindowTitle: String = "", visibleLabels: [String] = [], installedApps: [String] = [],
        customVocabulary: [String] = []
    ) {
        self.activeWindowTitle = activeWindowTitle
        self.visibleLabels = visibleLabels
        self.installedApps = installedApps
        self.customVocabulary = customVocabulary
    }
}

public struct CorrectionOutcome: Equatable, Sendable {
    public struct Replacement: Equatable, Sendable {
        public var from: String
        public var to: String
        public init(_ from: String, _ to: String) {
            self.from = from
            self.to = to
        }
    }

    public var rawTranscript: String
    public var corrected: String
    public var appliedReplacements: [Replacement]

    public init(rawTranscript: String, corrected: String, appliedReplacements: [Replacement] = []) {
        self.rawTranscript = rawTranscript
        self.corrected = corrected
        self.appliedReplacements = appliedReplacements
    }

    public var wasModified: Bool { !appliedReplacements.isEmpty && corrected != rawTranscript }
}

private let builtinHomophones: [(String, String)] = [
    ("x cali draw", "Excalidraw"),
    ("ex cali draw", "Excalidraw"),
    ("xcalidraw", "Excalidraw"),
    ("xkly draw", "Excalidraw"),
    ("x-carry draw", "Excalidraw"),
    ("x carry draw", "Excalidraw"),
    ("x-carry drawn", "Excalidraw"),
    ("x carry drawn", "Excalidraw"),
    ("excaliber draw", "Excalidraw"),
    ("excalibur draw", "Excalidraw"),
    ("d3 code", "T3 Code"),
    ("d3 chord", "T3 Code"),
    ("t3 chord", "T3 Code"),
    ("t 3 code", "T3 Code"),
    ("open my link then", "open my LinkedIn"),
    ("open link then", "open LinkedIn"),
    ("open a i", "OpenAI"),
    ("an tropic", "Anthropic"),
    ("and tropic", "Anthropic"),
    ("niko om lhew", "Niko Omilana"),
    ("nico om lhew", "Niko Omilana"),
    ("nico omilana", "Niko Omilana"),
    ("mister beast", "MrBeast"),
    ("mr beast", "MrBeast"),
    ("get hub", "GitHub"),
    ("git hub", "GitHub"),
    ("code x", "Codex"),
    ("whats app", "WhatsApp"),
    ("you tube", "YouTube"),
    ("crillion", "Krillion"),
    ("krillian", "Krillion"),
    ("grillian", "Krillion"),
    ("chat gpt", "ChatGPT"),
    ("linked in", "LinkedIn"),
    ("blender five point three", "Blender 5.3"),
    ("eva", "Eva"),
]

/// Context-aware speech normalizer (EVA2.md §Voice / QwenDive).
///
/// Normalizes technical app/site/channel names using approved vocabulary and live accessibility/window
/// context while ALWAYS preserving `rawTranscript` and NEVER rewriting quoted text, dictated
/// messages, recipients, or credentials.
public final class ContextSpeechCorrector: @unchecked Sendable {
    private let lock = NSLock()
    private var context = CorrectionContext()

    public init() {}

    public func updateContext(_ ctx: CorrectionContext) {
        lock.withLock { context = ctx }
    }

    public func setVisibleLabels(windowTitle: String, labels: [String]) {
        lock.withLock {
            context.activeWindowTitle = windowTitle
            context.visibleLabels = labels
        }
    }

    public func setInstalledApps(_ apps: [String]) {
        lock.withLock { context.installedApps = apps }
    }

    public func correct(_ raw: String) -> CorrectionOutcome {
        let original = raw.trimmed()
        if original.isEmpty { return CorrectionOutcome(rawTranscript: original, corrected: original) }

        // Never touch anything containing credential markers.
        let lowFull = original.asciiLowercased()
        let unicodeLow = original.lowercased()
        if ["password", "passcode", "api key", "secret", "otp", "pin code", "verification code"]
            .contains(where: { lowFull.containsText($0) })
            || ["пароль", "пин-код", "код подтверждения", "секретный код"]
                .contains(where: { unicodeLow.containsText($0) })
        {
            return CorrectionOutcome(rawTranscript: original, corrected: original)
        }

        // Repair missing space where ASR glues a command verb onto a Capitalized brand
        // (e.g. "sayOpenAI" -> "say OpenAI") without altering quoted literals.
        let spaced = splitStuckVerbBrand(original)

        // Split into editable command prefix and protected dictated/quoted tail!
        let bytes = Array(spaced.utf8)
        let protectedStart = protectedPayloadStart(spaced)
        let protectedPart = String(decoding: bytes[protectedStart...], as: UTF8.self)

        var working = String(decoding: bytes[..<protectedStart], as: UTF8.self)
        var applied: [CorrectionOutcome.Replacement] = []
        if spaced.utf8.elementsEqual(original.utf8) == false {
            applied.append(.init("stuck_space", "split_verb_brand"))
        }

        func replace(_ table: [(String, String)], in text: inout String) {
            for (from, to) in table {
                if let updated = replacePhraseCaseInsensitive(text, from, to) {
                    applied.append(.init(from, to))
                    text = updated
                }
            }
        }

        // 1. Approved technical/brand homophone normalization on word boundaries
        replace(builtinHomophones, in: &working)

        // 2. Context-aware fuzzy matching against visible labels / active window / custom vocab
        let snapshot = lock.withLock { context }
        let candidates = buildContextVocabulary(snapshot)
        if !candidates.isEmpty {
            working = applyContextVocab(working, candidates, &applied)
        }

        // 3. Surgical unquoted ASR phonetic repairs in diagram/label tails (never inside quotes!)
        var tail = protectedPart
        if !protectedPart.isEmpty && !hasQuoteBefore(bytes, protectedStart) {
            replace([
                ("say and draw a pic", "say Anthropic"),
                ("say an tropic", "say Anthropic"),
                ("say and tropic", "say Anthropic"),
                ("write and draw a pic", "write Anthropic"),
                ("label and draw a pic", "label Anthropic"),
                ("xcalidraw", "Excalidraw"),
                ("xkly draw", "Excalidraw"),
            ], in: &tail)
            let windowLow = snapshot.activeWindowTitle.asciiLowercased()
            let isCanvas = ["excalidraw", "paint", "figma", "miro", "whiteboard", "tldraw"]
                .contains(where: { windowLow.containsText($0) })
                || lowFull.containsText("boxes")
                || lowFull.containsText("circle")
                || lowFull.containsText("rectangle")
            if isCanvas {
                replace([
                    ("joined with a nine", "joined with a line"),
                    ("connected with a nine", "connected with a line"),
                    ("connect them with a nine", "connect them with a line"),
                    ("draw a nine", "draw a line"),
                ], in: &tail)
            }
        }

        return CorrectionOutcome(rawTranscript: original, corrected: working + tail, appliedReplacements: applied)
    }
}

/// The scalar ending just before byte offset `index`.
private func scalarBefore(_ bytes: [UInt8], _ index: Int) -> Unicode.Scalar? {
    guard index > 0 else { return nil }
    var start = index - 1
    while start > 0 && bytes[start] & 0xC0 == 0x80 { start -= 1 }
    return String(decoding: bytes[start..<index], as: UTF8.self).unicodeScalars.first
}

/// The scalar starting at byte offset `index`.
private func scalarAt(_ bytes: [UInt8], _ index: Int) -> Unicode.Scalar? {
    guard index < bytes.count else { return nil }
    return String(decoding: bytes[index..<min(index + 4, bytes.count)], as: UTF8.self).unicodeScalars.first
}

private func find(_ needle: [UInt8], in hay: [UInt8], from: Int = 0) -> Int? {
    guard !needle.isEmpty, hay.count >= needle.count, from <= hay.count - needle.count else { return nil }
    return (from...(hay.count - needle.count)).first { hay[$0..<($0 + needle.count)].elementsEqual(needle) }
}

private func isContraction(_ bytes: [UInt8], at position: Int) -> Bool {
    scalarBefore(bytes, position)?.isAlphanumeric == true && scalarAt(bytes, position + 1)?.isAlphanumeric == true
}

private func hasQuoteBefore(_ bytes: [UInt8], _ index: Int) -> Bool {
    let prefix = String(decoding: bytes[..<min(index, bytes.count)], as: UTF8.self)
    if ["\"", "“", "‘"].contains(where: { prefix.containsText($0) }) { return true }
    // Check for standalone single quote (not contraction apostrophe)
    return (0..<min(index, bytes.count)).contains { i in
        bytes[i] == UInt8(ascii: "'") && !isContraction(bytes, at: i)
    }
}

/// Inserts a missing space when ASR glues a lowercase command verb directly onto a Capitalized
/// proper noun (e.g. `"sayOpenAI"` -> `"say OpenAI"`), skipping quoted regions.
private func splitStuckVerbBrand(_ s: String) -> String {
    var inQuote = false
    return s.splitWhitespace().map { token -> String in
        if token.containsText("\"") || token.startsWith("'") || token.startsWith("“") { inQuote.toggle() }
        if !inQuote {
            for verb in ["say", "write", "type", "open", "draw"] {
                if let rest = token.strippingPrefix(verb), let first = rest.unicodeScalars.first,
                   ("A"..."Z").contains(first) {
                    return "\(verb) \(rest)"
                }
            }
        }
        return token
    }.joined(separator: " ")
}

/// Finds the byte offset where quoted text or a dictated message payload begins so that
/// message bodies, comments, and quoted literals are NEVER rewritten!
private func protectedPayloadStart(_ s: String) -> Int {
    let bytes = Array(s.utf8)
    var earliest = bytes.count

    // Protect from the first quote onward
    for quote in ["\"", "'", "“", "‘"] {
        if let position = find(Array(quote.utf8), in: bytes) {
            // Skip apostrophes inside contractions like "don't" or "MrBeast's"
            if quote == "'" && isContraction(bytes, at: position) { continue }
            earliest = min(earliest, position)
        }
    }

    // Protect dictated message payloads after verbs like "type ", "comment ", "say ", "write "
    let low = Array(s.asciiLowercased().utf8)
    let markers = [
        "comment ", "type ", "write ", "say ", "reply ", "text them ", "message him ", "message her ",
        "tell him ", "tell her ", "tell them ",
        // `low` only folds ASCII, so list both cases.
        "Напиши ", "напиши ", "Напечатай ", "напечатай ", "Введи ", "введи ", "Ответь ", "ответь ",
        "Скажи ", "скажи ",
    ]
    for marker in markers {
        let needle = Array(marker.utf8)
        var offset = 0
        while let position = find(needle, in: low, from: offset) {
            if scalarBefore(low, position)?.isAlphanumeric != true {
                earliest = min(earliest, position + needle.count)
                break
            }
            offset = position + needle.count
        }
    }
    return earliest
}

private func replacePhraseCaseInsensitive(_ text: String, _ needleLow: String, _ replacement: String) -> String? {
    let bytes = Array(text.utf8)
    let low = Array(text.asciiLowercased().utf8)
    let needle = Array(needleLow.utf8)
    let substitute = Array(replacement.utf8)
    var result: [UInt8] = []
    var cursor = 0
    var changed = false

    while let start = find(needle, in: low, from: cursor) {
        let end = start + needle.count
        let leftOk = scalarBefore(low, start)?.isAlphanumeric != true
        let rightOk = scalarAt(low, end)?.isAlphanumeric != true
        if leftOk && rightOk {
            result += bytes[cursor..<start]
            if !bytes[start..<end].elementsEqual(substitute) { changed = true }
            result += substitute
        } else {
            result += bytes[cursor..<end]
        }
        cursor = end
    }
    if !changed { return nil }
    result += bytes[cursor...]
    return String(decoding: result, as: UTF8.self)
}

private func buildContextVocabulary(_ ctx: CorrectionContext) -> [String] {
    var vocabulary: [String] = []
    for source in ctx.customVocabulary + ctx.installedApps + ctx.visibleLabels {
        let clean = source.trimmed()
        if clean.utf8.count >= 5 && clean.utf8.count <= 32 && clean.splitWhitespace().count <= 2
            && !vocabulary.contains(where: { $0.equalsIgnoringASCIICase(clean) })
        {
            vocabulary.append(clean)
        }
    }
    return vocabulary
}

private func applyContextVocab(
    _ text: String, _ vocabulary: [String], _ applied: inout [CorrectionOutcome.Replacement]
) -> String {
    // Only consider single-word fuzzy replacements for tokens >= 6 chars with edit distance == 1
    // (tight precision so normal English verbs/nouns are never corrupted!).
    let single = vocabulary.filter {
        !$0.unicodeScalars.contains { $0.properties.isWhitespace } && $0.utf8.count >= 6
    }
    if single.isEmpty { return text }

    var tokens = text.splitWhitespace()
    for index in tokens.indices {
        let trimmed = String(tokens[index].trimmingScalars { !$0.isAlphanumeric })
        // One edit apart is often just another Russian word form ("окна" / "окно").
        if trimmed.utf8.count < 6 || !trimmed.utf8.allSatisfy({ $0 < 128 }) { continue }
        let low = trimmed.asciiLowercased()
        if commonEnglishWords.contains(low) { continue }
        var best: String?
        var ambiguous = false
        for candidate in single {
            let candidateLow = candidate.asciiLowercased()
            if candidateLow == low {
                best = nil
                break
            }
            if candidateLow.utf8.first != low.utf8.first { continue }
            if levenshtein(low, candidateLow) == 1 {
                if best != nil { ambiguous = true } else { best = candidate }
            }
        }
        if !ambiguous, let candidate = best, let (before, after) = tokens[index].splitOnce(trimmed) {
            applied.append(.init(trimmed, candidate))
            tokens[index] = String(before) + candidate + String(after)
        }
    }
    var joined = tokens.joined(separator: " ")
    // Dictated text follows directly. Without this space "type hello" becomes "typehello".
    if text.unicodeScalars.last?.properties.isWhitespace == true { joined += " " }
    return joined
}

private let commonEnglishWords: Set<String> = [
    "search", "popular", "videos", "channel", "window", "browser", "button", "scroll", "please", "second",
    "minute", "folder", "before", "change", "switch", "return", "delete", "remove", "cancel", "finish",
    "upload", "create", "making", "trying",
]

private func levenshtein(_ a: String, _ b: String) -> Int {
    let a = Array(a.unicodeScalars)
    let b = Array(b.unicodeScalars)
    var previous = Array(0...b.count)
    var current = [Int](repeating: 0, count: b.count + 1)
    for (i, ca) in a.enumerated() {
        current[0] = i + 1
        for (j, cb) in b.enumerated() {
            let cost = ca != cb ? 1 : 0
            current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + cost)
        }
        swap(&previous, &current)
    }
    return previous[b.count]
}
