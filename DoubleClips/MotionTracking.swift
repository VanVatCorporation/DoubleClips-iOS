import Foundation
import AVFoundation
import CoreGraphics

// MARK: - Motion tracking: the data and what is made from it
//
// A clip that follows an object in a video clip remembers the track found in that video, how it follows it and where it was before
// (`Clip.motionTracking`, the same JSON as Android and desktop). The following itself is ordinary position / scale keyframes made from this by
// `MotionTrackApply`, so the preview, the export and the other platforms play it without knowing about tracking.

nonisolated struct MotionTracking: Codable, Equatable {
    /// Numbers per sample in `samples`: time, centre x, centre y, width, height, confidence.
    static let stride = 6
    
    var enabled = true
    /// The media (clip name) the object was tracked in.
    var target: String?
    /// The gap between the clip and the object grows and shrinks with the object.
    var followDistance = true
    /// The clip itself grows and shrinks with the object.
    var followSize = false
    /// The box round the object is drawn over the preview (never in an export).
    var showBox = false
    /// The moment (seconds of the target's file) at which the clip is exactly where the user put it.
    var anchorTime: Float = 0
    /// Sorted by time: seconds of the target's file, then the box in fractions of its picture.
    var samples: [Float] = []
    // The clip's own position and scale, before the tracking moved it.
    var basePosX: Float = 0, basePosY: Float = 0, baseScaleX: Float = 1, baseScaleY: Float = 1
    var baseKeys: [BaseKey] = []
    
    /// One of the clip's own position / scale keyframes.
    struct BaseKey: Codable, Equatable {
        var time: Float = 0, posX: Float = 0, posY: Float = 0, scaleX: Float = 1, scaleY: Float = 1
        var easing: String?
        var channels: [String] = []
        
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            time = try c.decodeIfPresent(Float.self, forKey: .time) ?? 0
            posX = try c.decodeIfPresent(Float.self, forKey: .posX) ?? 0
            posY = try c.decodeIfPresent(Float.self, forKey: .posY) ?? 0
            scaleX = try c.decodeIfPresent(Float.self, forKey: .scaleX) ?? 1
            scaleY = try c.decodeIfPresent(Float.self, forKey: .scaleY) ?? 1
            easing = try c.decodeIfPresent(String.self, forKey: .easing)
            channels = try c.decodeIfPresent([String].self, forKey: .channels) ?? []
        }
    }
    
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        target = try c.decodeIfPresent(String.self, forKey: .target)
        followDistance = try c.decodeIfPresent(Bool.self, forKey: .followDistance) ?? true
        followSize = try c.decodeIfPresent(Bool.self, forKey: .followSize) ?? false
        showBox = try c.decodeIfPresent(Bool.self, forKey: .showBox) ?? false
        anchorTime = try c.decodeIfPresent(Float.self, forKey: .anchorTime) ?? 0
        samples = try c.decodeIfPresent([Float].self, forKey: .samples) ?? []
        basePosX = try c.decodeIfPresent(Float.self, forKey: .basePosX) ?? 0
        basePosY = try c.decodeIfPresent(Float.self, forKey: .basePosY) ?? 0
        baseScaleX = try c.decodeIfPresent(Float.self, forKey: .baseScaleX) ?? 1
        baseScaleY = try c.decodeIfPresent(Float.self, forKey: .baseScaleY) ?? 1
        baseKeys = try c.decodeIfPresent([BaseKey].self, forKey: .baseKeys) ?? []
    }
    
    var count: Int { samples.count / Self.stride }
    var hasTrack: Bool { count > 0 }
    /// The clip's keyframes come from the track right now.
    var isApplied: Bool { enabled && hasTrack }
    func time(_ i: Int) -> Float { samples[i * Self.stride] }
    
    /// Puts newly tracked samples in, in place of whatever was tracked between `from` and `to` (seconds of the file).
    mutating func replace(from: Float, to: Float, with fresh: [[Float]]) {
        var all = fresh
        for i in 0..<count where time(i) < from - 1e-4 || time(i) > to + 1e-4 { all.append(Array(samples[i * Self.stride..<(i + 1) * Self.stride])) }
        all.sort { $0[0] < $1[0] }
        samples = all.flatMap { $0.map { ($0 * 1e5).rounded() / 1e5 } }
    }
    
    /// The track without the tracker's jitter: every value is read off a line fitted through its neighbours in time.
    struct Smooth {
        private let time: [Float]
        private var value: [[Float]] = []
        
        init(_ m: MotionTracking) {
            let n = m.count, times = (0..<n).map { m.time($0) }
            time = times
            for k in 0..<4 {
                let sigma = k < 2 ? 0.045 : 0.15
                value.append((0..<n).map { at -> Float in
                    var sw = 0.0, st = 0.0, sv = 0.0, stt = 0.0, stv = 0.0
                    for dir in [-1, 1] {
                        var i = dir < 0 ? at : at + 1
                        while i >= 0 && i < n {
                            let dt = Double(times[i] - times[at])
                            if abs(dt) > 3 * sigma { break }
                            let w = exp(-dt * dt / (2 * sigma * sigma)), v = Double(m.samples[i * MotionTracking.stride + k + 1])
                            sw += w; st += w * dt; sv += w * v; stt += w * dt * dt; stv += w * dt * v
                            i += dir
                        }
                    }
                    let d = sw * stt - st * st
                    return Float(d < 1e-12 ? sv / sw : (sv * stt - st * stv) / d)
                })
            }
        }
        
        /// Centre x, centre y, width, height at `t`; before the first / after the last sample, that one's.
        func at(_ t: Float) -> [Double] {
            guard !time.isEmpty else { return [0.5, 0.5, 0.1, 0.1] }
            var lo = 0, hi = time.count
            while lo < hi { let mid = (lo + hi) / 2; if time[mid] < t { lo = mid + 1 } else { hi = mid } }
            let b = min(lo, time.count - 1), a = lo >= time.count ? b : max(0, time[b] == t ? b : lo - 1)
            let f = a == b ? 0 : Double((t - time[a]) / (time[b] - time[a]))
            return (0..<4).map { Double(value[$0][a]) + Double(value[$0][b] - value[$0][a]) * f }
        }
    }
}

