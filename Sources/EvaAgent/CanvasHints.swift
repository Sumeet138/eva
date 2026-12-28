// What a snapshot says about canvas apps, and the exact screen coordinates the model gets for them.

import EvaAccessibility
import EvaCore
import EvaProviders

private func docUrl(_ snap: UiSnapshot) -> String {
    (snap.nodes.first { $0.role == "doc" }?.value ?? "").asciiLowercased()
}

// MARK: - Paint

private let paletteRow1 = [
    "Black", "Gray", "DarkRed", "Red", "Orange", "Yellow", "Green", "Turquoise", "Indigo", "Purple",
]
private let paletteRow2 = [
    "White", "LightGray", "Brown", "Rose", "Gold", "Cream", "Lime", "SkyBlue", "BlueGray", "Lavender",
]

/// Computes exact screen coordinates of all 20 standard Windows 11 MS Paint palette swatches
/// directly from the `Color 1`, `Color 2`, and `Edit colors` rects (works at any DPI / position).
func paintPaletteHint(_ snap: UiSnapshot) -> String? {
    guard let c1 = snap.nodes.first(where: { $0.name.startsWith("Color 1") }),
          let c2 = snap.nodes.first(where: { $0.name.startsWith("Color 2") }),
          let edit = snap.nodes.first(where: { $0.name.equalsIgnoringASCIICase("Edit colors") })
    else { return nil }
    let c1x = Double(c1.center.x)
    let span = Double(edit.center.x) - c1x
    if span < 120 { return nil }
    let y2 = edit.center.y
    let y1 = y2 - Int((Double(max(c2.center.y - c1.center.y, 20)) * 0.56).rounded())
    func row(_ names: [String], _ y: Int) -> String {
        // Worked out in steps: one long expression takes some compilers too long to check.
        names.enumerated().map { i, name -> String in
            let share: Double = 0.116 + 0.748 * (Double(i) / 9)
            let x: Int = Int((c1x + span * share).rounded())
            return "\(name)(\(x),\(y))"
        }.joined(separator: " ")
    }
    return "EXACT MS PAINT COLOR SWATCH COORDS (click Fill first, then click swatch coord, then click interior of closed region):\n- Row1: \(row(paletteRow1, y1))\n- Row2: \(row(paletteRow2, y2))\n"
}

// MARK: - Chess

func isChessSnap(_ snap: UiSnapshot) -> Bool {
    let title = snap.window.title.asciiLowercased(), url = docUrl(snap)
    return title.containsText("chess.com") || title.containsText("lichess") || url.containsText("chess.com")
        || url.containsText("lichess.org")
}

func chessBoardRect(_ snap: UiSnapshot) -> Rect? {
    guard isChessSnap(snap) else { return nil }
    let square = snap.nodes.first {
        $0.role == "img" && $0.rect.width >= 260 && $0.rect.height >= 260 && abs($0.rect.width - $0.rect.height) <= 24
    }
    if let square { return square.rect }
    guard let avatar = snap.nodes.first(where: { $0.role == "img" && $0.name.startsWith("Avatar") && $0.rect.left > 100 }),
          let settings = snap.nodes.first(where: {
              $0.role == "btn" && $0.name == "Settings" && $0.rect.left > avatar.rect.left + 260
          })
    else { return nil }
    let size = settings.rect.left - avatar.rect.left
    let top = avatar.rect.bottom + 20
    return Rect(left: avatar.rect.left, top: top, right: avatar.rect.left + size, bottom: top + size)
}

func isChessMoveNumber(_ s: String) -> Bool {
    guard let number = s.trimmed().strippingSuffix(".") else { return false }
    return (1...3).contains(number.utf8.count) && number.utf8.allSatisfy { (48...57).contains($0) }
}

private let castling: Set<String> = ["O-O", "O-O-O", "O-O+", "O-O#", "O-O-O+", "O-O-O#", "0-0", "0-0-0"]

func isChessSanMove(_ s: String) -> Bool {
    let t = s.trimmed()
    guard (2...8).contains(t.utf8.count), !t.containsText(" ") else { return false }
    if castling.contains(t) { return true }
    let pieces = Array("KQRBNabcdefgh".utf8), ranks = Array("12345678".utf8)
    let allowed = pieces + ranks + Array("x=+#!?".utf8)
    return pieces.contains(t.utf8.first!) && t.utf8.contains(where: ranks.contains)
        && t.utf8.allSatisfy(allowed.contains)
}

func isChessGameOver(_ snap: UiSnapshot) -> Bool {
    snap.nodes.contains { n in
        let low = n.name.trimmed().asciiLowercased()
        return low == "rematch" || low == "new bot"
            || ["you beat ", "you won", "by checkmate", "stalemate", "draw by"].contains { low.containsText($0) }
            || (isChessSanMove(n.name) && low.endsWith("#"))
    }
}

