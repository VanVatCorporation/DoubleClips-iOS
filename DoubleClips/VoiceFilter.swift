import Foundation

// MARK: - Voice filters
//
// A clip's sound through a short chain of plain stages (filters, echoes, a wobble, saturation...). The clip stores `voiceFilter` (an id
// of `VoiceFilter.all`) and `voiceFilterAmount` (0 ... 1). The table and the maths are the same as VoiceFilter.java on Android and
// Desktop (see there for what each stage does): change one, change all.
//
// It runs in the audio tap (EditingView+AudioFx.swift), before gain, pan and fades, for preview and export alike. `pitch` is not a
// stage: it is added to the clip's own pitch (AudioFx.pitch), so it is part of the pitched copy.

struct VoiceFilter: Identifiable {
    let id: String
    let name: String
    let group: String
    let stages: String
    
    /// id, name, Vietnamese name, group, stages.
    private static let table: [[String]] = [
        ["warm", "Warm Voice", "Giọng ấm", "clean", "lo 180 4; pk 3000 0.9 -2; lp 12000; gain -1.5"],
        ["clear", "Clear Speech", "Giọng rõ", "clean", "hp 100; pk 350 1 -3; pk 3200 0.9 4; hi 7500 3; gain 0"],
        ["morebass", "Extra Bass", "Thêm trầm", "clean", "lo 130 8; gain -2.5"],
        ["lessbass", "Cut the Bass", "Bớt trầm", "clean", "hp 260; hi 5000 1.5; gain 1.5"],
        ["close", "Close to the Mic", "Sát micro", "clean", "lo 200 5; pk 2600 1 2.5; drive 1.6 0.4; gain -4"],
        ["wide", "Wide Stereo", "Âm thanh rộng", "clean", "late 13; wide 1.35; gain -1"],
        ["phone", "Phone Call", "Cuộc gọi", "device", "hp 420; hp 420; pk 1500 0.8 4; lp 3100; lp 3100; drive 2 0.5; gain 1.5"],
        ["oldradio", "Old Radio", "Radio cũ", "device", "hp 480; hp 300; pk 1300 1.1 6; lp 2700; drive 4 0.7; trem 0.7 0.18; gain -3.5"],
        ["tape", "Worn Tape", "Băng cũ", "device", "lo 160 3; lp 5200; drive 1.8 0.5; trem 4.6 0.14; gain -3"],
        ["megaphone", "Street Megaphone", "Loa cầm tay", "device", "hp 650; hp 500; pk 1900 1.4 8; lp 3800; drive 6 0.8; echo 47:0.22; gain -6.5"],
        ["smalltv", "Little TV", "TV nhỏ", "device", "hp 280; pk 950 1.2 6; lp 4600; echo 7:0.3; gain -1"],
        ["walkie", "Walkie-Talkie", "Bộ đàm", "device", "hp 750; hp 500; lp 2500; lp 2800; crush 14 0.6; drive 4 0.6; gain 0"],
        ["console", "Game Console", "Máy chơi game", "device", "hp 200; crush 7 1; lp 6500; gain 0.5"],
        ["station", "Station Speaker", "Loa nhà ga", "device", "hp 350; pk 1600 1 5; lp 4300; drive 2.5 0.4; echo 130:0.42,270:0.3,430:0.18; gain -3"],
        ["smallroom", "Small Room", "Phòng nhỏ", "place", "echo 11:0.42,17:0.36,23:0.3; echo 29:0.3,41:0.24; lp 9000; gain -4.5"],
        ["hall", "Big Hall", "Hội trường", "place", "echo 31:0.5,47:0.44,71:0.38; echo 97:0.45,139:0.38; echo 211:0.4,307:0.3; lp 7500; gain -4.5"],
        ["stone", "Stone Temple", "Đền đá", "place", "echo 43:0.55,67:0.5,103:0.45; echo 149:0.5,223:0.45; echo 337:0.5,503:0.4; echo 761:0.35; lp 5600; gain -6"],
        ["canyon", "Canyon", "Hẻm núi", "place", "echo 390:0.5,780:0.27,1170:0.14; gain -2"],
        ["quickback", "Quick Echo", "Vọng nhanh", "place", "echo 115:0.5,230:0.22; gain -2"],
        ["nextdoor", "Next Door", "Phòng bên", "place", "lp 520; lp 700; echo 19:0.35; gain 1"],
        ["undersea", "Under the Sea", "Dưới biển", "place", "lp 640; lp 900; trem 0.9 0.4; echo 61:0.4,97:0.3; gain 1.5"],
        ["tiny", "Tiny Voice", "Giọng tí hon", "character", "pitch 7; hp 180; hi 6000 2; gain 1"],
        ["giant", "Gentle Giant", "Người khổng lồ", "character", "pitch -5; lo 150 4; gain -1"],
        ["robot", "Tin Robot", "Robot thiếc", "character", "osc 52 0.85; echo 6:0.5,12:0.3; hp 150; gain 4"],
        ["visitor", "Space Visitor", "Khách vũ trụ", "character", "pitch 3; osc 170 0.55; echo 85:0.35; hi 5000 3; gain 2.5"],
        ["monster", "Cave Monster", "Quái vật hang", "character", "pitch -8; lo 140 5; drive 3 0.6; osc 27 0.35; echo 71:0.35,113:0.25; gain -5"],
        ["ghost", "Pale Ghost", "Bóng ma", "character", "pitch 2; hp 380; trem 5.2 0.4; echo 83:0.55,167:0.45; echo 260:0.5,520:0.35; lp 6000; gain 1.5"],
        ["fan", "Desk Fan", "Quạt bàn", "character", "trem 13 0.8; echo 5:0.35; gain 1.5"],
        ["crowd", "Crowd of Me", "Đám đông tôi", "character", "pitch -1; echo 23:0.75,39:0.65,58:0.5; late 9; wide 1.25; gain -5"],
        ["dream", "Daydream", "Mơ màng", "character", "lp 5000; trem 0.45 0.3; echo 180:0.45,360:0.35; echo 61:0.4,89:0.35; wide 1.2; gain -1.5"],
    ]
    
