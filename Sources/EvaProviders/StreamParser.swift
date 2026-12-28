import EvaCore

public let maxStreamRecordBytes = 64 * 1024

public struct StreamedAction: Equatable, Sendable {
    public var seq: UInt64
    public var step: PlannedStep
    /// True if executing this action changes active window/URL/tab and invalidates prior UIA element IDs.
    public var invalidatesElements: Bool
    /// True if this action sends, posts, deletes, or purchases (must pass authorization gate & never auto-retry).
    public var isConsequential: Bool

    public init(seq: UInt64, step: PlannedStep, invalidatesElements: Bool, isConsequential: Bool) {
        self.seq = seq
        self.step = step
        self.invalidatesElements = invalidatesElements
        self.isConsequential = isConsequential
    }
}

public enum StreamParseEvent: Equatable, Sendable {
    case thought(String)
    case action(StreamedAction)
    case done(seq: UInt64, summary: String)
    case rejected(reason: String)
}

/// Strict incremental streaming action parser supporting BOTH:
/// 1. Strict NDJSON lines (`{"seq":1,"op":"open_url","url":"..."}` / `{"seq":1,"tool":"...","args":{...}}`)
/// 2. Incremental objects streamed inside `{"thought":"...","steps":[{...},{...}]}`
///
/// Enforces bounded buffer size, tool allowlist, required-arg validation, monotonic sequence
/// numbers, and rejects conflicting sequences or trailing prose after a terminal action.
public struct StreamingActionParser: Sendable {
    private enum Mode { case undecided, jsonLines, envelopeSteps, fenced }

    private var buffer = ""
    private var mode = Mode.undecided
    /// Bytes of `buffer` that are done.
    private var scanPos = 0
    private var inStepsArray = false
    public private(set) var lastSeq: UInt64 = 0
    private var nextImplicitSeq: UInt64 = 1
    private var terminalSeen = false
    private var thoughtEmitted = false
    public private(set) var hasFailed = false

    public init() {}

    /// Feeds the next streamed text chunk and immediately returns any complete, validated events.
    public mutating func pushChunk(_ chunk: String) -> [StreamParseEvent] {
        if hasFailed || chunk.isEmpty { return [] }
        if terminalSeen {
            if ["", "}", "]}", "```"].contains(chunk.trimmed()) { return [] }
            hasFailed = true
            return [.rejected(reason: "unexpected trailing prose after terminal action")]
        }
        if buffer.utf8.count + chunk.utf8.count > maxStreamRecordBytes * 4 {
            hasFailed = true
            return [.rejected(reason: "stream buffer exceeded safety size limit")]
        }
        buffer += chunk
        return drainAvailable(eof: false)
    }

    /// Flushes any final buffered line/object when the provider stream finishes cleanly.
    public mutating func finish() -> [StreamParseEvent] {
        hasFailed ? [] : drainAvailable(eof: true)
    }

    private var rest: Substring { buffer[buffer.utf8.index(buffer.startIndex, offsetBy: scanPos)...] }

    private mutating func fail(_ reason: String, _ out: inout [StreamParseEvent]) {
        hasFailed = true
        out.append(.rejected(reason: reason))
    }

    private mutating func drainAvailable(eof: Bool) -> [StreamParseEvent] {
        var out: [StreamParseEvent] = []
        detectMode()

        if mode == .fenced {
            // Strip leading ```json\n fence once complete, then re-detect
            guard let (fence, _) = rest.splitOnce("\n") else { return out }
            scanPos += fence.utf8.count + 1
            mode = .undecided
            detectMode()
        }

        switch mode {
        case .jsonLines: drainJsonLines(eof: eof, &out)
        case .envelopeSteps: drainEnvelopeSteps(&out)
        case .undecided, .fenced: break
        }
        return out
    }

    private mutating func detectMode() {
        guard mode == .undecided else { return }
        let rest = rest
        let trimmed = rest.trimmedStart()
        scanPos += rest.utf8.count - trimmed.utf8.count
        if trimmed.isEmpty { return }
        if trimmed.startsWith("```") {
            mode = .fenced
            return
        }
        if !trimmed.startsWith("{") {
            // Non-JSON leading prose — reject streaming mode so caller falls back safely to buffered parser
            hasFailed = true
            return
        }
        // Inspect enough of the first object to distinguish envelope `{"thought":...,"steps":[`
        // from NDJSON `{"seq":1,"op":...}` / `{"tool":...}`.
        if trimmed.containsText("\"steps\"") || trimmed.containsText("\"actions\"") {
            mode = .envelopeSteps
        } else if ["\"op\"", "\"seq\"", "\"tool\"", "\"done\""].contains(where: { trimmed.containsText($0) }) {
            // If `"thought"` appears before `"steps"` we may not have seen `"steps"` yet unless
            // a newline or closing `}` already arrived!
            if trimmed.containsText("\"thought\""), !trimmed.containsText("\n"), objectLength(trimmed) == nil {
                return
            }
            mode = .jsonLines
        }
    }

