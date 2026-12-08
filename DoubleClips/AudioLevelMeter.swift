import SwiftUI
import AVFoundation
import MediaToolbox

/// The level of what the preview plays, for the two bars (left / right) beside the play button. The player's audio mix puts a tap on
/// every audio track (a plain one here, or the effects tap of EditingView+AudioFx.swift, which reports through the same store); each
/// tap reports the peaks of the block it just passed, and the bars show the sum of what was reported in the last moments.
final class AudioLevelMeter {
    static let shared = AudioLevelMeter()

    private struct Peak { var left: Float; var right: Float; var at: CFTimeInterval }
    private let lock = NSLock()
    private var peaks: [ObjectIdentifier: Peak] = [:]
    /// A report counts for this long (seconds).
    private let fresh: CFTimeInterval = 0.11

    /// Called from the audio thread: keep it short.
    func report(_ key: ObjectIdentifier, left: Float, right: Float) {
        let now = CACurrentMediaTime()
        lock.lock()
        peaks[key] = Peak(left: left, right: right, at: now)
        lock.unlock()
    }

    func forget(_ key: ObjectIdentifier) {
        lock.lock()
        peaks[key] = nil
        lock.unlock()
    }

    /// The summed peaks (0 ... 1, linear) of what was reported lately.
    func levels() -> (left: Float, right: Float) {
        let now = CACurrentMediaTime()
        var l: Float = 0, r: Float = 0
        lock.lock()
        for (key, p) in peaks {
            let age = now - p.at
            if age > 2 { peaks[key] = nil; continue }
            if age > fresh { continue }
            l += p.left
            r += p.right
        }
        lock.unlock()
        return (min(1, l), min(1, r))
    }

    /// The peaks of one block of audio, left and right (a mono block counts for both).
    static func peaks(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, isFloat: Bool, bits: UInt32,
                      nonInterleaved: Bool) -> (left: Float, right: Float) {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        func peak(_ buffer: AudioBuffer, offset: Int, stride: Int) -> Float {
            guard let raw = buffer.mData, stride > 0 else { return 0 }
            var m: Float = 0
            if isFloat && bits == 32 {
                let p = raw.assumingMemoryBound(to: Float.self)
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                var i = offset
                var n = 0
                while i < count && n < frames { m = max(m, abs(p[i])); i += stride; n += 1 }
            } else if !isFloat && bits == 16 {
                let p = raw.assumingMemoryBound(to: Int16.self)
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
                var i = offset
                var n = 0
                while i < count && n < frames { m = max(m, abs(Float(p[i])) / 32768); i += stride; n += 1 }
            }
            return m
        }
        if nonInterleaved {
            guard buffers.count > 0 else { return (0, 0) }
            let l = peak(buffers[0], offset: 0, stride: 1)
            let r = buffers.count > 1 ? peak(buffers[1], offset: 0, stride: 1) : l
            return (l, r)
        }
        guard let buffer = buffers.first else { return (0, 0) }
        let channels = Int(max(buffer.mNumberChannels, 1))
        let l = peak(buffer, offset: 0, stride: channels)
        let r = channels > 1 ? peak(buffer, offset: 1, stride: channels) : l
        return (l, r)
    }

    // MARK: A tap that only measures

    fileprivate final class MeterContext {
        var isFloat = true
        var isNonInterleaved = true
        var bitsPerChannel: UInt32 = 32
    }

    /// A tap that measures what the track plays (after its volume) and changes nothing; nil when it can't be made.
    static func makeTap() -> MTAudioProcessingTap? {
        let context = MeterContext()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(context).toOpaque()),
            init: meterTapInit, finalize: meterTapFinalize, prepare: meterTapPrepare, unprepare: nil, process: meterTapProcess)
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            if let info = callbacks.clientInfo { Unmanaged<MeterContext>.fromOpaque(info).release() }
            return nil
        }
        return tap
    }
}

// MARK: tap callbacks (plain C functions: no captures)

private let meterTapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let meterTapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    let context = Unmanaged<AudioLevelMeter.MeterContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
    AudioLevelMeter.shared.forget(ObjectIdentifier(context.takeUnretainedValue()))
    context.release()
}

private let meterTapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, format in
    let context = Unmanaged<AudioLevelMeter.MeterContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let asbd = format.pointee
    context.isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
    context.isNonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    context.bitsPerChannel = asbd.mBitsPerChannel
}

private let meterTapProcess: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
    guard status == noErr else { return }
    let context = Unmanaged<AudioLevelMeter.MeterContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let p = AudioLevelMeter.peaks(bufferListInOut, frames: Int(numberFramesOut.pointee), isFloat: context.isFloat,
                                  bits: context.bitsPerChannel, nonInterleaved: context.isNonInterleaved)
    AudioLevelMeter.shared.report(ObjectIdentifier(context), left: p.left, right: p.right)
}

// MARK: The bars

/// The two level bars: they rise at once with a loud sound and fall back smoothly, and each goes from green through yellow to red the
/// louder it gets (a bar is a window onto one fixed gradient, so the colour at its top says how loud it is).
struct AudioLevelMeterView: View {
    private final class Smoother {
        var left: Double = 0, right: Double = 0
        var last: TimeInterval = 0

        static let floorDB = -48.0
        static let fallPerSecond = 1.4

        static func fraction(_ linear: Float) -> Double {
            guard linear > 0 else { return 0 }
            let db = 20 * log10(Double(linear))
            return min(1, max(0, (db - floorDB) / -floorDB))
        }

        func update(now: TimeInterval) -> (Double, Double) {
            let dt = last == 0 ? 0.016 : min(0.1, now - last)
            last = now
            let raw = AudioLevelMeter.shared.levels()
            left = max(Self.fraction(raw.left), left - Self.fallPerSecond * dt)
            right = max(Self.fraction(raw.right), right - Self.fallPerSecond * dt)
            return (left, right)
        }
    }

    @State private var smoother = Smoother()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            Canvas { gc, size in
                let levels = smoother.update(now: context.date.timeIntervalSinceReferenceDate)
                let gap: CGFloat = 3
                let barW = max(2, (size.width - gap) / 2)
                let x0 = (size.width - (2 * barW + gap)) / 2
                let gradient = Gradient(stops: [
                    .init(color: Color(red: 0.15, green: 0.79, blue: 0.25), location: 0.0),
                    .init(color: Color(red: 0.50, green: 0.84, blue: 0.16), location: 0.6),
                    .init(color: Color(red: 0.96, green: 0.77, blue: 0.09), location: 0.8),
                    .init(color: Color(red: 1.0, green: 0.23, blue: 0.19), location: 1.0)])
                for (i, level) in [levels.0, levels.1].enumerated() {
                    let x = x0 + CGFloat(i) * (barW + gap)
                    let bar = Path(roundedRect: CGRect(x: x, y: 0, width: barW, height: size.height), cornerRadius: barW / 2)
                    gc.fill(bar, with: .color(.white.opacity(0.12)))
                    let height = size.height * CGFloat(level)
                    if height > 0.5 {
                        var layer = gc
                        layer.clip(to: Path(CGRect(x: x, y: size.height - height, width: barW, height: height)))
                        layer.fill(bar, with: .linearGradient(gradient, startPoint: CGPoint(x: 0, y: size.height), endPoint: CGPoint(x: 0, y: 0)))
                    }
                }
            }
        }
        .frame(width: 18, height: 28)
        .accessibilityLabel(Text("Mức âm thanh"))
    }
}