    static let all: [VoiceFilter] = table.map { VoiceFilter(id: $0[0], name: $0[1], group: $0[3], stages: $0[4]) }
    static let groups: [(id: String, name: String)] = [("clean", "Everyday"), ("device", "Devices"), ("place", "Places"), ("character", "Characters")]
    
    /// The filter with this id; nil for none, or for one a newer version of the app made (the clip then plays as it is).
    static func find(_ id: String?) -> VoiceFilter? { id.flatMap { id in all.first { $0.id == id } } }
    
    static func amount(_ a: Float) -> Float { a.isNaN ? 1 : min(max(a, 0), 1) }
    
    static func active(_ id: String?, _ a: Float) -> Bool { amount(a) > 0 && find(id) != nil }
    
    /// The semitones the filter adds to the clip's pitch.
    static func pitch(_ id: String?, _ a: Float) -> Float {
        guard let f = find(id) else { return 0 }
        for s in words(f.stages) where s[0] == "pitch" { return (Float(s[1]) ?? 0) * amount(a) }
        return 0
    }
    
    private static func words(_ stages: String) -> [[String]] {
        stages.split(separator: ";").map { $0.split(separator: " ").map(String.init) }
    }
    
    private static let q = 0.7071
    
    /// One clip's running filter (audio thread only once made; it allocates nothing while it runs).
    final class Chain {
        private let units: [Unit]
        private var next = Int.min
        
        init(_ id: String?, _ amount: Float, rate: Double) {
            let a = Double(VoiceFilter.amount(amount))
            guard let f = VoiceFilter.find(id), a > 0, rate > 0 else { units = []; return }
            units = VoiceFilter.words(f.stages).filter { $0[0] != "pitch" }.compactMap { Unit($0, a, rate) }
        }
        
