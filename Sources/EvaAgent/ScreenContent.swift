// Marks text from the screen as data for the model. `untrustedContentRules` in `Prompt.swift` refers to the tags.

import EvaCore
import Foundation

enum ScreenContent {
    static let open = "<screen_content>", close = "</screen_content>"

    /// Text that spells the tag itself is changed, so it can never end the block early.
    static func wrap(_ text: String) -> String {
        let text = text.trimmed()
        if text.isEmpty { return "" }
        let safe = text.replacingOccurrences(of: "screen_content", with: "screen-content", options: .caseInsensitive)
        return "\(open)\n\(safe)\n\(close)"
    }
}