func shouldRejectPrematureChessDone(_ snap: UiSnapshot, _ goal: String) -> Bool {
    if !isChessSnap(snap) || isChessGameOver(snap) { return false }
    return goal.asciiLowercased().unicodeScalars.split { !$0.isAlphanumeric }
        .contains { ["checkmate", "mate", "beat", "win"].contains(String($0)) }
}

/// Extracts the visible algebraic move list and turn/game-over state from a live Chess.com /
/// Lichess snapshot so the model NEVER wastes a standalone 5s `wait` turn when it's already White's turn!
func chessLiveGameState(_ snap: UiSnapshot) -> String {
    if isChessGameOver(snap) {
        return "LIVE GAME STATE: GAME OVER. Verify the result and winner. A rematch button alone does not establish a win.\n"
    }
    var rows: [(number: String, moves: [String])] = []
    for node in snap.nodes where ["text", "btn", "link", "item"].contains(node.role) {
        let name = node.name.trimmed()
        if isChessMoveNumber(name) {
            rows.append((name, []))
        } else if let last = rows.indices.last, rows[last].moves.count < 2, isChessSanMove(name) {
            rows[last].moves.append(name)
        }
    }
    guard let last = rows.last else {
        if !snap.nodes.contains(where: { $0.name.trimmed() == "Starting Position" }) {
            return "LIVE GAME STATE: No readable move list. Verify turn from the board.\n"
        }
        return "LIVE GAME STATE: New game (no moves yet) | WHITE TO MOVE NOW — play your opening move IMMEDIATELY!\n"
    }
    let tail = rows.suffix(5).map { ([$0.number] + $0.moves).joined(separator: " ") }.joined(separator: " ")
    let lastMove = last.moves.last ?? ""
    return switch last.moves.count {
    case 0: "LIVE GAME STATE: Incomplete row [\(tail)]. Verify turn from the board.\n"
    case 2: "LIVE GAME STATE: Recent moves [\(tail)] | WHITE TO MOVE NOW (opponent already replied '\(lastMove)') — play your next move IMMEDIATELY; NEVER emit a standalone wait turn!\n"
    default: "LIVE GAME STATE: Recent moves [\(tail)] | Last recorded move: White '\(lastMove)'. If the board image already shows Black's reply, play immediately; otherwise wait(until_change:true, ms:3000).\n"
    }
}

/// Dynamically computes exact screen pixel centers for all 64 squares (`a1..h8`) on Chess.com /
/// Lichess directly from the live square board (zero hardcoded screen coords!).
func chessBoardHint(_ snap: UiSnapshot) -> String? {
    guard let board = chessBoardRect(snap) else { return nil }
    func centers(_ start: Int, _ size: Int, _ name: (Int) -> String) -> String {
        (0..<8).map { i -> String in
            let offset: Double = (Double(i) + 0.5) * Double(size) / 8
            let centre: Int = Int((Double(start) + offset).rounded())
            return "\(name(i))=\(centre)"
        }.joined(separator: " ")
    }
    let files = centers(board.left, board.width) { ["a", "b", "c", "d", "e", "f", "g", "h"][$0] }
    let ranks = centers(board.top, board.height) { "\(8 - $0)" }
    return "EXACT CHESS BOARD COORDS (8x8 [\(board.left),\(board.top)..\(board.right),\(board.bottom)], play a move with [click(from_x,from_y), click(to_x,to_y), wait(until_change:true, delay_ms:450, ms:3500)]):\n- Files (x, White at bottom): \(files)\n- Ranks (y, White at bottom): \(ranks)\n(If Black is at bottom, reverse files h..a and ranks 1..8.)\n\(chessLiveGameState(snap))"
}

// MARK: - Blender and Excalidraw

/// Dynamically computes Blender's 3D Viewport and Scripting Text Editor centers from the live
/// Blender window rect so ANY 3D model can be generated in one fast native `bpy` sweep!
func blenderWorkspaceHint(_ snap: UiSnapshot) -> String? {
    guard snap.window.processName.asciiLowercased().containsText("blender") else { return nil }
    let r = snap.window.rect, w = r.width, h = r.height
    if w < 300 || h < 300 { return nil }
    let vpX = r.left + w * 42 / 100, vpY = r.top + h * 46 / 100
    let teX = r.left + w * 52 / 100, teY = r.top + h * 45 / 100
    return "BLENDER WORKSPACE COORDS (window [\(r.left),\(r.top)..\(r.right),\(r.bottom)]): 3D Viewport=(\(vpX),\(vpY)), Scripting Text Editor=(\(teX),\(teY)).\nFASTEST WAY TO BUILD ANY COLORED 3D SCENE IN 1 TURN: [hotkey('escape'), hotkey('ctrl+pageup'), hotkey('alt+n', x:\(teX), y:\(teY)), clipboard_write(text:'import bpy, math\\n...', paste:true, x:\(teX), y:\(teY)), hotkey('alt+p', x:\(teX), y:\(teY)), hotkey('ctrl+pagedown'), hotkey('z', x:\(vpX), y:\(vpY)), hotkey('2', x:\(vpX), y:\(vpY)), hotkey('numpad1', x:\(vpX), y:\(vpY)), hotkey('home', x:\(vpX), y:\(vpY)), drag(button:'middle', dx:-150, dy:85)]. Keep ground compact (~7x7) so the hero model fills the frame, put front details (door/windows/face) on -Y, and end bpy script with bpy.ops.object.select_all(action='DESELECT')!\n"
}

