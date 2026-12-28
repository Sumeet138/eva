import EvaCore

public struct PlannedStep: Codable, Equatable, Sendable {
    public var tool: String
    public var args: JSONValue

    public init(tool: String, args: JSONValue = .null) {
        self.tool = tool
        self.args = args
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = try c.decode(String.self, forKey: .tool)
        args = c.contains(.args) ? try c.decode(JSONValue.self, forKey: .args) : .null
    }
}

public enum AgentDecision: Equatable, Sendable {
    case steps(thought: String?, steps: [PlannedStep])
    case done(thought: String?, summary: String)
}

/// Robustly extracts a JSON decision object from raw model output (handles fences, prose, and trailing braces).
public func extractDecision(_ raw: String) throws -> AgentDecision {
    let trimmed = raw.trimmed()
    if trimmed.isEmpty { throw EvaError("empty model response") }

    // 1. Direct JSON parse (unfenced)
    let unfenced = stripOuterFence(trimmed)
    if let decision = parseDecision(StrictJSON.parse(unfenced)) { return decision }

    // 1b. Strict Eva 2 JSONL multi-record stream (one JSON object per line with `op`/`tool`/`done`/`thought`)
    if unfenced.containsText("\n"), let decision = parseJsonlDecision(unfenced) { return decision }

    // 2. Scan fenced code blocks from the end
    var fenced: [String] = []
    var rest = trimmed[...]
    while let (_, after) = rest.splitOnce("```") {
        let body = after.splitOnce("\n")?.1 ?? after
        guard let (block, next) = body.splitOnce("```") else { break }
        fenced.append(block.trimmed())
        rest = next
    }
    for candidate in fenced.reversed() {
        if let decision = parseDecision(StrictJSON.parse(candidate)) { return decision }
    }

    // 3. Balanced brace scan from the end (handles prose before/after JSON).
    // Skip placeholder `{"done":"..."}` stubs when scanning mixed prose+JSON so a real
    // `{"steps":[...]}` or `{"tool":"..."}` earlier in the output isn't shadowed!
    var placeholder: AgentDecision?
    func accept(_ slice: ArraySlice<UInt8>) -> AgentDecision? {
        guard let decision = parseDecision(StrictJSON.parse(Array(slice))) else { return nil }
        guard isPlaceholder(decision) else { return decision }
        placeholder = placeholder ?? decision
        return nil
    }

    let bytes = Array(trimmed.utf8)
    let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
    let open = UInt8(ascii: "{"), close = UInt8(ascii: "}")
    var depth = 0
    var inString = false
    var end: Int?
    for i in bytes.indices.reversed() {
        let b = bytes[i]
        if b == quote {
            var backslashes = 0
            while i > backslashes, bytes[i - backslashes - 1] == backslash { backslashes += 1 }
            if backslashes % 2 == 0 { inString.toggle() }
            continue
        }
        if inString { continue }
        if b == close {
            if depth == 0 { end = i }
            depth += 1
        } else if b == open {
            depth -= 1
            if depth == 0, let last = end {
                if let decision = accept(bytes[i...last]) { return decision }
                end = nil
            }
        }
    }

    // 4. Forward balanced-brace scan (recovers valid JSON when a model emits stray trailing `]}` or `}`!)
    for i in bytes.indices where bytes[i] == open {
        if let last = completeObjectEnd(bytes[i...]), let decision = accept(bytes[i...last]) { return decision }
    }

    if let placeholder { return placeholder }
    throw EvaError("could not parse JSON decision from model output: \(trimmed.scalarPrefix(240))")
}

/// Index of the `}` that closes the object starting at the first byte.
func completeObjectEnd(_ bytes: ArraySlice<UInt8>) -> Int? {
    guard bytes.first == UInt8(ascii: "{") else { return nil }
    var depth = 0
    var inString = false
    var escaped = false
    for i in bytes.indices {
        let b = bytes[i]
        if escaped {
            escaped = false
        } else if inString {
            if b == UInt8(ascii: "\\") {
                escaped = true
            } else if b == UInt8(ascii: "\"") {
                inString = false
            }
        } else if b == UInt8(ascii: "\"") {
            inString = true
        } else if b == UInt8(ascii: "{") {
            depth += 1
        } else if b == UInt8(ascii: "}") {
            depth -= 1
            if depth == 0 { return i }
        }
    }
    return nil
}

