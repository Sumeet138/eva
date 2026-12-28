import SwiftUI

/// The notch. At rest it extends the camera housing by the mascot on one side and a quiet
/// status hint on the other. Open, it springs down to show what Eva hears and does.
struct NotchView: View {
    @ObservedObject var model: NotchModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shown = model.shown, housing = model.housing
        let size = NotchLayout.size(shown, housing)
        let strip = NotchLayout.stripHeight(housing, expanded: shown.expanded)
        let shape = NotchShape(
            ear: shown.expanded ? NotchLayout.openEar : NotchLayout.restingEar,
            bottom: shown.expanded ? 22 : 10)
        ZStack(alignment: .top) {
            NotchBackground(shape: shape, expanded: shown.expanded, strip: strip / size.height)
            Group {
                if !shown.expanded {
                    RestingHint(trouble: shown.networkTrouble)
                        .frame(width: NotchLayout.wing, height: strip)
                        .padding(.trailing, NotchLayout.restingEar)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .transition(.opacity)
                } else if shown.compact {
                    CompactContent(model: model, strip: strip).transition(contentTransition)
                } else {
                    DetailedContent(model: model, strip: strip).transition(contentTransition)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipShape(shape)
            NotchMascot(mood: shown.mood, gaze: model.gaze, calm: !shown.expanded)
                .position(NotchLayout.mascotCenter(housing, expanded: shown.expanded))
        }
        .frame(width: size.width, height: size.height)
        .contentShape(shape)
        .onTapGesture { model.activate() }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .animation(spring, value: size)
        .animation(.easeOut(duration: 0.25), value: shown)
    }

    private var spring: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.8)
    }

    private var contentTransition: AnyTransition {
        reduceMotion ? .opacity
            : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)).combined(with: .offset(y: -6))
    }
}

// MARK: Look

/// The body with "ears": the top corners curve outward into the screen's edge, as the
/// camera housing's do.
struct NotchShape: Shape {
    var ear: CGFloat
    var bottom: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(ear, bottom) }
        set { (ear, bottom) = (newValue.first, newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        let radius = min(bottom, rect.height / 2)
        let left = rect.minX + ear, right = rect.maxX - ear
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: left, y: rect.minY + ear), control: CGPoint(x: left, y: rect.minY))
        path.addLine(to: CGPoint(x: left, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: left + radius, y: rect.maxY), control: CGPoint(x: left, y: rect.maxY))
        path.addLine(to: CGPoint(x: right - radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: right, y: rect.maxY - radius), control: CGPoint(x: right, y: rect.maxY))
        path.addLine(to: CGPoint(x: right, y: rect.minY + ear))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: right, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

private enum Ink {
    static let blue = Color(.sRGB, red: 0.24, green: 0.84, blue: 1)
    static let green = Color(.sRGB, red: 0.35, green: 0.95, blue: 0.55)
    static let red = Color(.sRGB, red: 1, green: 0.42, blue: 0.36)
    static let bright = Color.white.opacity(0.96)
    static let text = Color.white.opacity(0.84)
    static let soft = Color.white.opacity(0.62)
    static let faint = Color.white.opacity(0.36)
}

/// Black at the camera, so the two read as one piece, and slightly see-through below it.
private struct NotchBackground: View {
    let shape: NotchShape
    let expanded: Bool
    /// The part of the height level with the camera.
    let strip: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            if #available(macOS 26, *), !reduceTransparency {
                if expanded {
                    Color.clear.glassEffect(.regular.tint(.black.opacity(0.4)), in: shape).transition(.opacity)
                    shape.fill(LinearGradient(
                        stops: [
                            .init(color: .black, location: strip),
                            .init(color: .black.opacity(0.8), location: min(strip + 0.25, 1)),
                            .init(color: .black.opacity(0.62), location: 1),
                        ], startPoint: .top, endPoint: .bottom))
                }
                shape.fill(.black).opacity(expanded ? 0 : 1)
            } else {
                shape.fill(.black)
            }
            shape.stroke(
                LinearGradient(
                    colors: [.white.opacity(0), .white.opacity(0.05), .white.opacity(0.18)],
                    startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
                .opacity(expanded ? 1 : 0)
        }
        .shadow(color: .black.opacity(expanded ? 0.45 : 0), radius: 20, y: 8)
    }
}

