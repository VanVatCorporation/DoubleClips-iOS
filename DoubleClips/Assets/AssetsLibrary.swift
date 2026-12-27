import Foundation
import AVFoundation
import CoreText
import ImageIO
import UIKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - What a downloaded asset becomes
//
//   effect  -> installed (Application Support/assets/effects/<id>.json) and registered at every launch, like a built-in effect style
//   pack    -> an animation pack, through the same strict installer as Settings > Animation packs
//   font    -> copied into a project's Fonts folder (registered, listed by the text editor)
//   video / image / audio -> copied into a project's Clips folder (Project Files)
//
// Everything downloaded is untrusted: effects and packs go through their normal parsers (which validate everything and register nothing when
// a file is bad), fonts through the font check, and nothing is run.

struct AssetInstallError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum AssetLibrary {

    private static var effectsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("assets", isDirectory: true).appendingPathComponent("effects", isDirectory: true)
    }

    /// Installs a downloaded effect style; returns its name.
    static func installEffect(from file: URL) throws -> String {
        let data = try Data(contentsOf: file)
        guard data.count <= 256 * 1024 else { throw AssetInstallError(L("This effect file is too big.")) }
        guard let text = String(data: data, encoding: .utf8) else { throw AssetInstallError(L("This isn't an effect file.")) }
        let style = try EffectStyleLoader.parse(text, source: "community asset")
        let target = effectsDirectory.appendingPathComponent("\(style.id).json")
        // An id that is a built-in effect (or came from somewhere else) is never replaced by a download.
        if EffectStyleLoader.get(style.id) != nil, !FileManager.default.fileExists(atPath: target.path) {
            throw AssetInstallError(L("An effect with this id already exists."))
        }
        try FileManager.default.createDirectory(at: effectsDirectory, withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        try EffectStyleLoader.register(text, source: "community asset")
        return style.name
    }

    /// Registers the installed effects (called once the built-in ones are loaded). Returns one line per bad file.
    @discardableResult
    static func loadInstalledEffects() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: effectsDirectory.path) else { return [] }
        var problems: [String] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            do {
                let text = try String(contentsOf: effectsDirectory.appendingPathComponent(name), encoding: .utf8)
                try EffectStyleLoader.register(text, source: "community asset")
            } catch {
                problems.append("installed effect \(name): \(error.localizedDescription)")
            }
        }
        return problems
    }

    /// Installs an animation pack (zip); returns its name.
    static func installPack(from file: URL) throws -> String {
        try ClipAnimationStore.importPack(from: file).pack.name
    }

    /// Installs a downloaded shared package (animations, effects, transitions, text animations); returns its name.
    static func installPackage(from file: URL) throws -> String {
        if file.pathExtension.lowercased() == "zip" {   // a bundle from a package project
            ClipAnimationStore.loadAll()
            return try SharedPackage.install(try CreatorProject.readBundlePackage(file)).name
        }
        let data = try Data(contentsOf: file)
        guard data.count <= SharedPackage.maxChars * 2 else { throw AssetInstallError(L("This package file is too big.")) }
        guard let text = String(data: data, encoding: .utf8) else { throw AssetInstallError(L("This isn't a package file.")) }
        ClipAnimationStore.loadAll()    // built-ins and installed packs must be known first
        return try SharedPackage.install(text).name
    }

    /// Copies the file into the project: fonts into Fonts (and registers them), media into Clips. Returns what to tell the user.
    static func add(_ file: URL, kind: AssetKind, to project: ProjectData) throws -> String {
        switch kind {
        case .font:
            let faces = try ProjectFonts.importFont(from: file, projectPath: project.projectPath)
            return faces.first?.title ?? file.lastPathComponent
        case .video, .image, .audio:
            let dir = IOHelper.combinePath(project.projectPath, Constants.DEFAULT_CLIP_DIRECTORY)
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let base = file.deletingPathExtension().lastPathComponent, ext = file.pathExtension
            var name = file.lastPathComponent
            var n = 1
            while FileManager.default.fileExists(atPath: IOHelper.combinePath(dir, name)) {
                name = "\(base) (\(n)).\(ext)"
                n += 1
            }
            try FileManager.default.copyItem(at: file, to: URL(fileURLWithPath: IOHelper.combinePath(dir, name)))
            return name
        case .effect, .pack, .package, .preset, .folder, .collection:
            throw AssetInstallError(L("This kind is installed in the app, not added to a project."))
        }
    }

    /// Makes `Clips/<name>` for a folder asset (a taken name gets "(1)") and returns its path inside Clips.
    static func beginFolder(named name: String, in project: ProjectData) throws -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var clean = name.components(separatedBy: forbidden).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix(".") { clean.removeFirst() }
        if clean.isEmpty { clean = "Folder" }
        let clips = try ProjectLibrary.directory(project.projectPath, folder: "", create: true)
        let unique = ProjectLibrary.uniqueName(clean, in: clips)
        try FileManager.default.createDirectory(at: clips.appendingPathComponent(unique, isDirectory: true), withIntermediateDirectories: true)
        return unique
    }

    /// Creates a (possibly empty) sub-folder of a folder asset under `root`. The path comes from the server, so it is checked.
    static func addFolderEntry(path: String, root: String, to project: ProjectData) throws {
        guard ProjectLibrary.isSafeFolder(path), !path.isEmpty else { throw AssetInstallError(L("This folder has a name the app can't use.")) }
        _ = try ProjectLibrary.directory(project.projectPath, folder: ProjectLibrary.join(root, path), create: true)
    }

    /// Moves a downloaded file of a folder asset to `Clips/<root>/<path>`. Returns its path inside Clips.
    @discardableResult
    static func addFolderFile(_ file: URL, path: String, root: String, to project: ProjectData) throws -> String {
        let folder = ProjectLibrary.join(root, ProjectLibrary.parentFolder(of: path))
        let leaf = (path as NSString).lastPathComponent
        guard ProjectLibrary.isSafeFolder(path), !leaf.isEmpty, MediaKind(pathExtension: (leaf as NSString).pathExtension) != .other else {
            throw AssetInstallError(L("This folder has a name the app can't use."))
        }
        let directory = try ProjectLibrary.directory(project.projectPath, folder: folder, create: true)
        let unique = ProjectLibrary.uniqueName(leaf, in: directory)
        let target = directory.appendingPathComponent(unique)
        do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: file, to: target)
        } catch {
            throw AssetInstallError(error.localizedDescription)
        }
        return ProjectLibrary.join(folder, unique)
    }

    /// Every project on this phone, newest first (what the project picker lists).
    static func projects() -> [ProjectData] {
        IOHelper.createEmptyDirectories(Constants.DEFAULT_PROJECT_DIRECTORY)
        var list: [ProjectData] = []
        for dir in IOHelper.listFiles(Constants.DEFAULT_PROJECT_DIRECTORY, options: .directories) {
            if let data = ProjectData.loadProperties(from: dir.path) { list.append(data) }
        }
        return list.sorted { $0.projectTimestamp > $1.projectTimestamp }
    }
}

