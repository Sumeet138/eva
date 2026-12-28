// Eva Lens agent resolver (EVA2.md §Eva Lens / QwenDive).
//
// Resolves underlying UIA controls under a user's Point/Circle/Box/Arrow/MultiSelect gesture,
// captures a tight overlay-free crop ONLY when UIA lacks context, and formats structured
// ShowMe / AssistMe / DoIt prompt context (a gesture alone never grants authorization).

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

public struct ResolvedLensContext: Sendable {
    public var selection: LensSelection
    public var sourceNodes: [UiNode]
    public var destNodes: [UiNode]
    public var cropImage: ChatImage?
    public var promptBlock: String

    public init(
        selection: LensSelection, sourceNodes: [UiNode], destNodes: [UiNode], cropImage: ChatImage?,
        promptBlock: String
    ) {
        self.selection = selection
        self.sourceNodes = sourceNodes
        self.destNodes = destNodes
        self.cropImage = cropImage
        self.promptBlock = promptBlock
    }
}

/// Resolves a live `LensSelection` against UIA (and a tight crop fallback if UIA is sparse).
public func resolveLensSelection(_ uia: UiaEngine, _ selection: LensSelection) async -> ResolvedLensContext {
    let source: [UiNode]
    var dest: [UiNode] = []
    if case let .arrow(from, to) = selection.gesture {
        func around(_ p: PixelPoint) -> Rect { Rect(left: p.x - 24, top: p.y - 24, right: p.x + 24, bottom: p.y + 24) }
        source = (try? await uia.queryRegion(hwnd: selection.windowHwnd, region: around(from), limit: 8)) ?? []
        let destHwnd = selection.destWindowHwnd ?? selection.windowHwnd
        dest = (try? await uia.queryRegion(hwnd: destHwnd, region: around(to), limit: 8)) ?? []
    } else {
        source = (try? await uia.queryRegion(
            hwnd: selection.windowHwnd, region: selection.gesture.physicalBounds, limit: 12)) ?? []
    }

    // Only capture a tight visual crop when UIA lacks meaningful labels (e.g. Blender viewport!)
    let hasNamedUia = source.contains { !$0.name.trimmed().isEmpty && $0.isInteractive }
    var crop: ChatImage?
    if !hasNamedUia, let shot = try? await offload({ try selection.captureCropHidingOverlay(.p360, 24, true) }) {
        crop = ChatImage(mimeType: shot.mimeType, base64Data: shot.base64Data)
    }

    return ResolvedLensContext(
        selection: selection, sourceNodes: source, destNodes: dest, cropImage: crop,
        promptBlock: formatLensPrompt(selection, sourceNodes: source, destNodes: dest, hasCrop: crop != nil))
}

/// Formats structured Eva Lens context for the planner according to ShowMe / AssistMe / DoIt.
public func formatLensPrompt(
    _ selection: LensSelection, sourceNodes: [UiNode], destNodes: [UiNode], hasCrop: Bool
) -> String {
    let b = selection.gesture.physicalBounds
    let modeRule: String
    switch selection.mode {
    case .showMe:
        modeRule = "MODE=SHOW_ME: Explain what the selected control/region does and place a brief callout beside it via annotate_screen WITHOUT clicking or activating it."
    case .assistMe:
        modeRule = "MODE=ASSIST_ME: Highlight the next recommended control with annotate_screen, wait for the user's own action, and advance only after the screen changes."
    case .doIt:
        modeRule = "MODE=DO_IT: Use the selected source/destination endpoints as structured targets. Verify both endpoints before acting. A visual gesture alone NEVER grants authorization for sends, posts, purchases, or deletions."
    }
    let dpi = String(format: "%.0f", Double(selection.monitor.scale * 100))
    var out = "[EVA LENS SELECTION #\(selection.id) | \(gestureLabel(selection.gesture)) | "
        + "bounds=[\(b.left),\(b.top)..\(b.right),\(b.bottom)] | dpi=\(dpi)% | "
        + "window=\"\(selection.windowTitle)\"]\n\(modeRule)\n"

    func line(_ n: UiNode) -> String { "- \(n.id) \(n.role) \"\(n.name)\" @(\(n.center.x),\(n.center.y))\n" }
    if !sourceNodes.isEmpty {
        out += "Selected UIA controls:\n" + ScreenContent.wrap(sourceNodes.prefix(6).map(line).joined()) + "\n"
    } else if hasCrop {
        out += "Selected region had sparse UIA; a tight visual crop of ONLY the selected region is attached.\n"
    }
    if !destNodes.isEmpty {
        out += "Arrow destination UIA controls:\n" + ScreenContent.wrap(destNodes.prefix(4).map(line).joined()) + "\n"
    }
    return out
}

private func gestureLabel(_ g: LensGesture) -> String {
    switch g {
    case .point: return "point"
    case .circle: return "circle"
    case .box: return "box"
    case .arrow: return "source_to_dest_arrow"
    case .multiSelect: return "multi_select"
    }
}