        /// Filters `frames` stereo frames (left, right, left...) in place. `at`: the clip's frame number of the first one; a jump, such as
        /// a seek, starts the echoes afresh.
        func process(_ x: UnsafeMutablePointer<Float>, frames: Int, at: Int) {
            if next == Int.min || abs(at - next) > 2 {
                for u in units { u.clear() }
                next = at
            }
            for u in units { u.run(x, frames, next) }
            next += frames
        }
    }
    
    private final class Unit {
        private enum Kind { case filter, gain, wide, osc, drive, crush, echo, late }
        private let kind: Kind
        private var b0 = 0.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0      // a filter
        private var l1 = 0.0, l2 = 0.0, r1 = 0.0, r2 = 0.0
        private var p = 0.0, q = 0.0                                       // the numbers of the other stages
        private var delay: [Int] = []
        private var level: [Float] = []
        private var past: [Float] = []
        private var size = 0, pos = 0
        
        /// `w`: the stage's words; `a`: the amount its numbers are scaled by.
        init?(_ w: [String], _ a: Double, _ rate: Double) {
            var v = w.dropFirst().map { Double($0) ?? 0 }
            let last = v.count - 1
            switch w[0] {
            case "hp", "lp", "pk", "lo", "hi":
                kind = .filter
                if w[0] == "hp" { v[0] = 10 * pow(v[0] / 10, a) }           // from "lets everything through"
                else if w[0] == "lp" { v[0] = 20000 * pow(v[0] / 20000, a) }
                else { v[last] *= a }
                guard v[0] < rate * 0.49 else { return nil }
                design(w[0], v, rate)
            case "gain":
                kind = .gain; p = pow(10, v[0] * a / 20)
            case "wide":
                kind = .wide
                let width = 1 + (v[0] - 1) * a
                p = (1 + width) / 2; q = (1 - width) / 2
            case "osc":
                kind = .osc; p = 1 - v[1] * a; q = v[1] * a; b0 = 2 * .pi * v[0] / rate
            case "trem":
                kind = .osc; p = 1 - v[1] * a / 2; q = v[1] * a / 2; b0 = 2 * .pi * v[0] / rate
            case "drive":
                kind = .drive; p = 1 - v[1] * a; q = v[1] * a / tanh(v[0]); b0 = v[0]
            case "crush":
                kind = .crush; p = 1 - v[1] * a; q = v[1] * a / v[0]; b0 = v[0]
            case "echo":
                kind = .echo
                for tap in w[1].split(separator: ",") {
                    let t = tap.split(separator: ":").map { Double($0) ?? 0 }
                    delay.append(Int(t[0] * rate / 1000))
                    level.append(Float(t[1] * a))
                }
            case "late":
                kind = .late
                delay = [Int(v[0] * a * rate / 1000)]
            default:
                return nil
            }
            if !delay.isEmpty {
                size = delay.max()! + 1
                past = [Float](repeating: 0, count: size * 2)
            }
        }
        