// MARK: - The small preview picture sent with a post

/// A JPEG of at most 200 KB that stands for the asset in the tab: the image itself, a frame of a video, a sample line in a font.
/// Nil for kinds without a picture (the tab then shows the kind's icon).
enum AssetPreviewMaker {
    static let maxBytes = 200_000

    static func jpeg(for file: URL, kind: AssetKind) async -> Data? {
        switch kind {
        case .image: return encode(downsample(file, edge: 640))
        case .video: return encode(await videoFrame(file))
        case .font: return encode(fontSample(file))
        case .package: return jpegForPackage((try? String(contentsOf: file, encoding: .utf8)) ?? "")
        case .preset: return (try? ClipPresetLibrary.read(file)).flatMap { encode(presetCard($0)) }
        case .audio, .effect, .pack, .folder, .collection: return nil
        }
    }

    /// The preview picture of a package (or a package project's draft): a card with its name and what it holds. Nil when the text isn't a package.
    static func jpegForPackage(_ json: String) -> Data? { encode(packageCard(json)) }

    private static func packageCard(_ json: String) -> CGImage? {
        guard let name = try? CreatorProject.meta(json, "name"), let items = try? CreatorProject.items(json) else { return nil }
        let author = (try? CreatorProject.meta(json, "author")) ?? ""
        let labels = ["animation", "effect", "transition", "text animation"]
        var what: [String] = []
        for (i, section) in CreatorProject.sections.enumerated() {
            let n = items.filter { $0.section == section }.count
            if n > 0 { what.append("\(n) \(labels[i])" + (n == 1 ? "" : "s")) }
        }
        let names = String(items.map { $0.name }.filter { !$0.isEmpty }.joined(separator: ", ").prefix(90))
        let size = CGSize(width: 640, height: 360)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            let colors = [UIColor(red: 38/255, green: 32/255, blue: 92/255, alpha: 1).cgColor,
                          UIColor(red: 168/255, green: 62/255, blue: 140/255, alpha: 1).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            UIColor(white: 1, alpha: 0.16).setFill()
            UIBezierPath(roundedRect: CGRect(x: 36, y: 36, width: 88, height: 88), cornerRadius: 24).fill()
            func draw(_ text: String, y: CGFloat, size fontSize: CGFloat, weight: UIFont.Weight, alpha: CGFloat, x: CGFloat = 36) {
                let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: fontSize, weight: weight),
                                                                 .foregroundColor: UIColor(white: 1, alpha: alpha)]
                var t = text
                while t.count > 1, (t as NSString).size(withAttributes: attributes).width > size.width - 72 { t.removeLast() }
                if t != text { t += "…" }
                (t as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attributes)
            }
            draw("{ }", y: 48, size: 54, weight: .bold, alpha: 1, x: 54)
            draw(name.isEmpty ? "Package" : name, y: 142, size: 40, weight: .bold, alpha: 1)
            draw(what.joined(separator: "  ·  "), y: 202, size: 24, weight: .regular, alpha: 0.82)
            draw(names, y: 252, size: 20, weight: .regular, alpha: 0.66)
            if !author.isEmpty { draw("by \(author)", y: 288, size: 20, weight: .regular, alpha: 0.66) }
        }
        return image.cgImage
    }

    /// A clip preset's card: the words of its text in their colour (else its name), and what it holds.
    private static func presetCard(_ preset: ClipPreset) -> CGImage? {
        let size = CGSize(width: 640, height: 360)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let dark = preset.hasDarkWords      // dark words: a light card
            let colors = [dark ? UIColor(red: 244/255, green: 246/255, blue: 250/255, alpha: 1).cgColor : UIColor(red: 20/255, green: 28/255, blue: 48/255, alpha: 1).cgColor,
                          dark ? UIColor(red: 176/255, green: 214/255, blue: 222/255, alpha: 1).cgColor : UIColor(red: 30/255, green: 112/255, blue: 128/255, alpha: 1).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let words = preset.words.split(separator: "\n").first.map(String.init) ?? ""
            let centred = NSMutableParagraphStyle()
            centred.alignment = .center
            centred.lineBreakMode = .byTruncatingTail
            let title = (words.isEmpty ? preset.name : words) as NSString
            let wide = title.size(withAttributes: [.font: UIFont.systemFont(ofSize: 64, weight: .bold)]).width
            let font = UIFont.systemFont(ofSize: wide > size.width - 72 ? max(28, 64 * (size.width - 72) / wide) : 64, weight: .bold)
            title.draw(in: CGRect(x: 36, y: 168 - font.lineHeight / 2, width: size.width - 72, height: font.lineHeight), withAttributes: [
                .font: font, .paragraphStyle: centred, .foregroundColor: preset.wordsColor.isEmpty ? UIColor.white : UIColor(Color(hex: preset.wordsColor))])
            let n = preset.clips.count
            (L("Clip preset") + "  ·  " + (n == 1 ? L("1 clip") : Lf("%d clips", n)) + String(format: "  ·  %.1fs", preset.seconds) as NSString)
                .draw(at: CGPoint(x: 36, y: 292), withAttributes: [.font: UIFont.systemFont(ofSize: 24), .foregroundColor: dark ? UIColor(white: 0, alpha: 0.65) : UIColor(white: 1, alpha: 0.8)])
        }.cgImage
    }

    /// A picture the user picked (from Photos), shrunk to fit.
    static func jpeg(from image: UIImage) -> Data? { encode(image.cgImage.map { shrink($0, edge: 640) } ?? nil) }

    private static func downsample(_ url: URL, edge: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ] as CFDictionary)
    }

    private static func shrink(_ image: CGImage, edge: CGFloat) -> CGImage? {
        let scale = min(1, edge / CGFloat(max(image.width, image.height)))
        let w = max(1, Int(CGFloat(image.width) * scale)), h = max(1, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    private static func videoFrame(_ url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        let at = CMTime(seconds: seconds.isFinite && seconds > 0 ? min(1, seconds / 10) : 0, preferredTimescale: 600)
        return try? await generator.image(at: at).image
    }

    /// "Aa Bb Cc / 0123456789" in the font on a plain card.
    private static func fontSample(_ url: URL) -> CGImage? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor], let first = descriptors.first else { return nil }
        var error: Unmanaged<CFError>?
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)      // "already registered" is fine
        error?.release()
        guard let name = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String else { return nil }
        let size = CGSize(width: 640, height: 360)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor(white: 0.97, alpha: 1).setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            let big = UIFont(name: name, size: 120) ?? .systemFont(ofSize: 120)
            let small = UIFont(name: name, size: 44) ?? .systemFont(ofSize: 44)
            ("Aa Bb" as NSString).draw(at: CGPoint(x: 36, y: 40), withAttributes: [.font: big, .foregroundColor: UIColor.black])
            ("0123456789 ABC xyz" as NSString).draw(at: CGPoint(x: 36, y: 240), withAttributes: [.font: small, .foregroundColor: UIColor.darkGray])
        }
        return image.cgImage
    }

    /// JPEG under the cap: quality steps down, then the picture gets smaller.
    private static func encode(_ image: CGImage?) -> Data? {
        guard var image else { return nil }
        for _ in 0..<4 {
            for quality in [0.82, 0.65, 0.5, 0.35] as [CGFloat] {
                let out = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
                CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                if CGImageDestinationFinalize(destination), out.length <= maxBytes { return out as Data }
            }
            guard let smaller = shrink(image, edge: CGFloat(max(image.width, image.height)) * 0.7) else { return nil }
            image = smaller
        }
        return nil
    }
}
