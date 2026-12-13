import CoreGraphics
import Foundation

/// Camera zoom and focus target at one composition timestamp.
/// `t` is edited composition seconds; `focusX` and `focusY` are normalized
/// `0...1` (top-left origin).
struct AutoZoomSample: Equatable, Hashable, Sendable {
    let t: Double
    let scale: CGFloat
    let focusX: CGFloat
    let focusY: CGFloat
}

/// Precomputed auto-zoom trajectory for one clip part in the edited timeline.
struct AutoZoomTrack: Equatable, Hashable, Sendable {
    let samples: [AutoZoomSample]

    var isEmpty: Bool { samples.isEmpty }

    /// Evaluates interpolated `(scale, focusX, focusY)` at composition `time`
    /// via binary search. Returns `(1.0, 0.5, 0.5)` if empty or outside range.
    func state(at time: Double) -> (scale: CGFloat, focusX: CGFloat, focusY: CGFloat) {
        guard let first = samples.first, let last = samples.last,
              time >= first.t, time <= last.t else {
            return (1.0, 0.5, 0.5)
        }
        if samples.count == 1 || time == first.t {
            return (first.scale, first.focusX, first.focusY)
        }
        if time == last.t {
            return (last.scale, last.focusX, last.focusY)
        }

        var lo = 0
        var hi = samples.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].t <= time {
                lo = mid
            } else {
                hi = mid
            }
        }

        let a = samples[lo]
        let b = samples[hi]
        let span = b.t - a.t
        guard span > 0 else { return (a.scale, a.focusX, a.focusY) }

        let u = CGFloat((time - a.t) / span)
        let scale = a.scale + (b.scale - a.scale) * u
        if scale <= 1.0001 {
            return (1.0, 0.5, 0.5)
        }
        let rawX = a.focusX + (b.focusX - a.focusX) * u
        let rawY = a.focusY + (b.focusY - a.focusY) * u
        let minF = 0.5 / scale
        let maxF = 1.0 - minF
        return (
            scale,
            min(max(rawX, minF), maxF),
            min(max(rawY, minF), maxF)
        )
    }
}

/// Builds calm, click-driven, anti-motion-sickness `AutoZoomTrack`s from
/// recorded `CursorTrack` sidecars.
enum AutoZoomBuilder {
    private static let gridRate: Double = 30.0
    private static let gridStep: Double = 1.0 / gridRate
    private static let clickDedupeInterval: Double = 0.15
    private static let windowMergeGap: Double = 2.8
    private static let preClickLead: Double = 0.25
    private static let postClickHold: Double = 1.8
    private static let zoomInDuration: Double = 0.55
    private static let zoomOutDuration: Double = 0.70
    private static let velocityWindow: Double = 0.45
    private static let chaosStartSpeed: Double = 0.85
    private static let chaosSpeedSpan: Double = 1.4

    /// Loads available `CursorTrack` sidecars for screen clips, keyed by `clip.fileName`.
    static func loadCursorTracks(for clips: [Clip], projectFolder: URL) -> [String: CursorTrack] {
        var result: [String: CursorTrack] = [:]
        for clip in clips where clip.tracks.contains(.screen) {
            guard result[clip.fileName] == nil else { continue }
            let url = CursorFiles.url(clipFileName: clip.fileName, projectFolder: projectFolder)
            if let track = CursorFiles.read(url) {
                result[clip.fileName] = track
            }
        }
        return result
    }