private struct NotchMascot: View {
    let mood: EvaMascot.Mood
    @ObservedObject var gaze: NotchGaze
    /// The collapsed notch is on screen all day, so its mascot rests between small movements.
    var calm = false

    var body: some View {
        // The head fills about two thirds of its square.
        EvaMascot(mood: mood, gaze: gaze.direction, calm: calm)
            .frame(width: 38, height: 38)
            .allowsHitTesting(false)
    }
}

/// Five still dots, or one amber dot when the internet is down or weak.
private struct RestingHint: View {
    let trouble: Bool

    var body: some View {
        if trouble {
            Circle().fill(.orange).frame(width: 5, height: 5)
        } else {
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { _ in Circle().fill(Ink.faint).frame(width: 2, height: 2) }
            }
        }
    }
}

// MARK: Compact

private struct CompactContent: View {
    @ObservedObject var model: NotchModel
    let strip: CGFloat

    var body: some View {
        let shown = model.shown
        VStack(alignment: .leading, spacing: 0) {
            if model.housing.hasCamera {
                HStack(spacing: 6) {
                    Spacer()
                    Controls(model: model)
                }
                .frame(height: strip)
                CompactStatus(model: model)
                    .frame(height: NotchLayout.statusHeight - 4)
                    .padding(.bottom, 4)
            } else {
                HStack(spacing: 6) {
                    CompactStatus(model: model)
                    Controls(model: model)
                }
                .padding(.leading, 34)
                .frame(height: strip)
            }
            if !shown.replyLines.isEmpty {
                Reply(lines: shown.replyLines)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, NotchLayout.openEar + NotchLayout.inset)
    }
}

/// What Eva is doing, in a few words.
private struct CompactStatus: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        let shown = model.shown
        HStack(spacing: 7) {
            PhaseGlyph(phase: shown.phase, meter: model.meter)
            Text(shown.label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Ink.bright)
                .lineLimit(1)
                .layoutPriority(1)
                .id(shown.label)
                .transition(.blurReplace)
            Group {
                if shown.detailIsLive {
                    LiveText(text: shown.detail, size: 12)
                } else {
                    Text(shown.detail)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .lineLimit(1)
                        .id(shown.detail)
                        .transition(.blurReplace)
                }
            }
            .foregroundStyle(Ink.soft)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !shown.replyLines.isEmpty { HideButton { model.hideReply() } }
            MicButton(on: shown.listening) { model.toggleMicrophone() }
        }
    }
}

private struct Reply: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(.white.opacity(0.09)).frame(height: 1).padding(.bottom, 7)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(Font(NotchLayout.replyFont))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1)
                    .frame(height: NotchLayout.replyLineHeight)
            }
        }
    }
}

// MARK: Detailed

private struct DetailedContent: View {
    @ObservedObject var model: NotchModel
    let strip: CGFloat

    var body: some View {
        let shown = model.shown
        VStack(alignment: .leading, spacing: 0) {
            if model.housing.hasCamera {
                HStack(spacing: 6) {
                    LevelMeter(meter: model.meter).padding(.leading, 38)
                    Spacer()
                    Controls(model: model)
                }
                .frame(height: strip)
                Transcript(model: model).frame(height: NotchLayout.transcriptHeight)
            } else {
                HStack(spacing: 8) {
                    // Everything shares this line, so a silent meter makes way for the words.
                    if shown.listening { LevelMeter(meter: model.meter).transition(.opacity) }
                    Transcript(model: model)
                    Controls(model: model)
                }
                .padding(.leading, 38)
                .frame(height: strip)
            }
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    ForEach(shown.rows) { row in
                        // A reply stays readable while an action title covers the other rows.
                        let covered = shown.actionTitle != nil && row.clock == nil
                        DetailRow(row: row).opacity(covered ? 0 : 1)
                    }
                }
                if let title = shown.actionTitle {
                    let free = shown.rows.filter { $0.clock == nil }.count
                    Text(title)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(Ink.bright)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: CGFloat(free) * NotchLayout.rowHeight)
                        .id(title)
                        .transition(.blurReplace)
                }
            }
        }
        .padding(.horizontal, NotchLayout.openEar + NotchLayout.inset)
    }
}