    private mutating func drainJsonLines(eof: Bool, _ out: inout [StreamParseEvent]) {
        while true {
            skip { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
            let rest = rest
            if rest.isEmpty { break }
            if rest.startsWith("```") {
                scanPos = buffer.utf8.count
                break
            }
            if let (raw, _) = rest.splitOnce("\n") {
                let line = raw.trimmed()
                scanPos += raw.utf8.count + 1
                if line.isEmpty || line == "```" { continue }
                if line.utf8.count > maxStreamRecordBytes {
                    fail("JSONL line exceeded max record size", &out)
                    break
                }
                parseRecord(line, &out)
                if hasFailed || terminalSeen { break }
            } else if eof {
                scanPos = buffer.utf8.count
                let line = rest.trimmed()
                if !line.isEmpty, line != "```" { parseRecord(line, &out) }
                break
            } else {
                // Check if a complete single-line JSON object is already closed without newline
                guard let length = objectLength(rest) else { break }
                let end = rest.utf8.index(rest.startIndex, offsetBy: length)
                let trailing = rest[end...].trimmed()
                if !trailing.isEmpty, !trailing.startsWith("{"), !trailing.startsWith("```") {
                    fail("unexpected trailing prose after JSON action", &out)
                    break
                }
                if length > maxStreamRecordBytes {
                    fail("JSON action exceeded max record size", &out)
                    break
                }
                scanPos += length
                parseRecord(String(rest[..<end]), &out)
                if hasFailed || terminalSeen { break }
            }
        }
    }

    private mutating func drainEnvelopeSteps(_ out: inout [StreamParseEvent]) {
        // Emit public thought once complete before steps begin
        if !thoughtEmitted, let thought = extractThoughtField(buffer) {
            thoughtEmitted = true
            out.append(.thought(thought))
        }

        if !inStepsArray {
            let rest = rest
            guard let (_, after) = rest.splitOnce("\"steps\"") ?? rest.splitOnce("\"actions\"") else { return }
            guard let (gap, _) = after.splitOnce("[") else { return }
            scanPos += rest.utf8.count - after.utf8.count + gap.utf8.count + 1
            inStepsArray = true
        }

        while true {
            skip { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" || $0 == "," }
            let rest = rest
            if rest.isEmpty { break }
            if rest.startsWith("]") {
                scanPos += 1
                break
            }
            if !rest.startsWith("{") {
                fail("malformed step item in steps array", &out)
                break
            }
            // Incomplete step still streaming; buffer until its closing '}' arrives!
            guard let length = objectLength(rest) else { break }
            if length > maxStreamRecordBytes {
                fail("streamed step exceeded max record size", &out)
                break
            }
            scanPos += length
            parseRecord(String(rest[..<rest.utf8.index(rest.startIndex, offsetBy: length)]), &out)
            if hasFailed || terminalSeen { break }
        }
    }

    private mutating func skip(_ drop: (Unicode.Scalar) -> Bool) {
        let rest = rest
        scanPos += rest.utf8.count - rest.trimmingScalarsStart(where: drop).utf8.count
    }

    private mutating func parseRecord(_ raw: String, _ out: inout [StreamParseEvent]) {
        guard let value = StrictJSON.parse(raw) else {
            return fail("invalid JSON record: \(raw.scalarPrefix(120))", &out)
        }
        guard let obj = value.objectValue else { return fail("streamed action must be a JSON object", &out) }

        // Optional thought/plan-only JSONL header record (e.g. `{"thought":"..."}`)
        if let thought = (obj["thought"] ?? obj["plan"])?.stringValue?.trimmed(), !thought.isEmpty {
            out.append(.thought(thought))
            if !obj.keys.contains(where: { $0 == "op" || $0 == "tool" || $0 == "done" }) { return }
        }

        // Validate optional explicit `seq` strictly increases
        let seq: UInt64
        if let explicit = obj["seq"] {
            guard let s = explicit.uintValue else { return fail("seq must be a positive integer", &out) }
            if s == 0 || s <= lastSeq {
                return fail("conflicting or non-monotonic sequence number \(s) (last \(lastSeq))", &out)
            }
            nextImplicitSeq = s &+ 1
            seq = s
        } else {
            seq = nextImplicitSeq
            nextImplicitSeq &+= 1
        }

        // Direct done object: {"done":"..."}
        if let summary = obj["done"]?.stringValue {
            lastSeq = seq
            terminalSeen = true
            out.append(.done(seq: seq, summary: summary.trimmed()))
            return
        }

        // Extract tool/op + args
        var tool: String
        var args: JSONValue
        if let name = obj["tool"]?.stringValue {
            tool = name.trimmed()
            args = obj["args"] ?? .object([:])
        } else if let op = obj["op"]?.stringValue {
            tool = op.trimmed()
            args = obj["args"] ?? .object(obj.filter { !["op", "seq", "thought"].contains($0.key) })
        } else {
            return fail("record missing 'op' or 'tool' field", &out)
        }

        (tool, args) = normalizeOp(tool, args)
        if tool == "done" || tool == "finish" {
            let summary = (args["summary"] ?? args["text"])?.stringValue ?? "Done"
            lastSeq = seq
            terminalSeen = true
            out.append(.done(seq: seq, summary: summary.trimmed()))
            return
        }

        do {
            try validateToolSchema(tool, args)
        } catch {
            return fail(errorText(error), &out)
        }

        lastSeq = seq
        out.append(.action(StreamedAction(
            seq: seq,
            step: PlannedStep(tool: tool, args: args),
            invalidatesElements: isNavigationTool(tool),
            isConsequential: isConsequentialStep(tool, args)
        )))
    }
}

/// Byte length of the complete JSON object at the start of `s`.
private func objectLength(_ s: Substring) -> Int? {
    completeObjectEnd(Array(s.utf8)[...]).map { $0 + 1 }
}

private func extractThoughtField(_ raw: String) -> String? {
    guard let (_, after) = raw.splitOnce("\"thought\""),
          let value = after.trimmedStart().strippingPrefix(":"),
          let thought = StrictJSON.leadingString(value.trimmedStart())?.trimmed(), !thought.isEmpty
    else { return nil }
    return thought.scalarPrefix(240)
}

private func normalizeOp(_ tool: String, _ args: JSONValue) -> (String, JSONValue) {
    guard tool == "wait_for" else { return (tool, args) }
    guard case .object(var obj) = args else { return ("wait", args) }
    if let ms = obj.removeValue(forKey: "timeout_ms"), !obj.keys.contains("ms") {
        obj.updateValue(ms, forKey: "ms")
    }
    if !obj.keys.contains("wait_for"), let name = obj["name"] {
        obj.updateValue(name, forKey: "wait_for")
    }
    return ("wait", .object(obj))
}

private let allowedTools: Set<String> = [
    "open_url", "switch_tab", "open_app", "list_apps", "open_path", "list_files", "read_file", "list_windows",
    "window_control", "focus_window", "click", "type_text", "toggle", "select", "expand", "hotkey", "escape",
    "scroll", "drag", "drag_drop", "hold_key", "relative_move", "clipboard_copy_files", "clipboard_read",
    "clipboard_write", "draw_strokes", "snippet", "screenshot", "annotate_screen", "highlight",
    "clear_annotations", "wait", "watch_dom", "inspect", "memory_save", "memory_search", "memory_read",
]

public func isAllowedTool(_ tool: String) -> Bool { allowedTools.contains(tool) }

/// Throws an `EvaError` with the reason when the call is not allowed or lacks a required argument.
public func validateToolSchema(_ tool: String, _ args: JSONValue) throws {
    guard isAllowedTool(tool) else { throw EvaError("unexpected or disallowed operation '\(tool)'") }
    guard args.objectValue != nil else { throw EvaError("tool '\(tool)' args must be a JSON object") }
    func require(_ value: JSONValue?, _ name: String) throws {
        if (value?.stringValue ?? "").isBlank { throw EvaError("\(tool) requires non-empty '\(name)'") }
    }
    switch tool {
    case "open_url": try require(args["url"], "url")
    case "open_app": try require(args["app"], "app")
    case "switch_tab": try require(args["target"] ?? args["query"] ?? args["title"] ?? args["tab"], "target")
    case "hotkey": try require(args["keys"] ?? args["combo"], "keys")
    case "hold_key": try require(args["key"], "key")
    case "type_text":
        if args["text"]?.stringValue == nil { throw EvaError("type_text requires string 'text'") }
    default: break
    }
}

public func isNavigationTool(_ tool: String) -> Bool {
    ["open_url", "switch_tab", "open_app", "open_path", "window_control", "focus_window"].contains(tool)
}

/// Identifies actions that transmit, publish, purchase, or permanently delete so the ExecutionGate
/// requires explicit authorization and NEVER auto-retries them!
public func isConsequentialStep(_ tool: String, _ args: JSONValue) -> Bool {
    func text(_ key: String) -> String { (args[key]?.stringValue ?? "").asciiLowercased() }
    switch tool {
    case "click":
        let name = text("name").trimmed()
        return [
            "send", "post", "publish", "comment", "submit order", "buy now", "place order", "pay", "delete",
            "delete permanently", "remove",
        ].contains(name) || name.startsWith("send ") || name.startsWith("delete ") || name.startsWith("buy ")
    case "type_text":
        // Pressing Enter inside a message/comment composer transmits immediately
        let name = text("name")
        return args["press_enter"]?.boolValue == true
            && (name.containsText("message") || name.containsText("comment") || name.containsText("reply"))
    case "hotkey":
        return ["ctrl+enter", "shift+delete", "cmd+enter", "cmd+return", "command+enter", "cmd+option+delete"]
            .contains(text("keys"))
    default:
        return false
    }
}
