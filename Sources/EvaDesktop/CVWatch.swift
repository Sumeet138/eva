import EvaCore
import Foundation

public let cvW = 96
public let cvH = 54
public let tileCols = 8
public let tileRows = 6
public let totalTiles = tileCols * tileRows // 48 tiles (12x9 px each)

/// A 96x54 luma and edge frame for temporal screen-change detection.
public struct LumaFrame: Sendable {
    public var hwnd: Int
    public var bounds: ScreenArea
    /// Optional crop, so a watch can follow ONLY one board or panel and ignore the rest.
    public var region: ScreenArea?
    public var luma: [UInt8]
    public var edges: [UInt8]

    /// Builds a frame from a `cvW x cvH` BGRA buffer (Rec.601 integer luma plus gradient map).
    public static func fromBgra(_ hwnd: Int, _ bounds: ScreenArea, _ bgra: [UInt8]) throws -> LumaFrame {
        let pixels = cvW * cvH
        if bgra.count < pixels * 4 {
            throw EvaError("BGRA buffer too small for CV frame: \(bgra.count) < \(pixels * 4)")
        }
        var luma = [UInt8](repeating: 0, count: pixels)
        for i in 0..<pixels {
            let p = i * 4
            // Integer Rec.601 luma: (77*R + 150*G + 29*B) >> 8
            luma[i] = UInt8((77 * UInt32(bgra[p + 2]) + 150 * UInt32(bgra[p + 1]) + 29 * UInt32(bgra[p])) >> 8)
        }
        return fromLuma(hwnd, bounds, luma)
    }

    /// Builds a frame from a grayscale `cvW x cvH` slice.
    public static func fromLuma(_ hwnd: Int, _ bounds: ScreenArea, _ luma: [UInt8]) -> LumaFrame {
        LumaFrame(hwnd: hwnd, bounds: bounds, region: nil, luma: luma, edges: computeEdgeMap(luma))
    }

    /// Global mean difference, edge difference and 8x6 tile change counts against `other`.
    public func diff(_ other: LumaFrame) -> FrameDelta {
        let windowSwitched = hwnd != 0 && other.hwnd != 0 && hwnd != other.hwnd
        let tileW = cvW / tileCols // 12
        let tileH = cvH / tileRows // 9
        let tilePixels = Float(tileW * tileH)

        var totalLuma = 0, totalEdge = 0, changedTiles = 0
        var maxTileMad: Float = 0

        for tr in 0..<tileRows {
            let y0 = tr * tileH
            for tc in 0..<tileCols {
                let x0 = tc * tileW
                var tLuma = 0, tEdge = 0
                for y in y0..<(y0 + tileH) {
                    let row = y * cvW + x0
                    for x in 0..<tileW {
                        let i = row + x
                        tLuma += abs(Int(luma[i]) - Int(other.luma[i]))
                        tEdge += abs(Int(edges[i]) - Int(other.edges[i]))
                    }
                }
                totalLuma += tLuma
                totalEdge += tEdge

                let lumaMad = Float(tLuma) / tilePixels
                let edgeMad = Float(tEdge) / tilePixels
                maxTileMad = max(maxTileMad, lumaMad)
                if lumaMad >= 7.0 || edgeMad >= 9.0 { changedTiles += 1 }
            }
        }

        let total = Float(cvW * cvH)
        return FrameDelta(globalMad: Float(totalLuma) / total, edgeMad: Float(totalEdge) / total,
                          changedTiles: changedTiles, maxTileMad: maxTileMad, windowSwitched: windowSwitched)
    }
}

public struct FrameDelta: Sendable {
    public var globalMad: Float = 0
    public var edgeMad: Float = 0
    public var changedTiles = 0
    public var maxTileMad: Float = 0
    public var windowSwitched = false

    public init(globalMad: Float = 0, edgeMad: Float = 0, changedTiles: Int = 0, maxTileMad: Float = 0, windowSwitched: Bool = false) {
        self.globalMad = globalMad
        self.edgeMad = edgeMad
        self.changedTiles = changedTiles
        self.maxTileMad = maxTileMad
        self.windowSwitched = windowSwitched
    }

    /// A meaningful UI state change, not a blinking cursor or noise.
    public var isVisualChange: Bool {
        windowSwitched || changedTiles >= 2 || globalMad >= 3.2 || edgeMad >= 4.0 || maxTileMad >= 14.0
    }

    /// Two consecutive frames during settling are stable.
    public var isSettled: Bool {
        !windowSwitched && changedTiles == 0 && globalMad < 1.8 && edgeMad < 2.2
    }
}

public struct CvTransitionReport: Sendable {
    public var changed: Bool
    public var settled: Bool
    public var onsetMs: UInt64?
    public var totalMs: UInt64
    public var changedTiles: Int
    public var globalMad: Float
    public var windowSwitched: Bool
    public var framesSampled: Int

    public init(
        changed: Bool, settled: Bool, onsetMs: UInt64?, totalMs: UInt64, changedTiles: Int,
        globalMad: Float, windowSwitched: Bool, framesSampled: Int
    ) {
        self.changed = changed
        self.settled = settled
        self.onsetMs = onsetMs
        self.totalMs = totalMs
        self.changedTiles = changedTiles
        self.globalMad = globalMad
        self.windowSwitched = windowSwitched
        self.framesSampled = framesSampled
    }

    /// One line appended to tool results so the model knows whether the screen updated.
    public var summaryTag: String {
        if changed {
            let window = windowSwitched ? ", window switched" : ""
            let settle = settled ? "settled" : "updating"
            return "[CV: screen changed (\(changedTiles)/\(totalTiles) tiles\(window), onset \(onsetMs ?? totalMs)ms, \(settle) in \(totalMs)ms)]"
        }
        return "[CV: no visual screen change in \(totalMs)ms]"
    }
}