/// What the user says or asked for, with the status badge.
private struct Transcript: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        let shown = model.shown
        HStack(spacing: 6) {
            MicButton(on: shown.listening) { model.toggleMicrophone() }
                .padding(.leading, -5)
            LiveText(text: shown.transcript, size: 13)
                .foregroundStyle(shown.transcriptIsFinal ? Ink.bright : Ink.soft)
            if let badge = shown.badge {
                HStack(spacing: 4) {
                    PhaseGlyph(phase: shown.phase, meter: model.meter)
                        .scaleEffect(0.8)
                        .frame(width: 22)
                    Text(badge)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .id(badge)
                        .transition(.blurReplace)
                }
                .foregroundStyle(shown.phase.tint)
                .padding(.leading, 5)
                .padding(.trailing, 9)
                .frame(height: 21)
                .background(shown.phase.tint.opacity(0.15), in: Capsule())
                .fixedSize()
                .transition(.opacity)
            }
        }
    }
}

private struct DetailRow: View {
    let row: NotchPresentation.Row

    var body: some View {
        HStack(spacing: 0) {
            Text(row.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(row.isActive ? Ink.bright : Ink.soft)
                .frame(width: 44, alignment: .leading)
            Text(row.text)
                .font(.system(size: 12))
                .foregroundStyle(row.isPlaceholder ? Ink.faint : row.isActive ? Ink.bright : Ink.text)
                .lineLimit(1)
                .contentTransition(.opacity)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let clock = row.clock {
                Text(clock)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(Ink.soft)
                    .padding(.leading, 10)
            }
        }
        .frame(height: NotchLayout.rowHeight)
        .overlay(alignment: .leading) {
            Capsule().fill(Ink.blue).frame(width: 2, height: 11)
                .offset(x: -9)
                .opacity(row.isActive ? 1 : 0)
        }
    }
}

/// The microphone's level as 16 bars, tallest in the middle.
private struct LevelMeter: View {
    @ObservedObject var meter: NotchMeter

    var body: some View {
        HStack(spacing: 1.6) {
            ForEach(0..<16, id: \.self) { index in
                let level = CGFloat(meter.levels[index]), bell = sin(CGFloat(index) / 15 * .pi)
                Capsule()
                    .fill(level > 0.04 ? Ink.blue.opacity(0.55 + 0.45 * level) : Ink.faint)
                    .frame(width: 1.6, height: 2.2 + (2.2 + level * 13.5) * bell)
            }
        }
        .frame(height: 18)
        .animation(.easeOut(duration: 0.1), value: meter.levels)
        .accessibilityHidden(true)
    }
}

// MARK: Controls

/// One line that loses its beginning when it is too long, so the newest words stay in view.
private struct LiveText: View {
    let text: String
    let size: CGFloat

    var body: some View {
        GeometryReader { space in
            Text(NotchText.truncateTail(text, font: .systemFont(ofSize: size), width: space.size.width - 2))
                .font(.system(size: size))
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .accessibilityElement()
        .accessibilityLabel(text)
    }
}

private struct Controls: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        let shown = model.shown
        RoundButton(help: "Open Eva") {
            model.onOpenCompanion()
        } label: {
            Image(systemName: "macwindow").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.text)
        }
        if shown.stopIsVisible {
            RoundButton(help: "Stop", filled: shown.stopIsFlashing) {
                model.stop()
            } label: {
                RoundedRectangle(cornerRadius: 1.8, style: .continuous)
                    .fill(shown.stopIsFlashing ? Color.black : Ink.bright)
                    .frame(width: 7.5, height: 7.5)
            }
            .transition(.scale(scale: 0.6).combined(with: .opacity))
        }
    }
}