    /// Solves an `AutoZoomTrack` for one edited clip part starting at
    /// `partStart` with duration `partDuration` in composition seconds.
    static func buildPartTrack(
        clip: Clip,
        partStart: Double,
        partDuration: Double,
        style: VideoStyle,
        cursorTrack: CursorTrack?
    ) -> AutoZoomTrack? {
        let enabled = clip.autoZoomOverride ?? style.autoZoomEnabled
        guard enabled,
              clip.tracks.contains(.screen),
              partDuration.isFinite,
              partDuration > 0,
              let cursorTrack,
              !cursorTrack.samples.isEmpty
        else { return nil }

        let maxScale = style.autoZoomStrength.maxScale
        guard maxScale > 1.0 else { return nil }

        // 1. Map recorded cursor samples through kept ranges into edited local time 0...partDuration.
        let ranges = clip.keptRanges
        guard !ranges.isEmpty else { return nil }

        var rangeSpans: [(start: Double, end: Double)] = []
        rangeSpans.reserveCapacity(ranges.count)
        var acc = 0.0
        for r in ranges {
            let s = min(acc / clip.speed, partDuration)
            acc += r.duration
            let e = min(acc / clip.speed, partDuration)
            rangeSpans.append((start: s, end: e))
        }

        // Filter stray Record/Stop clicks in source time so clicks near split/trim boundaries still zoom.
        let filterSourceEdges = clip.duration > 1.5
        var mapped: [MappedSample] = []
        mapped.reserveCapacity(cursorTrack.samples.count)
        for sample in cursorTrack.samples {
            guard let rangeIndex = ranges.firstIndex(where: { sample.t >= $0.start && sample.t <= $0.end }) else { continue }
            let localT = min(max(clip.editedOffset(ofSourceTime: sample.t), 0), partDuration)
            let clickAllowed = sample.clicked && (!filterSourceEdges || (sample.t >= 0.15 && sample.t <= clip.duration - 0.20))
            mapped.append(MappedSample(
                t: localT,
                x: CGFloat(min(max(sample.x, 0), 1)),
                y: CGFloat(min(max(sample.y, 0), 1)),
                clicked: clickAllowed,
                rangeIndex: rangeIndex
            ))
        }
        guard !mapped.isEmpty else { return nil }
        mapped.sort {
            if $0.t != $1.t { return $0.t < $1.t }
            return $0.rangeIndex < $1.rangeIndex
        }

        // 2. Extract click events, deduplicating rapid clicks (< 0.15 s) within the same kept range.
        var clicks: [MappedSample] = []
        for sample in mapped where sample.clicked {
            if let prev = clicks.last,
               prev.rangeIndex == sample.rangeIndex,
               sample.t - prev.t < clickDedupeInterval {
                continue
            }
            clicks.append(sample)
        }
        guard !clicks.isEmpty else { return nil }

        // 3. Group consecutive clicks within the same kept range separated by <= 2.8 s into calm zoom windows.
        let edgeBuffer = partDuration > 2.0 ? 0.15 : 0.0
        let minTime = edgeBuffer
        let maxTime = max(edgeBuffer, partDuration - edgeBuffer)

        var windows: [ZoomWindow] = []
        var groupStart = 0
        while groupStart < clicks.count {
            var groupEnd = groupStart
            while groupEnd + 1 < clicks.count
                && clicks[groupEnd + 1].rangeIndex == clicks[groupEnd].rangeIndex
                && clicks[groupEnd + 1].t - clicks[groupEnd].t <= windowMergeGap {
                groupEnd += 1
            }
            let groupClicks = Array(clicks[groupStart...groupEnd])
            let rIdx = groupClicks[0].rangeIndex
            let span = rangeSpans[rIdx]
            let rangeMin = rIdx == 0 ? max(minTime, span.start) : span.start
            let rangeMax = rIdx == ranges.count - 1 ? min(maxTime, span.end) : span.end
            let wStart = max(rangeMin, groupClicks[0].t - preClickLead)
            let wEnd = min(rangeMax, groupClicks[groupClicks.count - 1].t + postClickHold)
            if wEnd - wStart > 0.08 {
                windows.append(ZoomWindow(start: wStart, end: wEnd, clicks: groupClicks))
            }
            groupStart = groupEnd + 1
        }
        guard !windows.isEmpty else { return nil }

        // 4. Resample cursor trajectory onto a uniform 30 Hz grid over 0...partDuration.
        let estimatedSteps = max(1, Int(ceil(partDuration * gridRate))) + 1
        var gridT: [Double] = []
        var cursorX: [CGFloat] = []
        var cursorY: [CGFloat] = []
        var gridRangeIndex: [Int] = []
        gridT.reserveCapacity(estimatedSteps)
        cursorX.reserveCapacity(estimatedSteps)
        cursorY.reserveCapacity(estimatedSteps)
        gridRangeIndex.reserveCapacity(estimatedSteps)

        var step = 0
        while true {
            let t = Double(step) * gridStep
            if t >= partDuration - 1e-6 {
                gridT.append(partDuration)
                break
            }
            gridT.append(t)
            step += 1
        }

        var srcIndex = 0
        for t in gridT {
            while srcIndex + 1 < mapped.count && mapped[srcIndex + 1].t <= t {
                srcIndex += 1
            }
            if t <= mapped[0].t || srcIndex + 1 >= mapped.count {
                let s = mapped[min(srcIndex, mapped.count - 1)]
                cursorX.append(s.x)
                cursorY.append(s.y)
                gridRangeIndex.append(s.rangeIndex)
            } else {
                let a = mapped[srcIndex]
                let b = mapped[srcIndex + 1]
                if a.rangeIndex != b.rangeIndex {
                    let chosen = t < rangeSpans[a.rangeIndex].end ? a : b
                    cursorX.append(chosen.x)
                    cursorY.append(chosen.y)
                    gridRangeIndex.append(chosen.rangeIndex)
                } else {
                    let span = b.t - a.t
                    let u = span > 0 ? CGFloat((t - a.t) / span) : 0
                    cursorX.append(a.x + (b.x - a.x) * u)
                    cursorY.append(a.y + (b.y - a.y) * u)
                    gridRangeIndex.append(a.rangeIndex)
                }
            }
        }

        // 5. Rolling 0.45 s cursor path speed & smoothed chaos factor (for `.follow` pullback).
        let count = gridT.count
        var cumDist = [Double](repeating: 0, count: count)
        for i in 1..<count {
            if gridRangeIndex[i] != gridRangeIndex[i - 1] {
                cumDist[i] = cumDist[i - 1]
            } else {
                let dx = Double(cursorX[i] - cursorX[i - 1])
                let dy = Double(cursorY[i] - cursorY[i - 1])
                cumDist[i] = cumDist[i - 1] + hypot(dx, dy)
            }
        }

        let velocitySteps = max(1, Int((velocityWindow * gridRate).rounded()))
        var smoothChaos = [Double](repeating: 0, count: count)
        var chaosState = 0.0
        for i in 0..<count {
            let dt = i > 0 ? max(gridT[i] - gridT[i - 1], 1e-4) : gridStep
            let j = max(0, i - velocitySteps)
            let span = max(0.15, gridT[i] - gridT[j])
            let speed = i > 0 ? (cumDist[i] - cumDist[j]) / span : 0
            let rawChaos = min(max((speed - chaosStartSpeed) / chaosSpeedSpan, 0), 1)
            // Fast attack on sudden waving, calm release once steady again.
            let tau = rawChaos > chaosState ? 0.12 : 0.35
            let alpha = 1.0 - exp(-dt / tau)
            chaosState += (rawChaos - chaosState) * alpha
            smoothChaos[i] = chaosState
        }

        // 6. Solve scale and critically-damped camera focus on the 30 Hz grid.
        let minFinalFocus = 0.5 / maxScale
        let maxFinalFocus = 1.0 - minFinalFocus
        func clampForMaxScale(_ v: CGFloat) -> CGFloat {
            min(max(v, minFinalFocus), maxFinalFocus)
        }

        var solved: [AutoZoomSample] = []
        solved.reserveCapacity(count)

        var windowIdx = 0
        var activeWindowIdx: Int? = nil
        var activeClickIdx = 0

        var camX: CGFloat = 0.5
        var camY: CGFloat = 0.5
        var velX: CGFloat = 0
        var velY: CGFloat = 0
        var targetX: CGFloat = 0.5
        var targetY: CGFloat = 0.5

        for i in 0..<count {
            let t = gridT[i]
            let dt = i > 0 ? max(gridT[i] - gridT[i - 1], 1e-4) : gridStep

            while windowIdx < windows.count && t > windows[windowIdx].end {
                windowIdx += 1
            }

            let insideWindow: Int? = (windowIdx < windows.count && t >= windows[windowIdx].start && t <= windows[windowIdx].end)
                ? windowIdx
                : nil

            guard let wIdx = insideWindow else {
                activeWindowIdx = nil
                solved.append(AutoZoomSample(t: partStart + t, scale: 1.0, focusX: 0.5, focusY: 0.5))
                continue
            }

            let window = windows[wIdx]
            let env = windowEnvelope(at: t, start: window.start, end: window.end)

            // Entering a new zoom window from scale == 1.0: start camera cleanly
            // at the window's first click so zoom-in aims straight at it.
            if activeWindowIdx != wIdx {
                activeWindowIdx = wIdx
                activeClickIdx = 0
                let firstClick = window.clicks[0]
                let fx = clampForMaxScale(firstClick.x)
                let fy = clampForMaxScale(firstClick.y)
                camX = fx
                camY = fy
                targetX = fx
                targetY = fy
                velX = 0
                velY = 0
            }

            // Advance click index to the most recent click at or before `t`.
            let prevClickIdx = activeClickIdx
            while activeClickIdx + 1 < window.clicks.count && window.clicks[activeClickIdx + 1].t <= t {
                activeClickIdx += 1
            }
            let currentClick = window.clicks[activeClickIdx]

            let scale: CGFloat
            switch style.autoZoomBehavior {
            case .steady:
                // 100% immune to mouse waving: target only changes on actual clicks.
                scale = 1.0 + (maxScale - 1.0) * CGFloat(env)
                targetX = clampForMaxScale(currentClick.x)
                targetY = clampForMaxScale(currentClick.y)
                advanceSpring(pos: &camX, vel: &velX, target: targetX, omega: 5.0, dt: dt)
                advanceSpring(pos: &camY, vel: &velY, target: targetY, omega: 5.0, dt: dt)

            case .follow:
                let chaos = smoothChaos[i]
                let pullback = 1.0 - 0.65 * chaos
                scale = 1.0 + (maxScale - 1.0) * CGFloat(env * pullback)

                if activeClickIdx != prevClickIdx {
                    // Recenter decisively on each new click.
                    targetX = clampForMaxScale(currentClick.x)
                    targetY = clampForMaxScale(currentClick.y)
                } else if t >= window.clicks[0].t {
                    // Inner deadzone around current target: small movements don't pan at all.
                    let deadzone = 0.18 / max(scale, 1.0)
                    let dx = cursorX[i] - targetX
                    let dy = cursorY[i] - targetY
                    let dist = hypot(dx, dy)
                    if dist > deadzone && dist > 0 {
                        let pull = dist - deadzone
                        targetX = clampForMaxScale(targetX + (dx / dist) * pull)
                        targetY = clampForMaxScale(targetY + (dy / dist) * pull)
                    }
                }

                // Slow spring stiffness under rapid movement so camera never thrashes.
                let omega = 4.2 * (1.0 - 0.75 * chaos)
                advanceSpring(pos: &camX, vel: &velX, target: targetX, omega: omega, dt: dt)
                advanceSpring(pos: &camY, vel: &velY, target: targetY, omega: omega, dt: dt)
            }

            if scale <= 1.0001 {
                solved.append(AutoZoomSample(t: partStart + t, scale: 1.0, focusX: 0.5, focusY: 0.5))
            } else {
                // Ease focus smoothly from (0.5, 0.5) as scale lifts off 1.0 and back on zoom-out,
                // always clamped within [0.5 / scale, 1.0 - 0.5 / scale].
                let zoomFraction = min(max((scale - 1.0) / (maxScale - 1.0), 0), 1)
                let easedX = 0.5 + (camX - 0.5) * zoomFraction
                let easedY = 0.5 + (camY - 0.5) * zoomFraction
                let minF = 0.5 / scale
                let maxF = 1.0 - minF
                solved.append(AutoZoomSample(
                    t: partStart + t,
                    scale: scale,
                    focusX: min(max(easedX, minF), maxF),
                    focusY: min(max(easedY, minF), maxF)
                ))
            }
        }

        // 7. Prune redundant consecutive scale == 1.0 samples while keeping exact boundary knots.
        let pruned = pruneIdentityRuns(solved)
        guard pruned.contains(where: { $0.scale > 1.0001 }) else { return nil }
        return AutoZoomTrack(samples: pruned)
    }

