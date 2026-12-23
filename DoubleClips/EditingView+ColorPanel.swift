import SwiftUI
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Adjust panel (toolbar "Adjust"): CapCut's Basic, HSL, Curves, Color wheel and Mask
//
// Everything is kept in the clip's ColorGrade. A drag shows in the preview at once (LiveOverrides); letting go makes ONE undo step.
// The same panel as Desktop's ColorSection and Android's ColorPanel.

extension EditingView {
    
    struct ColorPanel: View, PeerPanel {
        @ObservedObject var clip: Clip
        var peers: [Clip] = []
        /// Every clip of the project: "Apply to all" and the pictures to match.
        let clips: [Clip]
        let commandManager: CommandManager
        let projectPath: String
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        
        private enum Page: String, CaseIterable { case basic = "Basic", hsl = "HSL", curves = "Curves", wheels = "Color wheel", mask = "Mask" }
        private enum Import { case cube, picture }
        
        @ObservedObject private var picker = ChromaEditState.shared
        @State private var page = Page.basic
        @State private var hue = 0
        @State private var channel = 0
        @State private var logWheels = false
        @State private var point: Int?
        @State private var newPoint = false
        @State private var moved = false
        @State private var lastTap = Date.distantPast
        /// The unfinished grade while something is dragged, and what makes it from the clip's own.
        @State private var live: ColorGrade?
        @State private var liveChange: ((inout ColorGrade, ColorPanel) -> Void)?
        @State private var importing = false
        @State private var importKind = Import.cube
        @State private var naming = false
        @State private var presetName = ""
        @State private var presets: [URL] = ColorPresets.all()
        @State private var note: String?
        
        private static let accent = Color(hex: "#8B5CF6"), dark = Color(hex: "#17171C")
        private static let hues = ["#EF4444", "#F97316", "#EAB308", "#22C55E", "#06B6D4", "#3B82F6", "#8B5CF6", "#EC4899"].map { Color(hex: $0) }
        private static let channels: [(String, Color)] = [("Luma", .white), ("Red", Color(hex: "#F87171")), ("Green", Color(hex: "#4ADE80")), ("Blue", Color(hex: "#60A5FA"))]
        