// MARK: - The clip's keyframes made from a track (Android's MotionTrackApply)

enum MotionTrackApply {
    typealias Clip = EditingView.Clip
    typealias Value = EditingView.VideoProperties.ValueType
    
    static let types: [Value] = [.posX, .posY, .scaleX, .scaleY]
    
    struct Stage {
        let canvas: CGSize
        let stretch: Bool
        let frameRate: Int
    }
    
    // MARK: Which clips
    
    static func canFollow(_ c: Clip?) -> Bool { c.map { $0.type == .text || $0.type == .image || $0.type == .video } ?? false }
    
    /// The part of the timeline both clips are on, or nil when they don't meet.
    static func overlap(_ a: Clip, _ b: Clip) -> (from: Float, to: Float)? {
        let from = max(a.startTime, b.startTime), to = min(a.startTime + a.duration, b.startTime + b.duration)
        return to - from < 0.1 ? nil : (from, to)
    }
    
    /// The video clips `clip` can follow: the nearest one below it first, then further down, then those above.
    static func targets(_ timeline: EditingView.Timeline, _ clip: Clip) -> [Clip] {
        var below: [Clip] = [], above: [Clip] = []
        let own = timeline.tracks.firstIndex { $0.clips.contains { $0.id == clip.id } } ?? -1
        for (i, track) in timeline.tracks.enumerated() {
            let here = track.clips.filter { $0.id != clip.id && $0.type == .video && overlap($0, clip) != nil }
            if i <= own { below.insert(contentsOf: here, at: 0) } else { above.append(contentsOf: here) }
        }
        return below + above
    }
    
    /// The clip the track was made in (a piece of the same media that `clip` still meets), or nil.
    static func trackedTarget(_ timeline: EditingView.Timeline, _ clip: Clip) -> Clip? {
        guard let name = clip.motionTracking?.target else { return nil }
        return targets(timeline, clip).first { $0.clipName == name }
    }
    
    // MARK: Where things are
    
    /// Seconds into the target's file shown at a timeline time.
    static func sourceTime(_ target: Clip, _ globalTime: Float) -> Float {
        let offset = Float(target.timeMap.sourceOffset(atLocal: Double(globalTime - target.startTime)))
        return target.isReverse ? max(0, target.originalDuration - target.endClipTrim - offset) : target.startClipTrim + offset
    }
    
    /// The timeline time at which the target shows this second of its file.
    static func timelineTime(_ target: Clip, _ source: Float) -> Float {
        let offset = target.isReverse ? target.originalDuration - target.endClipTrim - source : source - target.startClipTrim
        return target.startTime + Float(target.timeMap.localTime(forSourceOffset: Double(offset)))
    }
    