private struct MicButton: View {
    let on: Bool
    let action: () -> Void

    var body: some View {
        RoundButton(help: "Click to toggle the mic", quiet: true, action: action) {
            Image(systemName: on ? "mic.fill" : "mic.slash.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(on ? Ink.blue : Ink.soft)
                .contentTransition(.symbolEffect(.replace))
        }
    }
}

private struct HideButton: View {
    let action: () -> Void
    @StateObject private var hover = Hover()

    var body: some View {
        Button(action: action) {
            Text("Hide")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hover.on ? Ink.bright : Ink.soft)
                .padding(.horizontal, 9)
                .frame(height: 20)
                .background(.white.opacity(hover.on ? 0.22 : 0.1), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hover.on = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.on)
    }
}

private struct RoundButton<Label: View>: View {
    let help: String
    var filled = false
    /// No background until the pointer is over it.
    var quiet = false
    let action: () -> Void
    @ViewBuilder let label: Label
    @StateObject private var hover = Hover()

    var body: some View {
        Button(action: action) {
            label
                .frame(width: 22, height: 22)
                .background(.white.opacity(filled ? 0.94 : hover.on ? 0.24 : quiet ? 0 : 0.12), in: Circle())
                .contentShape(Circle().inset(by: -4))
        }
        .buttonStyle(.plain)
        .onHover { hover.on = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.on)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Stands in for `@State`, which does not build without Xcode.
@MainActor private final class Hover: ObservableObject {
    @Published var on = false
}

// MARK: Phase glyph

extension NotchPhase {
    fileprivate var tint: Color {
        switch self {
        case .done: Ink.green
        case .failed, .networkAlert: Ink.red
        case .muted, .stopped: Ink.soft
        default: Ink.blue
        }
    }

    /// Resting phases have a still glyph, so nothing redraws while Eva is idle.
    fileprivate var isMoving: Bool {
        ![.muted, .stopped, .done, .failed].contains(self)
    }
}

/// A small sign of its own for each phase, moving only while Eva is busy.
private struct PhaseGlyph: View {
    let phase: NotchPhase
    @ObservedObject var meter: NotchMeter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || !phase.isMoving)) { timeline in
            Canvas { context, size in
                let seconds = reduceMotion ? 0.3 : timeline.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 3600)
                draw(&context, CGPoint(x: size.width / 2, y: size.height / 2), seconds)
            }
        }
        .frame(width: 28, height: 20)
        .accessibilityHidden(true)
    }

    /// Eases from 0 to 1 and back once per cycle.
    private func swing(_ cycles: Double) -> CGFloat { 0.5 - 0.5 * cos(cycles * 2 * .pi) }

    private func draw(_ context: inout GraphicsContext, _ c: CGPoint, _ t: Double) {
        let tint = phase.tint
        func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        }
        func bar(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: w / 2)
        }
        func arc(_ r: CGFloat, _ start: Double, _ sweep: Double) -> Path {
            Path { $0.addArc(center: c, radius: r, startAngle: .radians(start), endAngle: .radians(start + sweep), clockwise: false) }
        }
        func line(_ points: [CGPoint]) -> Path { Path { $0.addLines(points) } }
        func stroke(_ width: CGFloat) -> StrokeStyle { StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round) }

        switch phase {
        case .startingCli:
            context.stroke(dot(c.x, c.y, 6.2), with: .color(Ink.faint.opacity(0.5)), style: stroke(1.6))
            context.stroke(arc(6.2, t * 1.15 * 2 * .pi, 0.75 + 3.35 * swing(t * 0.78)), with: .color(tint), style: stroke(1.8))
        case .speaking:
            for i in 0..<7 {
                let bell = pow(sin(CGFloat(i) / 6 * .pi), 0.85)
                let organic = 0.18 + 0.38 * swing(t * 1.45 + Double(i) * 0.14)
                let height = 3 + bell * min(max(CGFloat(meter.levels[i * 15 / 6]) * 1.15, organic), 1) * 14
                context.fill(bar(c.x - 12 + CGFloat(i) * 3.7, c.y - height / 2, 2, height), with: .color(tint))
            }
        case .listening:
            let p = (t * 0.65).truncatingRemainder(dividingBy: 1), out = 1 - pow(1 - p, 3)
            context.stroke(dot(c.x, c.y, 3 + 5.6 * out), with: .color(tint.opacity(0.75 * (1 - out))), style: stroke(1.2))
            context.fill(dot(c.x, c.y, 2.4 + 0.7 * swing(t * 0.65)), with: .color(tint))
        case .thinking:
            for i in 0..<3 {
                let p = swing(t * 0.95 - Double(i) * 0.16)
                context.fill(
                    dot(c.x - 7.5 + CGFloat(i) * 7.5, c.y + 1.2 - 2.8 * p, 1.5 + 1.1 * p),
                    with: .color(tint.opacity(0.4 + 0.6 * p)))
            }
        case .verifying:
            let start = t * 0.95 * 2 * .pi, sweep = 1.1 + 1.1 * swing(t * 0.6)
            context.stroke(arc(5.8, start, sweep), with: .color(tint), style: stroke(1.6))
            context.stroke(arc(5.8, start + .pi, sweep), with: .color(tint.opacity(0.45)), style: stroke(1.6))
        case .acting:
            for i in 0..<3 {
                let p = swing(t * 1.35 - Double(i) * 0.18)
                let x = c.x - 6.8 + CGFloat(i) * 6.8 - 0.8 + 2 * p
                context.stroke(
                    line([CGPoint(x: x - 2, y: c.y - 3.8), CGPoint(x: x + 2, y: c.y), CGPoint(x: x - 2, y: c.y + 3.8)]),
                    with: .color(tint.opacity(0.28 + 0.72 * p)), style: stroke(1.6))
            }
        case .reading, .watching:
            let frame = Path(roundedRect: CGRect(x: c.x - 11, y: c.y - 5.5, width: 22, height: 11), cornerRadius: 3)
            context.stroke(frame, with: .color(Ink.faint), style: stroke(1.15))
            context.fill(bar(c.x - 8.4 + 15 * swing(t * 0.72), c.y - 3.8, 1.8, 7.6), with: .color(tint))
        case .networkAlert:
            for i in 0..<3 {
                let height = 4.2 + CGFloat(i) * 3, p = swing(t * 0.9 - Double(i) * 0.18)
                context.fill(bar(c.x - 6 + CGFloat(i) * 4.8, c.y + 5.2 - height, 2.6, height), with: .color(tint.opacity(0.35 + 0.65 * p)))
            }
        case .done:
            context.fill(dot(c.x, c.y, 7.5), with: .color(tint.opacity(0.18)))
            context.stroke(
                line([CGPoint(x: c.x - 3.1, y: c.y + 0.2), CGPoint(x: c.x - 0.8, y: c.y + 2.6), CGPoint(x: c.x + 3.4, y: c.y - 2.3)]),
                with: .color(tint), style: stroke(1.6))
        case .failed:
            context.fill(dot(c.x, c.y, 7.5), with: .color(tint.opacity(0.18)))
            for side in [CGFloat(1), -1] {
                context.stroke(
                    line([CGPoint(x: c.x - 2.5, y: c.y - 2.5 * side), CGPoint(x: c.x + 2.5, y: c.y + 2.5 * side)]),
                    with: .color(tint), style: stroke(1.6))
            }
        case .muted, .stopped:
            context.fill(dot(c.x, c.y, 2.6), with: .color(tint))
        }
    }
}