        private var grade: ColorGrade { live ?? clip.colorGrade ?? ColorGrade() }
        private var local: Double { Double(min(max(playhead - clip.startTime, 0), clip.duration)) }
        private var inside: Bool { playhead >= clip.startTime && playhead <= clip.startTime + clip.duration }
        private var near: Double { 0.5 / Double(max(frameRate, 1)) }
        
        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                strip { ForEach(Page.allCases, id: \.self) { p in choice(p.rawValue, on: page == p) { page = p } } }
                toggle("Show the adjustments", grade.enabled && !differ { $0.isNeutral ? nil : $0.enabled }) { on in edit(on ? "Show Adjustments" : "Hide Adjustments") { $0.enabled = on } }
                    .disabled(everyone.allSatisfy { $0.clip.colorGrade == nil })
                if picker.isPicking { Text(L("Tap a color in the preview")).font(.system(size: 12)).foregroundColor(Color.mdPrimary) }
                switch page {
                case .basic: basic
                case .hsl: hsl
                case .curves: curves
                case .wheels: wheels
                case .mask: mask
                }
                footer
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: importKind == .cube ? [.item] : [.image]) { result in
                guard case .success(let url) = result else { return }
                importKind == .cube ? importCube(url) : matchPicture(url)
            }
            .alert(L("Save as preset"), isPresented: $naming) {
                TextField(L("Name"), text: $presetName)
                Button(L("Cancel"), role: .cancel) {}
                Button(L("OK")) { savePreset() }
            }
            .alert(note ?? "", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) { Button(L("OK"), role: .cancel) {} }
            .onDisappear {
                picker.stopPicking()
                if live != nil {
                    LiveOverrides.shared.clear(clip.id)
                    MaskEditState.shared.refresh?()
                }
            }
        }
        
        // MARK: Changing the clip
        
        /// Do the clips' grades differ in this? nil: this grade has no such value.
        private func differ<V: Equatable>(_ value: (ColorGrade) -> V?) -> Bool { live == nil && mixed { value($0.clip.colorGrade ?? ColorGrade()) } }
        
        /// A drag's unfinished look. `change` is always run on the clip's own grade, so it must give the whole new value.
        private func show(_ change: @escaping (inout ColorGrade) -> Void) { showOn { g, _ in change(&g) } }
        
        /// `change` also gets the panel of the clip it runs on.
        private func showOn(_ change: @escaping (inout ColorGrade, ColorPanel) -> Void) {
            var g = clip.colorGrade ?? ColorGrade()
            change(&g, self)
            live = g
            liveChange = change
            LiveOverrides.shared.set(LiveClipState(properties: clip.videoProperties, keyframes: clip.keyframes, colorGrade: g), for: clip.id)
            MaskEditState.shared.refresh?()
        }
        
        /// The drag ended: what it shows becomes one undo step.
        private func finish(_ name: String) {
            guard live != nil, let change = liveChange else { return }
            live = nil
            liveChange = nil
            LiveOverrides.shared.clear(clip.id)
            editOn(name, change)
            MaskEditState.shared.refresh?()
        }
        
        private func edit(_ name: String, _ change: (inout ColorGrade) -> Void) { editOn(name) { g, _ in change(&g) } }
        
        private func editOn(_ name: String, _ change: (inout ColorGrade, ColorPanel) -> Void) {
            each("Adjust") { p in
                var g = p.clip.colorGrade ?? ColorGrade()
                change(&g, p)
                p.put(name, [p.clip], g)
            }
        }
        
        private func put(_ name: String, _ targets: [Clip], _ made: ColorGrade?) {
            let after = made?.isNeutral == true ? nil : made
            let before = targets.filter { $0.colorGrade != after }.map { ($0, $0.colorGrade) }
            guard !before.isEmpty else { return }
            let changed = onChanged
            for (c, _) in before { c.colorGrade = after }
            commandManager.execute(GenericCommand(description: "\(name): \(clip.clipName)",
                                                  undo: { for (c, g) in before { c.colorGrade = g }; changed() },
                                                  redo: { for (c, _) in before { c.colorGrade = after }; changed() }))
            changed()
        }
        
        // MARK: Basic
        
        @ViewBuilder private var basic: some View {
            let g = grade
            toggle("Auto adjust", g.auto != nil && !differ { $0.auto != nil }) { on in
                if on { automatic("Auto Adjust", .auto, { $0.auto == nil }) { $0.auto = ColorGrade.autoFor($1, amount: 80) } } else { edit("Remove Auto Adjust") { $0.auto = nil } }
            }
            if g.auto != nil { slider("Intensity", 0...100, { $0.auto?[0] }, "Auto Adjust Amount") { $0.auto?[0] = $1 } }
            HStack {
                label("Color match")
                Spacer()
                Menu(L("Pick a picture…")) {
                    Button(L("Import a picture…")) { importKind = .picture; importing = true }
                    ForEach(clips.filter { $0.id != clip.id && ($0.type == .video || $0.type == .image) }, id: \.id) { c in
                        Button(String(format: "%@  (%.1fs)", c.clipName, c.startTime)) { matchClip(c) }
                    }
                }
                .font(.system(size: 12)).tint(Self.accent)
                if g.match != nil { small("Remove") { edit("Remove Color Match") { $0.match = nil } } }
            }
            if g.match != nil { slider("Intensity", 0...100, { $0.match?[0] }, "Color Match Amount") { $0.match?[0] = $1 } }
            toggle("Color correction", g.balance != nil && !differ { $0.balance != nil }) { on in
                if on { automatic("Color Correction", .balance, { $0.balance == nil }) { $0.balance = ColorGrade.balanceFor($1, amount: 80) } } else { edit("Remove Color Correction") { $0.balance = nil } }
            }
            if g.balance != nil { slider("Intensity", 0...100, { $0.balance?[0] }, "Color Correction Amount") { $0.balance?[0] = $1 } }
            toggle("HDR footage to normal colors", g.hdr != nil && !differ { $0.hdr != nil }) { on in
                edit(on ? "Convert HDR" : "Remove HDR Conversion") { if on != ($0.hdr != nil) { $0.hdr = on ? .init() : nil } }
            }
            if let h = g.hdr {
                let kinds = differ { $0.hdr?.from }
                strip {
                    choice("HLG → Rec. 709", on: !kinds && h.from == "hlg") { edit("HDR Color Space") { $0.hdr?.from = "hlg" } }
                    choice("PQ → Rec. 709", on: !kinds && h.from == "pq") { edit("HDR Color Space") { $0.hdr?.from = "pq" } }
                }
                slider("Opacity", 0...100, { $0.hdr?.opacity }, "HDR Opacity") { $0.hdr?.opacity = $1 }
                slider("Peak brightness (nits)", 200...4000, { $0.hdr?.nits }, "HDR Peak Brightness", tick: 20) { $0.hdr?.nits = $1 }
            }
            HStack {
                Text(g.lut.map { "LUT: \(differ { $0.lut?.name ?? "" } ? "-" : $0.name)" } ?? "LUT").font(.system(size: 13)).foregroundColor(.white.opacity(0.85)).lineLimit(1)
                Spacer()
                small("Import .cube…") { importKind = .cube; importing = true }
                if g.lut != nil { small("Remove") { edit("Remove LUT") { $0.lut = nil } } }
            }
            if let l = g.lut {
                slider("Intensity", 0...100, { $0.lut?.amount }, "LUT Intensity") { $0.lut?.amount = $1 }
                toggle("Protect skin tone", l.protectSkin && !differ { $0.lut?.protectSkin }) { on in edit("Protect Skin Tone") { $0.lut?.protectSkin = on } }
            }
            ForEach(ColorGrade.Slider.allCases, id: \.self) { keyed($0) }
        }
        
        private func keyed(_ s: ColorGrade.Slider) -> some View {
            let g = grade
            return VStack(spacing: 2) {
                HStack {
                    label(s.title)
                    Spacer()
                    if g.get(s) != 0 || g.isKeyed(s) || everyone.contains(where: { $0.own.get(s) != 0 || $0.own.isKeyed(s) }) {
                        Button { edit("Reset \(s.title)") { $0.reset(s) } } label: { Image(systemName: "arrow.counterclockwise").font(.system(size: 12)) }
                            .foregroundColor(.white.opacity(0.7)).frame(width: 30, height: 24)
                            .accessibilityLabel(L("Reset") + " " + L(s.title))
                    }
                }
                HStack {
                    // each clip at its own time; one of several with keyframes takes part only under the playhead
                    ruler(s.lowest...100, g.at(s, local), live == nil && mixed { $0.own.at(s, $0.local) }, "Change \(s.title)", name: s.title) { g, v, p in
                        if p.isRunning, g.isKeyed(s), !p.inside { return }
                        g.change(s, p.local, v, near: p.near)
                    }
                    KeyDiamond(mode: keyMode { $0.keyMode(s) }, enabled: anyInside) {
                        toggleKeys("\(s.title) Keyframe", { $0.keyMode(s) }) { p in
                            var g = p.own
                            if let i = g.keyAt(s, p.local, near: p.near) { g.removeKey(s, i) } else { g.putKey(s, p.local, g.at(s, p.local), near: p.near) }
                            p.put("\(s.title) Keyframe", [p.clip], g)
                        }
                    }
                }
            }
        }
        
        private var own: ColorGrade { clip.colorGrade ?? ColorGrade() }
        
        private func keyMode(_ s: ColorGrade.Slider) -> KeyDiamond.Mode? {
            let g = live ?? own
            return g.keyAt(s, local, near: near) != nil ? .onKey : g.isKeyed(s) ? .animated : .off
        }
        
        // MARK: Pictures to look at
        
        /// Makes one of the automatic settings from what each clip shows at the playhead (its middle when the playhead is elsewhere).
        private func automatic(_ name: String, _ step: ColorGrade.Step, _ wanted: @escaping (ColorGrade) -> Bool = { _ in true },
                               _ make: @escaping (inout ColorGrade, [SIMD3<Float>]) -> Void) {
            let panels = everyone.filter { wanted($0.own) }
            Task { @MainActor in
                var seen: [UUID: [SIMD3<Float>]] = [:]
                for p in panels {
                    seen[p.clip.id] = await ColorPictures.pixels(of: p.clip, at: p.inside || !several ? p.local : Double(p.clip.duration) / 2, projectPath: projectPath)
                }
                guard !seen.isEmpty else { note = L("This clip's picture could not be read."); return }
                editOn(name) { g, p in
                    if let picture = seen[p.clip.id] { let before = g.before(step, picture); make(&g, before) }
                }
            }
        }
        
        private func matchClip(_ other: Clip) {
            let t = playhead - other.startTime, at = t >= 0 && t <= other.duration ? Double(t) : Double(other.duration) / 2
            match { await ColorPictures.pixels(of: other, at: at, projectPath: projectPath) }
        }
        
        private func matchPicture(_ url: URL) {
            match {
                let open = url.startAccessingSecurityScopedResource()
                defer { if open { url.stopAccessingSecurityScopedResource() } }
                return ColorPictures.pixels(ofPicture: url)
            }
        }
        
        private func match(_ look: @escaping () async -> [SIMD3<Float>]?) {
            Task { @MainActor in
                guard let wanted = await look() else { note = L("This clip's picture could not be read."); return }
                automatic("Color Match", .match) { $0.match = ColorGrade.matchFor($1, wanted, amount: 80) }
            }
        }
        
        private func importCube(_ url: URL) {
            Task { @MainActor in
                let made = await Task.detached { () -> ColorGrade.Lut? in
                    let open = url.startAccessingSecurityScopedResource()
                    defer { if open { url.stopAccessingSecurityScopedResource() } }
                    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 40_000_000, let data = try? Data(contentsOf: url) else { return nil }
                    return ColorGrade.readCube(name: url.deletingPathExtension().lastPathComponent, text: String(decoding: data, as: UTF8.self))
                }.value
                if let made { edit("Import LUT") { $0.lut = made } } else { note = L("This file is not a .cube LUT.") }
            }
        }
        
        /// Waits for a tap on the preview; gives the clip's own colour there.
        private func pick(_ take: @escaping (SIMD3<Float>) -> Void) {
            let target = clip, path = projectPath, at = Float(local)
            picker.targetClipID = clip.id
            picker.onSample = { uv in
                ChromaSampler.sample(clip: target, projectPath: path, localTime: at, at: uv) { rgb in
                    ChromaEditState.shared.stopPicking()
                    if let rgb { take(SIMD3(rgb.r, rgb.g, rgb.b)) }
                }
            }
            picker.isPicking = true
        }
        
        // MARK: HSL
        
        @ViewBuilder private var hsl: some View {
            strip {
                ForEach(0..<8, id: \.self) { i in
                    Circle().fill(Self.hues[i]).frame(width: 28, height: 28)
                        .overlay(Circle().stroke(Color.white, lineWidth: i == hue ? 3 : 0))
                        .padding(3).contentShape(Rectangle()).onTapGesture { hue = i }
                        .accessibilityAddTraits(i == hue ? [.isButton, .isSelected] : .isButton)
                }
                pickButton {
                    pick { c in
                        let top = c.max(), d = top - c.min()
                        guard d > 0.001 else { return }
                        let h = (top == c.x ? (c.y - c.z) / d : top == c.y ? 2 + (c.z - c.x) / d : 4 + (c.x - c.y) / d) * 60
                        let places = ColorGrade.hueAt + [360], turned = h < 0 ? h + 360 : h
                        hue = (places.indices.min { abs(places[$0] - turned) < abs(places[$1] - turned) } ?? 0) % 8
                    }
                }
            }
            let picked = hue
            ForEach(Array(["Hue", "Saturation", "Brightness"].enumerated()), id: \.offset) { i, name in
                slider(name, -100...100, { $0.hsl?[picked * 3 + i] ?? 0 }, "HSL \(name)") {
                    if $0.hsl == nil { $0.hsl = [Float](repeating: 0, count: 24) }
                    $0.hsl?[picked * 3 + i] = $1
                }
            }
            strip {
                small("Reset this color") { edit("Reset HSL Color") { for i in 0..<3 { $0.hsl?[picked * 3 + i] = 0 } } }
                small("Reset all") { edit("Reset HSL") { $0.hsl = nil } }
            }
        }
        
        // MARK: Curves
        
        private static func points(_ g: ColorGrade?, _ channel: Int) -> [Float] {
            guard let c = g?.curves, channel < c.count, c[channel].count >= 4 else { return [0, 0, 1, 1] }
            return c[channel]
        }
        
        private static func setPoints(_ g: inout ColorGrade, _ channel: Int, _ p: [Float]) {
            var c = (g.curves ?? []) + [[], [], [], []]
            c = Array(c.prefix(4))
            c[channel] = p == [0, 0, 1, 1] ? [] : p
            g.curves = c.allSatisfy(\.isEmpty) ? nil : c
        }
        
        /// Adds a point; its index, or nil when it would sit on another one.
        private static func insert(_ p: inout [Float], _ x: Float, _ y: Float) -> Int? {
            let n = p.count / 2, at = (0..<n).first { p[$0 * 2] >= x } ?? n
            if n >= 16 || (at < n && p[at * 2] - x < 0.02) || (at > 0 && x - p[at * 2 - 2] < 0.02) { return nil }
            p.insert(contentsOf: [x, y], at: at * 2)
            return at
        }
        
        @ViewBuilder private var curves: some View {
            strip { ForEach(0..<4, id: \.self) { i in choice(Self.channels[i].0, on: channel == i) { channel = i; point = nil } } }
            if differ({ Self.points($0, channel) }) { SeveralDifferNote() }
            graph.frame(width: 200, height: 200).frame(maxWidth: .infinity)
            Text(L("Tap to add a point, double-tap one to delete it.")).font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
            strip {
                pickButton {
                    let c = channel
                    pick { rgb in
                        var p = Self.points(clip.colorGrade, c)
                        let tone = c == 0 ? 0.299 * rgb.x + 0.587 * rgb.y + 0.114 * rgb.z : rgb[c - 1]
                        guard let y = ColorGrade.curveTable(p, 256)?[Int((tone * 255).rounded())], let at = Self.insert(&p, tone, y) else { return }
                        point = at
                        edit("Add Curve Point") { Self.setPoints(&$0, c, p) }
                    }
                }
                small("Delete point") { if let point { deletePoint(point) } }
                    .disabled(!((point ?? 0) > 0 && (point ?? 0) < Self.points(grade, channel).count / 2 - 1))
                small("Reset") { point = nil; edit("Reset Curve") { Self.setPoints(&$0, channel, []) } }
                small("Reset all") { point = nil; edit("Reset Curves") { $0.curves = nil } }
            }
        }
        
        private func deletePoint(_ i: Int) {
            var p = Self.points(clip.colorGrade, channel)
            guard i > 0, i < p.count / 2 - 1 else { return }
            p.removeSubrange((i * 2)...(i * 2 + 1))
            point = nil
            edit("Delete Curve Point") { Self.setPoints(&$0, channel, p) }
        }
        
        private var graph: some View {
            let pts = Self.points(grade, channel), color = Self.channels[channel].1
            return GeometryReader { geo in
                let pad: CGFloat = 12, side = geo.size.width - 2 * pad
                let spot: (Float, Float) -> CGPoint = { CGPoint(x: pad + CGFloat($0) * side, y: pad + CGFloat(1 - $1) * side) }
                Canvas { g, size in
                    g.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 10), with: .color(Self.dark))
                    g.stroke(Path { p in
                        for i in 0...4 {
                            let v = Float(i) / 4
                            p.move(to: spot(v, 0)); p.addLine(to: spot(v, 1))
                            p.move(to: spot(0, v)); p.addLine(to: spot(1, v))
                        }
                        p.move(to: spot(0, 0)); p.addLine(to: spot(1, 1))
                    }, with: .color(.gray.opacity(0.3)), lineWidth: 1)
                    if let t = ColorGrade.curveTable(pts, 128) {
                        g.stroke(Path { p in for (i, y) in t.enumerated() { let at = spot(Float(i) / 127, y); i == 0 ? p.move(to: at) : p.addLine(to: at) } },
                                 with: .color(color), lineWidth: 2)
                    }
                    for i in 0..<(pts.count / 2) {
                        let c = spot(pts[i * 2], pts[i * 2 + 1]), r: CGFloat = i == point ? 8 : 6
                        let dot = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
                        g.fill(dot, with: .color(i == point ? Self.accent : color))
                        g.stroke(dot, with: .color(.white), lineWidth: 1.5)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    let x = Float(min(max((v.location.x - pad) / side, 0), 1)), y = Float(min(max(1 - (v.location.y - pad) / side, 0), 1))
                    if live == nil {
                        var p = Self.points(clip.colorGrade, channel)
                        let nearest = (0..<(p.count / 2)).map { i -> (Int, CGFloat) in
                            let c = spot(p[i * 2], p[i * 2 + 1])
                            return (i, hypot(c.x - v.startLocation.x, c.y - v.startLocation.y))
                        }.min { $0.1 < $1.1 }
                        let hit = nearest.flatMap { $0.1 < 26 ? $0.0 : nil }
                        if hit != point { lastTap = .distantPast }
                        moved = false
                        newPoint = hit == nil
                        point = hit ?? Self.insert(&p, x, y)
                        show { Self.setPoints(&$0, channel, p) }
                        return
                    }
                    guard let i = point, moved || hypot(v.translation.width, v.translation.height) > 5 else { return }
                    moved = true
                    var p = Self.points(live, channel)
                    guard i < p.count / 2 else { return }
                    let low = i == 0 ? 0 : p[i * 2 - 2] + 0.02, high = i == p.count / 2 - 1 ? 1 : p[i * 2 + 2] - 0.02
                    p[i * 2] = max(low, min(high, x))
                    p[i * 2 + 1] = y
                    show { Self.setPoints(&$0, channel, p) }
                }.onEnded { _ in
                    let again = !moved && !newPoint && point != nil && Date().timeIntervalSince(lastTap) < 0.35
                    lastTap = moved || newPoint || again ? .distantPast : Date()
                    finish(newPoint ? "Add Curve Point" : "Change Curve")
                    if again, let point { deletePoint(point) }
                })
            }
        }
        
        // MARK: Colour wheels
        
        @ViewBuilder private var wheels: some View {
            let log = logWheels
            strip {
                choice("Primary", on: !log) { logWheels = false }
                choice("Log", on: log) { logWheels = true }
            }
            let names = log ? ["Shadows", "Middle tone", "Highlights", "Offset"] : ["Shadows", "Middle grey", "Tint", "Offset"]
            if differ({ (log ? $0.log : $0.primary) ?? [Float](repeating: 0, count: 16) }) { SeveralDifferNote() }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                ForEach(0..<4, id: \.self) { i in wheel(names[i], i, log) }
            }
            slider("Intensity", 0...100, { $0.wheels }, "Color Wheel Intensity") { $0.wheels = $1 }
            small("Reset all") { edit("Reset Color Wheels") { if log { $0.log = nil } else { $0.primary = nil } } }
        }
        
        private func wheel(_ name: String, _ index: Int, _ log: Bool) -> some View {
            let all = (log ? grade.log : grade.primary) ?? [Float](repeating: 0, count: 16)
            let v = Array(all[(index * 4)..<(index * 4 + 4)])
            let set: (inout ColorGrade, [Float], Int) -> Void = { g, n, from in
                var a = (log ? g.log : g.primary) ?? [Float](repeating: 0, count: 16)
                a.replaceSubrange((index * 4 + from)..<(index * 4 + from + n.count), with: n)
                if log { g.log = a } else { g.primary = a }
            }
            return VStack(spacing: 6) {
                label(name)
                ColorWheel(rgb: v) { rgb in show { set(&$0, rgb, 0) } } done: { finish("Color Wheel") }
                    .frame(width: 124, height: 124)
                RulerSlider(value: Binding(get: { v[3] * 100 }, set: { n in show { set(&$0, [n.rounded() / 100], 3) } }),
                            range: -100...100, onEditingEnded: { finish("Color Wheel Brightness") })
                    .accessibilityLabel(L("Brightness"))
                Text(String(format: "%.2f  %.2f  %.2f", v[0], v[1], v[2])).font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.7))
                small("Reset") { edit("Reset Color Wheel") { set(&$0, [0, 0, 0, 0], 0) } }
            }
        }
        
        /// Red to the right, green and blue a third of a turn on each: how far the dot is pushed is how strong the colour is.
        private struct ColorWheel: View {
            let rgb: [Float]
            let moving: ([Float]) -> Void
            let done: () -> Void
            
            private func cross(_ mid: CGFloat) -> Path {
                Path { p in
                    p.move(to: CGPoint(x: mid - 6, y: mid)); p.addLine(to: CGPoint(x: mid + 6, y: mid))
                    p.move(to: CGPoint(x: mid, y: mid - 6)); p.addLine(to: CGPoint(x: mid, y: mid + 6))
                }
            }
            
            private func dot(_ mid: CGFloat, _ reach: CGFloat) -> CGPoint {
                let x = (2 * rgb[0] - rgb[1] - rgb[2]) / 3, y = (rgb[1] - rgb[2]) / Float(3).squareRoot()
                return CGPoint(x: mid + CGFloat(x) * reach, y: mid - CGFloat(y) * reach)
            }
            
            var body: some View {
                GeometryReader { geo in
                    let mid = geo.size.width / 2, reach = mid - 16
                    ZStack {
                        Circle().fill(ColorPanel.dark)
                        Circle().strokeBorder(AngularGradient(colors: [.red, Color(hex: "#FF00FF"), .blue, .cyan, .green, .yellow, .red], center: .center), lineWidth: 6)
                        cross(mid).stroke(Color.gray, lineWidth: 1)
                        Circle().fill(Color.white).overlay(Circle().stroke(ColorPanel.accent, lineWidth: 2)).frame(width: 14, height: 14)
                            .position(dot(mid, reach))
                    }
                    .contentShape(Circle())
                    .gesture(DragGesture(minimumDistance: 2).onChanged { v in
                        var x = Double((v.location.x - mid) / reach), y = Double((mid - v.location.y) / reach)
                        let far = hypot(x, y)
                        if far > 1 { x /= far; y /= far }
                        if far < 0.06 { x = 0; y = 0 }      // easy to hit the middle again
                        let side = y * 3.0.squareRoot() / 2
                        moving([Float(x), Float(-x / 2 + side), Float(-x / 2 - side)])
                    }.onEnded { _ in done() })
                }
            }
        }
        
        // MARK: Mask
        
        @ViewBuilder private var mask: some View {
            let m = grade.mask, kinds = differ { $0.mask?.kind ?? 0 }
            Text(L("The adjustments show only inside the mask.")).font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
            strip {
                choice("None", on: !kinds && m == nil) { edit("Remove Adjust Mask") { $0.mask = nil } }
                ForEach(Array(["Linear", "Mirror", "Circle", "Rectangle"].enumerated()), id: \.offset) { i, name in
                    choice(name, on: !kinds && m?.kind == i + 1) {
                        edit("Adjust Mask") { g in
                            if g.mask == nil { g.mask = .init() }
                            g.mask?.type = ColorGrade.Mask.types[i]
                        }
                    }
                }
            }
            if let m {
                slider("Position X", 0...100, { $0.mask.map { $0.x * 100 } }, "Adjust Mask Position") { $0.mask?.x = $1 / 100 }
                slider("Position Y", 0...100, { $0.mask.map { $0.y * 100 } }, "Adjust Mask Position") { $0.mask?.y = $1 / 100 }
                if m.kind >= 3 { slider("Width", 1...200, { $0.mask.map { $0.w * 100 } }, "Adjust Mask Size") { $0.mask?.w = $1 / 100 } }
                if m.kind >= 2 { slider("Height", 1...200, { $0.mask.map { $0.h * 100 } }, "Adjust Mask Size") { $0.mask?.h = $1 / 100 } }
                slider("Rotation", -180...180, { $0.mask?.rotation }, "Adjust Mask Rotation") { $0.mask?.rotation = $1 }
                slider("Feather", 0...100, { $0.mask?.feather }, "Adjust Mask Feather") { $0.mask?.feather = $1 }
                toggle("Invert", m.invert && !differ { $0.mask?.invert }) { on in edit("Invert Adjust Mask") { $0.mask?.invert = on } }
            }
        }
        
        // MARK: Apply to all, presets
        
        private var footer: some View {
            VStack(spacing: 10) {
                Divider().overlay(Color.white.opacity(0.2))
                strip {
                    if !several { small("Apply to all") { put("Apply Adjustments To All", clips.filter { $0.type == .video || $0.type == .image }, clip.colorGrade) }.disabled(clip.colorGrade == nil) }      // whose would it be?
                    small("Save as preset") { presetName = ""; naming = true }.disabled(clip.colorGrade == nil)
                    Menu(L("Presets")) {
                        ForEach(presets, id: \.self) { url in
                            Menu(url.deletingPathExtension().lastPathComponent) {
                                Button(L("Apply")) {
                                    if let g = ColorPresets.read(url) { put("Preset", [clip] + peers, g) } else { note = L("This preset could not be read.") }
                                }
                                Button(L("Delete"), role: .destructive) { try? FileManager.default.removeItem(at: url); presets = ColorPresets.all() }
                            }
                        }
                    }
                    .font(.system(size: 12)).buttonStyle(.bordered).tint(Self.accent).disabled(presets.isEmpty)
                    small("Reset all adjustments") { put("Reset Adjustments", [clip] + peers, nil) }.disabled(everyone.allSatisfy { $0.clip.colorGrade == nil })
                }
            }
        }
        
        private func savePreset() {
            let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, let g = clip.colorGrade else { return }
            if !ColorPresets.save(g.frozen(at: local), name: name) { note = L("The preset could not be saved.") }
            presets = ColorPresets.all()
        }
        
        // MARK: Rows
        
        private func slider(_ name: String, _ range: ClosedRange<Float>, _ value: @escaping (ColorGrade) -> Float?, _ undo: String, tick: Float = 1,
                            _ set: @escaping (inout ColorGrade, Float) -> Void) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                label(name)
                ruler(range, value(grade) ?? 0, differ(value), undo, name: name, tick: tick) { g, v, _ in if value(g) != nil { set(&g, v) } }
            }
        }
        
        private func ruler(_ range: ClosedRange<Float>, _ value: Float, _ mixed: Bool, _ undo: String, name: String, tick: Float = 1,
                           _ set: @escaping (inout ColorGrade, Float, ColorPanel) -> Void) -> some View {
            HStack {
                RulerSlider(value: Binding(get: { value }, set: { v in showOn { set(&$0, v.rounded(), $1) } }), range: range, unitsPerTick: tick,
                            onEditingEnded: { finish(undo) })
                    .accessibilityLabel(L(name))
                    .accessibilityValue(String(Int(value.rounded())))
                NumberField(label: "", value: Binding(get: { value.rounded() }, set: { v in
                    editOn(undo) { set(&$0, max(range.lowerBound, min(range.upperBound, v.rounded())), $1) }
                }), mixed: mixed)
                .frame(width: 60)
            }
        }
        
        private func toggle(_ name: String, _ on: Bool, _ change: @escaping (Bool) -> Void) -> some View {
            Toggle(L(name), isOn: Binding(get: { on }, set: change)).font(.system(size: 13)).foregroundColor(.white).tint(Color.mdPrimary)
        }
        
        private func label(_ name: String) -> some View { Text(L(name)).font(.system(size: 13)).foregroundColor(.white.opacity(0.85)) }
        
        private func choice(_ name: String, on: Bool, _ action: @escaping () -> Void) -> some View {
            Button { if !on { action() } } label: {
                Text(L(name)).font(.system(size: 12, weight: on ? .semibold : .regular)).foregroundColor(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Capsule().fill(on ? Self.accent : Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
        }
        
        private func small(_ name: String, _ action: @escaping () -> Void) -> some View {
            Button(L(name), action: action).font(.system(size: 12)).buttonStyle(.bordered).tint(Self.accent)
        }
        
        private func pickButton(_ action: @escaping () -> Void) -> some View {
            Button { picker.isPicking ? picker.stopPicking() : action() } label: { Label(L("Pick"), systemImage: "eyedropper") }
                .font(.system(size: 12)).buttonStyle(.bordered).tint(picker.isPicking ? Color.mdPrimary : Self.accent)
        }
        
        private func strip<V: View>(@ViewBuilder _ content: () -> V) -> some View {
            ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 6) { content() } }
        }
    }
}