/// Dynamically computes clean side-by-side layout anchor coordinates inside Excalidraw's live `doc`.
func excalidrawCanvasHint(_ snap: UiSnapshot) -> String? {
    guard let doc = snap.nodes.first(where: { $0.role == "doc" }) else { return nil }
    guard snap.window.title.asciiLowercased().containsText("excalidraw") || docUrl(snap).containsText("excalidraw.com")
    else { return nil }
    let r = doc.rect, w = r.width, h = r.height
    if w < 400 || h < 300 { return nil }
    let cx = r.left + w / 2, cy = r.top + h * 48 / 100
    let leftX = r.left + w * 32 / 100, rightX = r.left + w * 74 / 100
    let labelY = r.top + h * 72 / 100
    return "EXCALIDRAW: ALWAYS select tools by stable name (`click {\"name\":\"Ellipse\"}`, `\"Rectangle\"`, `\"Line\"`, `\"Text\"`, `\"Selection\"`, `\"transparent\"`, `\"Send to back — Ctrl+Shift+[\"` — NEVER numeric IDs that shift when panels open!). Batch clear (`ctrl+a`, `delete`) + ALL shapes & labels in ONE single sweep! Draw enclosing circles/boxes FIRST with `\"transparent\"` fill (or switch to `\"Selection\"`, click its border, and invoke `Send to back`). Connect boxes using `[RECENT CANVAS SHAPES]` exact edge midpoints. Press `escape` or click empty canvas to deselect cleanly. CANVAS LAYOUT (doc [\(r.left),\(r.top)..\(r.right),\(r.bottom)]): Paste lands at Center=(\(cx),\(cy)). For side-by-side comparison: Left slot=(\(leftX),\(cy)), Center VS=(\(cx),\(cy)), Right slot=(\(rightX),\(cy)), Below-Left label=(\(leftX),\(labelY)), Below-Right label=(\(rightX),\(labelY)).\n"
}

// MARK: - When to look at the pixels

private let canvasApps = [
    "excalidraw", "figma", "figjam", "tldraw", "miro", "canva", "whiteboard", "photopea", "photoshop", "krita", "gimp",
    "mspaint", "paint", "blender", "draw.io", "diagrams.net", "lucidchart", "illustrator", "chess.com", "lichess",
]

func isCanvasAppSnap(_ snap: UiSnapshot) -> Bool {
    let texts = [snap.window.title.asciiLowercased(), snap.window.processName.asciiLowercased(), docUrl(snap)]
    return canvasApps.contains { app in texts.contains { $0.containsText(app) } }
}

func needsCanvasVision(_ snap: UiSnapshot, _ goal: String, _ round: Int) -> Bool {
    if snap.nodes.count(where: \.isInteractive) <= 8 || isCanvasAppSnap(snap) { return true }
    let g = goal.asciiLowercased()
    return round == 1 && [
        "draw ", "circle", "ellipse", "rectangle", "square", "arrow", "sketch", "diagram", "donut", "torus", "cube",
        "mesh", "highlight", "annotate", "point to",
    ].contains { g.containsText($0) }
}

func isVisualCreationBatch(_ steps: [PlannedStep], _ inCanvasApp: Bool, _ goal: String) -> Bool {
    if steps.contains(where: { $0.tool == "draw_strokes" }) { return true }
    if !inCanvasApp { return false }
    let g = goal.asciiLowercased()
    // Side-by-side pasting / comparing screenshots isn't freehand drawing, so don't interrupt mid-paste!
    if ["paste", "screenshot", "side by side"].contains(where: { g.containsText($0) }) { return false }
    if steps.contains(where: { $0.tool == "drag" }) { return true }
    let isCreation = [
        "draw", "paint", "sketch", "color", "colour", "fill", "design", "illustrat", "diagram", "model", "sculpt",
        "build", "make a ", "create a ", "add a ", "3d ", "house", "scene", "mesh", "donut", "torus", "cube", "shape",
    ].contains { g.containsText($0) }
    return isCreation
        && steps.count(where: { ["click", "drag", "draw_strokes", "hotkey", "type_text"].contains($0.tool) }) >= 2
}