    private static func value(_ c: Clip, _ t: Float, _ type: Value) -> Double { Double(c.keyframes.value(for: type, clip: c, at: t)) }
    
    static func quad(_ c: Clip, _ t: Float, _ s: Stage) -> [CGPoint] {
        c.quad(for: c.keyframes.resolved(clip: c, at: t), canvas: s.canvas, stretchToFull: s.stretch) ?? Array(repeating: .zero, count: 4)
    }
    
    /// How the target's picture lies on the canvas: a point (u, v) of the picture (0...1) is drawn at (a u + b v + tx, c u + d v + ty).
    /// Includes its crop and mirror.
    struct Map {
        var a = 1.0, b = 0.0, tx = 0.0, c = 0.0, d = 1.0, ty = 0.0
        var determinant: Double { a * d - b * c }
        func point(_ u: Double, _ v: Double) -> CGPoint { CGPoint(x: a * u + b * v + tx, y: c * u + d * v + ty) }
        /// The point of the picture drawn there (0...1).
        func back(_ p: CGPoint) -> CGPoint {
            let x = Double(p.x) - tx, y = Double(p.y) - ty, det = determinant
            return CGPoint(x: (x * d - y * b) / det, y: (y * a - x * c) / det)
        }
    }
    
    static func pictureToCanvas(_ target: Clip, _ t: Float, _ s: Stage) -> Map {
        let q = quad(target, t, s)
        var zoom = value(target, t, .cropZoom), slideX = 0.0, slideY = 0.0
        if zoom > 1.0001 {
            zoom = min(zoom, 20)
            let room = 0.5 * (1 - 1 / zoom)
            slideX = max(-1, min(1, value(target, t, .cropPanX))) * room
            slideY = max(-1, min(1, value(target, t, .cropPanY))) * room
        } else { zoom = 1 }
        var ax = zoom, bx = 0.5 - (0.5 + slideX) * zoom, ay = zoom, by = 0.5 - (0.5 + slideY) * zoom
        if target.videoProperties.flipH { ax = -ax; bx = 1 - bx }
        if target.videoProperties.flipV { ay = -ay; by = 1 - by }
        let rx = Double(q[1].x - q[0].x), ry = Double(q[1].y - q[0].y), dx = Double(q[3].x - q[0].x), dy = Double(q[3].y - q[0].y)
        return Map(a: rx * ax, b: dx * ay, tx: Double(q[0].x) + rx * bx + dx * by, c: ry * ax, d: dy * ay, ty: Double(q[0].y) + ry * bx + dy * by)
    }
    
    /// The last smoothed track of each clip, so the preview doesn't fit the lines again for every frame.
    private static var smoothed: [UUID: (samples: [Float], track: MotionTracking.Smooth)] = [:]
    
    private static func smooth(_ clip: Clip, _ m: MotionTracking) -> MotionTracking.Smooth {
        if let kept = smoothed[clip.id], kept.samples == m.samples { return kept.track }
        if smoothed.count > 32 { smoothed.removeAll() }
        let track = MotionTracking.Smooth(m)
        smoothed[clip.id] = (m.samples, track)
        return track
    }
    
    /// The boxes to draw over the preview at a time: corners on the canvas of every followed object whose clip asks for it.
    static func shownBoxes(_ timeline: EditingView.Timeline, at t: Float, _ s: Stage) -> [[CGPoint]] {
        timeline.tracks.flatMap(\.clips).compactMap { clip in
            guard let m = clip.motionTracking, m.showBox, m.isApplied, clip.isActive(at: t),
                  let target = targets(timeline, clip).first(where: { $0.clipName == m.target && $0.isActive(at: t) }) else { return nil }
            let source = sourceTime(target, t)
            guard source >= m.time(0) - 0.1, source <= m.time(m.count - 1) + 0.1 else { return nil }   // not tracked there
            let b = smooth(clip, m).at(source), map = pictureToCanvas(target, t, s)
            let l = b[0] - b[2] / 2, r = b[0] + b[2] / 2, top = b[1] - b[3] / 2, bottom = b[1] + b[3] / 2
            return [map.point(l, top), map.point(r, top), map.point(r, bottom), map.point(l, bottom)]
        }
    }
    
    private struct Thing { let x: Double, y: Double, size: Double }
    
    /// The object on the canvas at a timeline time.
    private static func object(_ target: Clip, _ box: [Double], _ t: Float, _ s: Stage) -> Thing {
        let m = pictureToCanvas(target, t, s), p = m.point(box[0], box[1])
        return Thing(x: p.x, y: p.y, size: (abs(m.determinant) * max(1e-9, box[2] * box[3])).squareRoot())
    }
    