/// Small copies of what clips show, for the automatic adjustments.
private enum ColorPictures {
    static func pixels(of clip: EditingView.Clip, at local: Double, projectPath: String) async -> [SIMD3<Float>]? {
        let url = clip.mediaURL(projectPath: projectPath)
        if clip.type == .image { return pixels(ofPicture: url) }
        let offset = clip.timeMap.sourceOffset(atLocal: max(0, local))
        let source = clip.isReverse && clip.reversedCopy != nil ? Double(clip.originalDuration - clip.endClipTrim) - offset : Double(clip.startClipTrim) + offset
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        guard let (picture, _) = try? await generator.image(at: CMTime(seconds: max(0, source), preferredTimescale: 600)) else { return nil }
        return pixels(picture)
    }
    
    static func pixels(ofPicture url: URL) -> [SIMD3<Float>]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                            kCGImageSourceThumbnailMaxPixelSize: 240] as CFDictionary) else { return nil }
        return pixels(picture)
    }
    
    private static func pixels(_ picture: CGImage) -> [SIMD3<Float>]? {
        let w = picture.width, h = picture.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = data.withUnsafeMutableBytes { p -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(w * h)
        for i in stride(from: 0, to: data.count, by: 4) where data[i + 3] > 127 {       // what can't be seen has no say
            out.append(SIMD3(Float(data[i]), Float(data[i + 1]), Float(data[i + 2])) / Float(data[i + 3]))
        }
        return out.isEmpty ? nil : out
    }
}

/// The user's own looks: one JSON file each, the same content as on Android and desktop.
private enum ColorPresets {
    private static var folder: URL { URL.applicationSupportDirectory.appendingPathComponent("color-presets") }
    
    static func all() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    
    static func read(_ url: URL) -> ColorGrade? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ColorGrade.self, from: $0) } }
    
    static func save(_ grade: ColorGrade, name: String) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(grade).write(to: folder.appendingPathComponent(safeExportFileName(name) + ".json"), options: .atomic)
            return true
        } catch { return false }
    }
}