/// Fast integer gradient magnitude map: emphasizes crisp UI structure over gradual noise.
private func computeEdgeMap(_ luma: [UInt8]) -> [UInt8] {
    var edges = [UInt8](repeating: 0, count: cvW * cvH)
    for y in 1..<(cvH - 1) {
        let row = y * cvW, up = (y - 1) * cvW, down = (y + 1) * cvW
        for x in 1..<(cvW - 1) {
            let dx = abs(Int(luma[row + x + 1]) - Int(luma[row + x - 1]))
            let dy = abs(Int(luma[down + x]) - Int(luma[up + x]))
            edges[row + x] = UInt8(min((dx + dy) >> 1, 255))
        }
    }
    return edges
}

/// A CV frame of the foreground window, or of the main display.
public func captureCvFrame(_ preferHwnd: Int?) throws -> LumaFrame {
    try captureCvRegion(preferHwnd, nil)
}

/// A CV frame of an explicit region, or of the foreground window when `region` is `nil`.
public func captureCvRegion(_ preferHwnd: Int?, _ region: ScreenArea?) throws -> LumaFrame {
    if let region, region.width >= 24, region.height >= 24 {
        let front = foregroundHwnd() ?? preferHwnd ?? 0
        let bgra = try captureScaledBgra(nil, region, cvW, cvH)
        var frame = try LumaFrame.fromBgra(front, region, bgra)
        frame.region = region
        return frame
    }

    let chosen = foregroundHwnd() ?? preferHwnd.flatMap { $0 != 0 ? $0 : nil }
    let found = chosen.flatMap { h in windowArea(h).map { (h, $0) } }
    let area = found?.1 ?? primaryScreen()
    let bgra = try captureScaledBgra(found?.0, area, cvW, cvH)
    return try LumaFrame.fromBgra(found?.0 ?? 0, area, bgra)
}

/// Polls CV frames until the screen changes against `baseline` (or `onsetTimeoutMs` passes),
/// then returns as soon as it stabilizes.
public func waitForVisualTransition(
    _ baseline: LumaFrame, _ onsetTimeoutMs: UInt64, _ settleTimeoutMs: UInt64, _ pollMs: UInt64
) -> CvTransitionReport {
    waitForVisualTransitionCancellable(baseline, onsetTimeoutMs, settleTimeoutMs, pollMs, { false })
}

/// Cancellable variant for long passive waits.
public func waitForVisualTransitionCancellable(
    _ baseline: LumaFrame, _ onsetTimeoutMs: UInt64, _ settleTimeoutMs: UInt64, _ pollMs: UInt64,
    _ isCancelled: () -> Bool
) -> CvTransitionReport {
    waitForVisualTransition(baseline, onsetTimeoutMs, settleTimeoutMs, pollMs, isCancelled) {
        try captureCvRegion(baseline.hwnd, baseline.region)
    }
}

func waitForVisualTransition(
    _ baseline: LumaFrame, _ onsetTimeoutMs: UInt64, _ settleTimeoutMs: UInt64, _ pollMs: UInt64,
    _ isCancelled: () -> Bool, _ capture: () throws -> LumaFrame
) -> CvTransitionReport {
    let clock = ContinuousClock()
    let started = clock.now
    func elapsedMs() -> UInt64 { UInt64(max(started.duration(to: clock.now).seconds * 1000, 0)) }
    let poll = Double(min(max(pollMs, 16), 200)) / 1000
    let totalLimit = onsetTimeoutMs &+ settleTimeoutMs

    var previous = baseline
    var onsetMs: UInt64?
    var bestTiles = 0
    var bestMad: Float = 0
    var windowSwitched = false
    var framesSampled = 0
    var quietTicks = 0

    func report(changed: Bool, settled: Bool, onset: UInt64?, total: UInt64) -> CvTransitionReport {
        CvTransitionReport(changed: changed, settled: settled, onsetMs: onset, totalMs: total, changedTiles: bestTiles,
                           globalMad: bestMad, windowSwitched: windowSwitched, framesSampled: framesSampled)
    }

    while true {
        if isCancelled() { break }
        Thread.sleep(forTimeInterval: poll)
        if isCancelled() { break }
        let elapsed = elapsedMs()
        let frameStart = clock.now
        guard let current = try? capture() else { break }
        let frameMs = frameStart.duration(to: clock.now).seconds * 1000
        framesSampled += 1

        let vsBase = current.diff(baseline)
        let vsPrevious = current.diff(previous)
        bestTiles = max(bestTiles, vsBase.changedTiles)
        bestMad = max(bestMad, vsBase.globalMad)
        windowSwitched = windowSwitched || vsBase.windowSwitched

        // A slow capture must not be repeated in a short wait.
        if frameMs >= 121 && onsetTimeoutMs <= 1200 {
            let changed = vsBase.isVisualChange
            return report(changed: changed, settled: true, onset: changed ? elapsed : nil, total: elapsed)
        }

        if onsetMs == nil {
            if vsBase.isVisualChange {
                onsetMs = elapsed
                quietTicks = 0
            } else if elapsed >= onsetTimeoutMs {
                return report(changed: false, settled: true, onset: nil, total: elapsed)
            }
        } else {
            // Return the moment consecutive frames settle.
            if vsPrevious.isSettled {
                quietTicks += 1
                if quietTicks >= 1 {
                    return report(changed: true, settled: true, onset: onsetMs, total: elapsed)
                }
            } else {
                quietTicks = 0
            }
            if elapsed >= totalLimit {
                return report(changed: true, settled: false, onset: onsetMs, total: elapsed)
            }
        }

        previous = current
    }

    return report(changed: onsetMs != nil, settled: false, onset: onsetMs, total: elapsedMs())
}