    /// How much bigger the object is than at the anchor moment, on the canvas.
    private static func growth(_ now: Thing, _ anchor: Thing) -> Double { anchor.size < 1e-6 ? 1 : max(0.02, min(50, now.size / anchor.size)) }
    
    private static func anchor(_ target: Clip, _ m: MotionTracking, _ track: MotionTracking.Smooth, _ s: Stage, _ meet: (from: Float, to: Float)) -> Thing {
        object(target, track.at(m.anchorTime), max(meet.from, min(meet.to, timelineTime(target, m.anchorTime))), s)
    }
    
    // MARK: The clip's own movement
    
    /// Remembers the clip's own position and scale (call before the first `apply`).
    static func rememberBase(_ clip: Clip, _ m: inout MotionTracking) {
        let p = clip.videoProperties
        m.basePosX = p.valuePosX; m.basePosY = p.valuePosY; m.baseScaleX = p.valueScaleX; m.baseScaleY = p.valueScaleY
        m.baseKeys = clip.keyframes.keyframes.compactMap { k in
            var b = MotionTracking.BaseKey()
            b.channels = types.filter { k.animates($0) }.map(\.rawValue)
            guard !b.channels.isEmpty else { return nil }
            b.time = k.time
            b.posX = k.value.valuePosX; b.posY = k.value.valuePosY; b.scaleX = k.value.valueScaleX; b.scaleY = k.value.valueScaleY
            b.easing = k.easing.rawValue
            return b
        }
    }
    
    /// Takes the position / scale off every keyframe; one that holds nothing else goes.
    private static func strip(_ keys: inout EditingView.AnimatedProperty) {
        keys.keyframes = keys.keyframes.compactMap { original in
            var k = original
            for t in types { k.animate(t, false) }
            return k.channelList.isEmpty ? nil : k
        }
    }
    
    /// Puts the clip back as it was before the tracking moved it (its other keyframes stay).
    static func restoreBase(_ clip: Clip, _ m: MotionTracking, frameRate: Int) {
        var keys = clip.keyframes, p = clip.videoProperties
        strip(&keys)
        p.valuePosX = m.basePosX; p.valuePosY = m.basePosY; p.valueScaleX = m.baseScaleX; p.valueScaleY = m.baseScaleY
        for b in m.baseKeys {
            write(&keys, p, clip.startTime, b.time, [Double(b.posX), Double(b.posY), Double(b.scaleX), Double(b.scaleY)],
                  types.filter { b.channels.contains($0.rawValue) }, b.easing.flatMap { EditingView.EasingType(rawValue: $0) } ?? .linear, frameRate)
        }
        KeyframeCut.foldStart(&keys, &p, frameRate: frameRate)   // a split clip's own keyframes can start before it
        clip.videoProperties = p
        clip.keyframes = keys
    }
    
    /// One keyframe of the position / scale.
    private static func write(_ keys: inout EditingView.AnimatedProperty, _ base: EditingView.VideoProperties, _ start: Float, _ time: Float, _ v: [Double],
                              _ channels: [Value], _ easing: EditingView.EasingType, _ frameRate: Int) {
        var i = keys.keyframes.firstIndex { abs($0.time - time) <= EditingView.minimumKeyframeSpacing }
        if i == nil {
            let look = keys.resolved(base: base, clipStartTime: start, at: start + time)
            let k = EditingView.Keyframe(time: time, value: look, easing: easing, frame: Int64((time * Float(frameRate)).rounded()), channels: [])
            let at = keys.keyframes.firstIndex { $0.time > time } ?? keys.keyframes.count
            keys.keyframes.insert(k, at: at)
            i = at
        }
        for t in channels {
            keys.keyframes[i!].animate(t, true)
            keys.keyframes[i!].value.setValue(Float(v[types.firstIndex(of: t)!]), t)
        }
    }
    
    // MARK: Following
    