    // MARK: Helpers

    private struct MappedSample {
        let t: Double
        let x: CGFloat
        let y: CGFloat
        let clicked: Bool
        let rangeIndex: Int
    }

    private struct ZoomWindow {
        let start: Double
        let end: Double
        let clicks: [MappedSample]
    }

    private static func smootherstep(_ u: Double) -> Double {
        let x = min(max(u, 0), 1)
        return x * x * x * (x * (x * 6 - 15) + 10)
    }

    private static func windowEnvelope(at t: Double, start: Double, end: Double) -> Double {
        let length = end - start
        guard length > 0, t >= start, t <= end else { return 0 }
        let totalRamps = zoomInDuration + zoomOutDuration
        let inDur = length >= totalRamps ? zoomInDuration : length * (zoomInDuration / totalRamps)
        let outDur = length >= totalRamps ? zoomOutDuration : length * (zoomOutDuration / totalRamps)

        if inDur > 0 && t < start + inDur {
            return smootherstep((t - start) / inDur)
        }
        if outDur > 0 && t > end - outDur {
            return smootherstep((end - t) / outDur)
        }
        return 1.0
    }

    /// Exact critically-damped spring step: unconditionally stable, zero overshoot.
    private static func advanceSpring(
        pos: inout CGFloat,
        vel: inout CGFloat,
        target: CGFloat,
        omega: Double,
        dt: Double
    ) {
        let w = CGFloat(max(omega, 0.1))
        let h = CGFloat(dt)
        let e = exp(-w * h)
        let delta = pos - target
        let c = vel + w * delta
        pos = target + (delta + c * h) * e
        vel = (vel - w * c * h) * e
    }

    private static func pruneIdentityRuns(_ samples: [AutoZoomSample]) -> [AutoZoomSample] {
        guard samples.count > 2 else { return samples }
        var kept: [AutoZoomSample] = []
        kept.reserveCapacity(samples.count)
        for i in 0..<samples.count {
            let s = samples[i]
            if i > 0 && i < samples.count - 1
                && s.scale == 1.0
                && samples[i - 1].scale == 1.0
                && samples[i + 1].scale == 1.0 {
                continue
            }
            kept.append(s)
        }
        return kept
    }
}