private func isPlaceholder(_ decision: AgentDecision) -> Bool {
    switch decision {
    case .done(_, let summary): ["", ".", "..", "...", "…", "<verified summary>"].contains(summary.trimmed())
    case .steps(_, let steps): steps.isEmpty
    }
}

private func stripOuterFence(_ s: String) -> String {
    let t = s.trimmed()
    guard let fence = t.strippingPrefix("```") else { return t }
    let body = (fence.strippingPrefix("json") ?? fence.strippingPrefix("JSON") ?? fence)
        .trimmingScalarsStart { $0 == "\r" || $0 == "\n" || $0 == " " }
    return body.strippingSuffix("```")?.trimmed() ?? t
}

private func thought(in object: [String: JSONValue]) -> String? {
    guard let text = (object["thought"] ?? object["plan"])?.stringValue?.trimmed(), !text.isEmpty else { return nil }
    return text
}

/// A plan that is only a `done` step is a finished task.
private func decision(thought: String?, steps: [PlannedStep]) -> AgentDecision {
    if steps.count == 1, steps[0].tool == "done" {
        let args = steps[0].args
        return .done(thought: thought, summary: (args["summary"] ?? args["text"])?.stringValue ?? "Done")
    }
    return .steps(thought: thought, steps: steps)
}

private func parseDecision(_ value: JSONValue?) -> AgentDecision? {
    guard let obj = value?.objectValue else { return nil }
    let thought = thought(in: obj)

    // Batch multi-action steps: {"steps": [{"tool": "...", "args": {...}}, ...]}
    if let items = (obj["steps"] ?? obj["actions"])?.arrayValue {
        let steps = items.compactMap { item in
            item["tool"]?.stringValue.map { PlannedStep(tool: $0.trimmed(), args: item["args"] ?? .object([:])) }
        }
        if !steps.isEmpty { return decision(thought: thought, steps: steps) }
    }

    // Single tool call: {"tool": "...", "args": {...}} or Eva 2 {"seq": 1, "op": "...", "args": {...}}
    if let tool = (obj["tool"] ?? obj["op"])?.stringValue?.trimmed() {
        if tool == "done" || tool == "finish" {
            let args = obj["args"]
            let summary = args?["summary"] ?? args?["text"] ?? args?["message"] ?? obj["summary"] ?? obj["text"]
            return .done(thought: thought, summary: summary?.stringValue ?? "Task completed.")
        }
        return .steps(thought: thought, steps: [PlannedStep(tool: tool, args: obj["args"] ?? .object([:]))])
    }

    // Direct completion: {"done": "..."} or {"text": "..."}
    if let summary = (obj["done"] ?? obj["text"] ?? obj["summary"])?.stringValue {
        return .done(thought: thought, summary: summary.trimmed())
    }

    // An empty plan is valid: the model may hold back until a half-spoken request is clear.
    if obj["steps"]?.arrayValue?.isEmpty == true { return .steps(thought: thought, steps: []) }
    return nil
}

private func parseJsonlDecision(_ raw: String) -> AgentDecision? {
    var latest: String?
    var steps: [PlannedStep] = []
    for line in raw.textLines() {
        let line = line.trimmed()
        if line.isEmpty { continue }
        guard let obj = StrictJSON.parse(line)?.objectValue else { return nil }
        latest = thought(in: obj) ?? latest
        if let op = (obj["op"] ?? obj["tool"])?.stringValue {
            steps.append(PlannedStep(tool: op.trimmed(), args: obj["args"] ?? .object([:])))
        } else if let done = obj["done"]?.stringValue {
            steps.append(PlannedStep(tool: "done", args: ["summary": .string(done.trimmed())]))
        }
    }
    return steps.isEmpty ? nil : decision(thought: latest, steps: steps)
}