    /// Makes the clip's position / scale keyframes again from its `motionTracking`: the track when it is on and `target` is there, else the
    /// clip's own movement. Only the keyframes needed to stay within a pixel are written, with straight lines between them.
    static func apply(_ clip: Clip, _ target: Clip?, _ s: Stage) {
        guard let m = clip.motionTracking else { return }
        let rate = max(1, s.frameRate)
        restoreBase(clip, m, frameRate: rate)
        guard m.isApplied, let target, let meet = overlap(clip, target) else { return }
        
        let track = MotionTracking.Smooth(m), first = anchor(target, m, track, s, meet)
        var from = meet.from - clip.startTime, to = meet.to - clip.startTime
        var step = 1
        while Float(step) / Float(rate) <= EditingView.minimumKeyframeSpacing * 1.05 { step += 1 }
        // A keyframe that stays may bend what follows it: end that at the next frame.
        let curved = clip.keyframes.keyframes.filter { $0.easing != .linear }.map(\.time)
        if !m.baseKeys.isEmpty { from = 0; to = max(to, clip.duration) }   // its own movement goes on where they don't meet
        let a = Int((from * Float(rate) - 1e-3).rounded(.up)), b = Int((to * Float(rate) + 1e-3).rounded(.down))
        guard a <= b else { return }
        var at: [Float] = [], must: [Bool] = []
        for f in Swift.stride(from: a, through: b, by: step) {
            let t = Float(f) / Float(rate)
            at.append(t)
            must.append(f == a || f + step > b || curved.contains { abs(t - $0) <= (Float(step) + 0.5) / Float(rate) })
        }
        let n = at.count
        // From PosX / PosY to the corners of the clip before its scale: how far one unit of each value moves it.
        let size = blockSize(clip, s)
        let unit = [1, 1, Double(size.width) / 2, Double(size.height) / 2]
        let v = at.map { followed(clip, target, m, track, first, clip.startTime + $0, s, size, meet) }
        let tolerance = max(0.5, Double(max(s.canvas.width, s.canvas.height)) / 2400)
        must[0] = true; must[n - 1] = true
        var last = 0
        for i in 0..<n where must[i] {
            if i > last { thin(at, v, unit, &must, last, i, tolerance) }
            last = i
        }
        let scales = m.followSize || clip.keyframes.isAnimated(.scaleX) || clip.keyframes.isAnimated(.scaleY)
        var keys = clip.keyframes
        strip(&keys)
        for i in 0..<n where must[i] {
            write(&keys, clip.videoProperties, clip.startTime, at[i], v[i], scales ? types : [.posX, .posY], .linear, rate)
        }
        clip.keyframes = keys
    }
    
    /// The clip's size on the canvas before its scale.
    private static func blockSize(_ clip: Clip, _ s: Stage) -> CGSize {
        var p = clip.videoProperties
        p.valueScaleX = 1; p.valueScaleY = 1; p.valueRot = 0
        guard let q = clip.quad(for: p, canvas: s.canvas, stretchToFull: s.stretch), q.count == 4 else { return CGSize(width: 1, height: 1) }
        return CGSize(width: max(1, q[2].x - q[0].x), height: max(1, q[2].y - q[0].y))
    }
    
    /// Position and scale of the clip while it follows, at a timeline time (the clip holds its own movement now).
    private static func followed(_ clip: Clip, _ target: Clip, _ m: MotionTracking, _ track: MotionTracking.Smooth, _ first: Thing, _ t: Float,
                                 _ s: Stage, _ size: CGSize, _ meet: (from: Float, to: Float)) -> [Double] {
        let seen = max(meet.from, min(meet.to, t))
        let now = object(target, track.at(sourceTime(target, seen)), seen, s)
        let grown = growth(now, first), gap = m.followDistance ? grown : 1, own = m.followSize ? grown : 1
        let x = value(clip, t, .posX), y = value(clip, t, .posY)
        let centred = clip.type == .text   // a text's block sits in the middle of the canvas
        let px = x + value(clip, t, .pivotX) * Double(size.width) + (centred ? Double(s.canvas.width - size.width) / 2 : 0)
        let py = y + value(clip, t, .pivotY) * Double(size.height) + (centred ? Double(s.canvas.height - size.height) / 2 : 0)
        return [x + now.x + (px - first.x) * gap - px, y + now.y + (py - first.y) * gap - py,
                value(clip, t, .scaleX) * own, value(clip, t, .scaleY) * own]
    }
    
    /// Marks the moments between two kept ones that straight lines would miss by more than the tolerance.
    private static func thin(_ at: [Float], _ v: [[Double]], _ unit: [Double], _ must: inout [Bool], _ lo: Int, _ hi: Int, _ tolerance: Double) {
        var open = [(lo, hi)]
        while let (lo, hi) = open.popLast() {
            var worst = -1, most = tolerance
            if hi - lo > 1 {
                for i in lo + 1..<hi {
                    let f = Double((at[i] - at[lo]) / (at[hi] - at[lo]))
                    for k in 0..<4 {
                        let miss = abs(v[lo][k] + (v[hi][k] - v[lo][k]) * f - v[i][k]) * unit[k]
                        if miss > most { most = miss; worst = i }
                    }
                }
            }
            guard worst >= 0 else { continue }
            must[worst] = true
            open.append((lo, worst))
            open.append((worst, hi))
        }
    }
    