        /// The usual audio-EQ-cookbook filters.
        private func design(_ type: String, _ v: [Double], _ rate: Double) {
            let peak = type == "pk"
            let w = 2 * Double.pi * v[0] / rate, c = cos(w), al = sin(w) / (2 * (peak ? v[1] : VoiceFilter.q))
            let A = pow(10, (peak ? v[2] : type == "lo" || type == "hi" ? v[1] : 0) / 40), r = 2 * A.squareRoot() * al
            var a0 = 1.0
            switch type {
            case "hp": b0 = (1 + c) / 2; b1 = -(1 + c); b2 = b0; a0 = 1 + al; a1 = -2 * c; a2 = 1 - al
            case "lp": b0 = (1 - c) / 2; b1 = 1 - c; b2 = b0; a0 = 1 + al; a1 = -2 * c; a2 = 1 - al
            case "pk": b0 = 1 + al * A; b1 = -2 * c; b2 = 1 - al * A; a0 = 1 + al / A; a1 = -2 * c; a2 = 1 - al / A
            case "lo":
                b0 = A * ((A + 1) - (A - 1) * c + r); b1 = 2 * A * ((A - 1) - (A + 1) * c); b2 = A * ((A + 1) - (A - 1) * c - r)
                a0 = (A + 1) + (A - 1) * c + r; a1 = -2 * ((A - 1) + (A + 1) * c); a2 = (A + 1) + (A - 1) * c - r
            default:
                b0 = A * ((A + 1) + (A - 1) * c + r); b1 = -2 * A * ((A - 1) + (A + 1) * c); b2 = A * ((A + 1) + (A - 1) * c - r)
                a0 = (A + 1) - (A - 1) * c + r; a1 = 2 * ((A - 1) - (A + 1) * c); a2 = (A + 1) - (A - 1) * c - r
            }
            b0 /= a0; b1 /= a0; b2 /= a0; a1 /= a0; a2 /= a0
        }
        
        func clear() {
            l1 = 0; l2 = 0; r1 = 0; r2 = 0
            pos = 0
            for i in past.indices { past[i] = 0 }
        }
        
        func run(_ x: UnsafeMutablePointer<Float>, _ frames: Int, _ at: Int) {
            let end = frames * 2
            switch kind {
            case .filter:
                for i in stride(from: 0, to: end, by: 2) {
                    let l = Double(x[i]), r = Double(x[i + 1]), yl = b0 * l + l1, yr = b0 * r + r1
                    l1 = b1 * l - a1 * yl + l2; l2 = b2 * l - a2 * yl
                    r1 = b1 * r - a1 * yr + r2; r2 = b2 * r - a2 * yr
                    x[i] = Float(yl); x[i + 1] = Float(yr)
                }
                if abs(l1) + abs(l2) + abs(r1) + abs(r2) < 1e-15 { l1 = 0; l2 = 0; r1 = 0; r2 = 0 }   // silence stays cheap
            case .gain:
                for i in 0..<end { x[i] *= Float(p) }
            case .wide:
                for i in stride(from: 0, to: end, by: 2) {
                    let l = Double(x[i]), r = Double(x[i + 1])
                    x[i] = Float(p * l + q * r); x[i + 1] = Float(p * r + q * l)
                }
            case .osc:
                for i in 0..<frames {
                    let g = Float(p + q * sin(b0 * Double(at + i)))
                    x[i * 2] *= g; x[i * 2 + 1] *= g
                }
            case .drive:
                for i in 0..<end { x[i] = Float(p * Double(x[i]) + q * tanh(b0 * Double(x[i]))) }
            case .crush:
                for i in 0..<end { x[i] = Float(p * Double(x[i]) + q * floor(b0 * Double(x[i]) + 0.5)) }
            case .echo:
                past.withUnsafeMutableBufferPointer { past in
                    for i in stride(from: 0, to: end, by: 2) {
                        var l = x[i], r = x[i + 1]
                        past[pos * 2] = l; past[pos * 2 + 1] = r
                        for k in 0..<delay.count {
                            var from = pos - delay[k]
                            if from < 0 { from += size }
                            l += past[from * 2] * level[k]; r += past[from * 2 + 1] * level[k]
                        }
                        x[i] = l; x[i + 1] = r
                        pos += 1
                        if pos == size { pos = 0 }
                    }
                }
            case .late:
                past.withUnsafeMutableBufferPointer { past in
                    for i in stride(from: 0, to: end, by: 2) {
                        past[pos * 2] = x[i + 1]
                        var from = pos - delay[0]
                        if from < 0 { from += size }
                        x[i + 1] = past[from * 2]
                        pos += 1
                        if pos == size { pos = 0 }
                    }
                }
            }
        }
    }
}