    // MARK: Edits on a clip that follows
    
    /// The user moved (canvas pixels) / resized (factors) the following clip at one moment: that becomes its place relative to the object for the
    /// whole track.
    static func adjust(_ clip: Clip, _ target: Clip, _ s: Stage, at t: Float, dx: Double, dy: Double, scaleX: Double = 1, scaleY: Double = 1) {
        guard var m = clip.motionTracking, let meet = overlap(clip, target) else { return }
        var gap = 1.0
        if m.isApplied && m.followDistance {
            let track = MotionTracking.Smooth(m), seen = max(meet.from, min(meet.to, t))
            gap = growth(object(target, track.at(sourceTime(target, seen)), seen, s), anchor(target, m, track, s, meet))
        }
        let mx = Float(dx / gap), my = Float(dy / gap), kx = Float(scaleX), ky = Float(scaleY)
        m.basePosX += mx; m.basePosY += my; m.baseScaleX *= kx; m.baseScaleY *= ky
        for i in m.baseKeys.indices {
            m.baseKeys[i].posX += mx; m.baseKeys[i].posY += my
            m.baseKeys[i].scaleX *= kx; m.baseKeys[i].scaleY *= ky
        }
        clip.motionTracking = m
        apply(clip, target, s)
    }
}

// MARK: - Frames for the tracker

/// Hands over a video's frames one after the other, small and in RGB, at 30 a second (a slot holds the frame on screen at that moment).
nonisolated enum VideoFrameReader {
    static let fps = 30
    
    enum ReadError: Error { case noVideo, failed }
    
    /// The picture's size as it is shown (turned the way it was filmed).
    static func displaySize(_ asset: AVAsset) async -> CGSize? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, turn) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let r = CGRect(origin: .zero, size: size).applying(turn)
        return CGSize(width: abs(r.width), height: abs(r.height))
    }
    
    /// `sink`: slot index and 3 bytes a pixel (valid during the call); false stops. Returns how many frames were handed over.
    @concurrent
    @discardableResult
    static func read(_ url: URL, first: Int, count: Int, width: Int, height: Int, sink: (Int, UnsafePointer<UInt8>) -> Bool) async throws -> Int {
        let asset = AVURLAsset(url: url)
        guard count > 0, let track = try await asset.loadTracks(withMediaType: .video).first else { throw ReadError.noVideo }
        let (natural, turn, range) = try await track.load(.naturalSize, .preferredTransform, .timeRange)
        let shown = CGRect(origin: .zero, size: natural).applying(turn)
        let fit = turn.concatenating(CGAffineTransform(translationX: -shown.minX, y: -shown.minY))
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / shown.width, y: CGFloat(height) / shown.height))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(fit, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, end: range.end)
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: width, height: height)
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        composition.instructions = [instruction]
        
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        reader.timeRange = CMTimeRange(start: CMTime(value: CMTimeValue(first), timescale: CMTimeScale(fps)),
                                       duration: CMTime(value: CMTimeValue(count), timescale: CMTimeScale(fps)))
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ReadError.failed }
        defer { reader.cancelReading() }
        let rgb = UnsafeMutablePointer<UInt8>.allocate(capacity: width * height * 3)
        defer { rgb.deallocate() }
        var handed = 0
        while handed < count, let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let index = Int((CMSampleBufferGetPresentationTimeStamp(sample).seconds * Double(fps)).rounded())
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                unpack(base.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRow(buffer), rgb, width, height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            handed += 1
            if !sink(index, rgb) { break }
        }
        return handed
    }
    
    @_optimize(speed)
    private static func unpack(_ bgra: UnsafePointer<UInt8>, _ row: Int, _ rgb: UnsafeMutablePointer<UInt8>, _ w: Int, _ h: Int) {
        for y in 0..<h {
            var p = bgra + y * row, q = rgb + y * w * 3
            for _ in 0..<w { q[0] = p[2]; q[1] = p[1]; q[2] = p[0]; p += 4; q += 3 }
        }
    }
    
    /// A picture of the packed frame (for the progress view).
    static func image(_ rgb: UnsafePointer<UInt8>, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes: rgb, count: width * height * 3) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
