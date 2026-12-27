import Foundation
import AVFoundation
import UIKit
import ImageIO

// MARK: - Project library (the files in <project>/Clips)
//
// Android: ProjectFilesEditSpecificAreaScreen lists <project>/Clips, taps add the file to the
// selected track, long-press offers Rename / Delete / Swap (swap is only a TODO there), and a
// hex field creates a solid-colour image with ffmpeg.
//
// This file is the non-UI half on iOS: what kind of file something is, how to read its duration
// and size, and the file operations (import, rename, replace, delete, solid colour). Nothing here
// touches the timeline; EditingView+ProjectFiles.swift does that part, so a rename or delete
// always updates the clips that use the file in the same step.
//
// Proxies: Android keeps a preview proxy per clip in <project>/PreviewClips, named with the same
// base name as the clip file (clip.mp4 -> clip.mp4 / clip.wav ...). iOS doesn't create them, but
// projects that came from Android carry them, so rename/delete/replace keep them in step.

// MARK: Kinds

enum MediaKind: String {
    case video, image, audio, other
    
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "3gp", "3g2", "mkv", "webm", "avi",
                                               "flv", "wmv", "asf", "ogv", "divx", "mpg", "mpeg", "vob", "ts", "m2ts", "mts", "mxf"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "aif", "aiff", "caf", "flac", "ogg", "opus",
                                               "oga", "wma", "mka", "ape", "wv", "dts"]
    
    init(pathExtension: String) {
        let ext = pathExtension.lowercased()
        if MediaKind.videoExtensions.contains(ext) { self = .video }
        else if MediaKind.imageExtensions.contains(ext) { self = .image }
        else if MediaKind.audioExtensions.contains(ext) { self = .audio }
        else { self = .other }
    }
    
    init(url: URL) { self.init(pathExtension: url.pathExtension) }
    
    var title: String {
        switch self {
        case .video: return "Video"
        case .image: return "Image"
        case .audio: return "Audio"
        case .other: return "File"
        }
    }
    
    var symbol: String {
        switch self {
        case .video: return "film"
        case .image: return "photo"
        case .audio: return "waveform"
        case .other: return "questionmark.square.dashed"
        }
    }
}

// MARK: Probing

struct MediaInfo {
    var kind: MediaKind
    var duration: Float       // seconds; 3 for still images (Android's default)
    var width: Int            // oriented size; 0 for audio
    var height: Int
    var hasAudio: Bool
}

enum MediaProbe {
    
    /// Reads kind, duration, oriented size and whether there is audio. Never throws: anything that
    /// can't be read falls back to the same defaults the importer always used (3 s, 1920x1080).
    static func probe(_ url: URL) async -> MediaInfo {
        var kind = MediaKind(url: url)
        
        if kind == .image {
            let size = imageSize(url)
            return MediaInfo(kind: .image, duration: 3, width: size.width, height: size.height, hasAudio: false)
        }
        
        let asset = AVURLAsset(url: MediaCompat.playableURL(url))      // a converted copy for .mkv / .avi ...
        var duration: Float = 3
        var width = 0, height = 0
        var hasVideo = false, hasAudio = false
        
        if let d = try? await asset.load(.duration), d.seconds.isFinite, d.seconds > 0 {
            duration = Float(d.seconds)
        }
        if let videoTracks = try? await asset.loadTracks(withMediaType: .video), let track = videoTracks.first {
            hasVideo = true
            if let size = try? await track.load(.naturalSize) {
                // naturalSize ignores the rotation flag: a portrait iPhone video would be stored
                // sideways. Apply preferredTransform.
                let transform = (try? await track.load(.preferredTransform)) ?? .identity
                let oriented = size.applying(transform)
                width = Int(abs(oriented.width))
                height = Int(abs(oriented.height))
            }
        }
        if let audioTracks = try? await asset.loadTracks(withMediaType: .audio), !audioTracks.isEmpty {
            hasAudio = true
        }
        
        // Trust the content over the extension: an .mp4 that only holds audio is audio, and a
        // container with an unknown extension is whatever it actually contains.
        if kind == .other { kind = hasVideo ? .video : (hasAudio ? .audio : .other) }
        if kind == .video && !hasVideo && hasAudio { kind = .audio }
        
        if kind == .video && (width <= 0 || height <= 0) { width = 1920; height = 1080 }
        if kind == .audio { width = 0; height = 0; hasAudio = true }
        return MediaInfo(kind: kind, duration: duration, width: width, height: height, hasAudio: hasAudio)
    }
    
    /// Pixel size with the EXIF orientation applied (a portrait phone photo is stored landscape).
    static func imageSize(_ url: URL) -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { return (1920, 1080) }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? (h, w) : (w, h)
    }
}

// MARK: Items

struct ProjectFileItem: Identifiable, Equatable {
    var id: String { name }
    /// The path inside Clips: "clip.mp4", or "Folder/Sub/clip.mp4" for a file in a sub-folder. This is what a clip stores as `clipName`.
    let name: String
    let url: URL
    let kind: MediaKind
    let bytes: Int64
    let modified: Date
    /// Seconds, for video and audio. Filled in after the list appears (reading it opens each file).
    var duration: Double?
    /// Media the project only POINTS at (MediaLinks), and whether that file is gone or changed.
    var isLink: Bool = false
    var isLost: Bool = false

    /// The file's own name, without its folders.
    var displayName: String { (name as NSString).lastPathComponent }
    /// The folder it is in, relative to Clips ("" = Clips itself).
    var folder: String { ProjectLibrary.parentFolder(of: name) }
}

enum ProjectLibraryError: LocalizedError {
    case emptyName
    case nameTaken(String)
    case missing(String)
    case sameFile
    case badFolder
    case io(String)
    
    var errorDescription: String? {
        switch self {
        case .emptyName: return L("The name can't be empty.")
        case .nameTaken(let name): return Lf("There is already a file called \"%@\".", name)
        case .missing(let name): return Lf("\"%@\" is no longer in the project.", name)
        case .sameFile: return L("That is the file already in the project.")
        case .badFolder: return L("That folder is not valid.")
        case .io(let message): return message
        }
    }
}

// MARK: File operations

enum ProjectLibrary {
    
    static func clipsDirectory(_ projectPath: String) -> URL {
        URL(fileURLWithPath: projectPath, isDirectory: true)
            .appendingPathComponent(Constants.DEFAULT_CLIP_DIRECTORY, isDirectory: true)
    }
    
    static func previewDirectory(_ projectPath: String) -> URL {
        URL(fileURLWithPath: projectPath, isDirectory: true)
            .appendingPathComponent(Constants.DEFAULT_PREVIEW_CLIP_DIRECTORY, isDirectory: true)
    }
    
    /// The file clip media `name` is read from: the copy in Clips, or - for media imported as a pointer - the original file.
    static func mediaURL(_ projectPath: String, _ name: String) -> URL {
        MediaLinks.of(projectPath).mediaURL(name)
    }
    
    /// The file to OPEN for clip media `name`: its converted copy (always in Clips, see MediaCompat) when it needs one and the copy exists,
    /// else `mediaURL`.
    static func playableURL(_ projectPath: String, _ name: String) -> URL {
        let url = mediaURL(projectPath, name)
        guard let copyName = MediaCompat.convertedName(for: name) else { return url }
        let copy = clipsDirectory(projectPath).appendingPathComponent(copyName)
        return FileManager.default.fileExists(atPath: copy.path) ? copy : url
    }
    
    /// Every media file in Clips and its sub-folders. `name` is the path inside Clips ("Folder/clip.mp4"). Non-media files are not part of the library.
    static func scan(projectPath: String) -> [ProjectFileItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let root = clipsDirectory(projectPath)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        
        var items: [ProjectFileItem] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true { continue }
            let kind = MediaKind(url: url)
            guard kind != .other, !MediaCompat.isConvertedCopy(url.lastPathComponent) else { continue }      // the copies are caches
            guard let name = relativePath(of: url, under: root) else { continue }
            items.append(ProjectFileItem(name: name, url: url, kind: kind,
                                         bytes: Int64(values?.fileSize ?? 0),
                                         modified: values?.contentModificationDate ?? .distantPast,
                                         duration: nil))
        }
        
        // Media imported as a pointer is listed next to the copies (a real file of the same name wins).
        let links = MediaLinks.of(projectPath)
        let taken = Set(items.map { $0.name })
        for link in links.links where !taken.contains(link.name) {
            let kind = MediaKind(pathExtension: (link.name as NSString).pathExtension)
            guard kind != .other else { continue }
            let lost = links.isLost(link.name)
            items.append(ProjectFileItem(name: link.name, url: links.mediaURL(link.name), kind: kind,
                                         bytes: lost ? 0 : link.size,
                                         modified: Date(timeIntervalSince1970: link.modified),
                                         duration: link.duration > 0 ? link.duration : nil,
                                         isLink: true, isLost: lost))
        }
        return items
    }
    
    /// Every folder below Clips (empty ones too), as paths relative to Clips, sorted.
    static func folders(projectPath: String) -> [String] {
        let root = clipsDirectory(projectPath)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var list: [String] = []
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true, let rel = relativePath(of: url, under: root) else { continue }
            list.append(rel)
        }
        for link in MediaLinks.of(projectPath).links {          // the folders of pointers exist too
            var folder = parentFolder(of: link.name)
            while !folder.isEmpty {
                if !list.contains(folder) { list.append(folder) }
                folder = parentFolder(of: folder)
            }
        }
        return list.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    
    private static func relativePath(of url: URL, under root: URL) -> String? {
        let base = root.standardizedFileURL.path
        let full = url.standardizedFileURL.path
        guard full.hasPrefix(base + "/") else { return nil }
        return String(full.dropFirst(base.count + 1))
    }
    
    /// "A/B/clip.mp4" -> "A/B"; "clip.mp4" -> "".
    static func parentFolder(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }
    
    /// "A/B" + "x" -> "A/B/x"; "" + "x" -> "x".
    static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    
    /// A folder path from outside (a typed name, a downloaded asset) that is safe to use under Clips: no "..", no empty parts.
    static func isSafeFolder(_ folder: String) -> Bool {
        if folder.isEmpty { return true }
        return !folder.hasPrefix("/") && !folder.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }
    
    /// The folder's directory (created when asked); throws for a path that would leave Clips.
    static func directory(_ projectPath: String, folder: String, create: Bool = false) throws -> URL {
        guard isSafeFolder(folder) else { throw ProjectLibraryError.badFolder }
        let url = folder.isEmpty ? clipsDirectory(projectPath) : clipsDirectory(projectPath).appendingPathComponent(folder, isDirectory: true)
        if create {
            do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            catch { throw ProjectLibraryError.io(Lf("Couldn't open the folder: %@", error.localizedDescription)) }
        }
        return url
    }
    
    /// Makes a folder called `typed` inside `folder` (a taken name gets "(1)"); returns its path relative to Clips.
    static func createFolder(_ typed: String, in folder: String, projectPath: String) throws -> String {
        let name = cleanFolderName(typed)
        guard !name.isEmpty else { throw ProjectLibraryError.emptyName }
        let parent = try directory(projectPath, folder: folder, create: true)
        let unique = uniqueName(name, in: parent)
        try FileManager.default.createDirectory(at: parent.appendingPathComponent(unique, isDirectory: true), withIntermediateDirectories: false)
        return join(folder, unique)
    }
    
    private static func cleanFolderName(_ typed: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var name = typed.components(separatedBy: forbidden).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        return name
    }
    
    /// The media files of a folder and of all the folders in it, with the folder of Clips each belongs in: folders of the same names under
    /// `into`. Hidden files and anything that isn't media are left out. The caller owns the security-scoped access to `folder`.
    static func mediaFiles(in folder: URL, into: String) -> [(url: URL, folder: String)] {
        let name = cleanFolderName(folder.lastPathComponent)
        let target = join(into, name.isEmpty ? "Folder" : name)
        let inside = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        var files: [(url: URL, folder: String)] = [], folders: [URL] = []
        for url in inside.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true { folders.append(url) }
            else if MediaKind(url: url) != .other { files.append((url, target)) }
        }
        return files + folders.flatMap { mediaFiles(in: $0, into: target) }
    }
    
    /// Removes a folder with everything in it (and the proxies of its files).
    static func deleteFolder(_ folder: String, projectPath: String) {
        guard !folder.isEmpty, isSafeFolder(folder) else { return }
        for item in scan(projectPath: projectPath) where item.name.hasPrefix(folder + "/") {
            for preview in previewFiles(for: item.name, projectPath: projectPath) { try? FileManager.default.removeItem(at: preview) }
            if item.isLink { MediaLinks.of(projectPath).remove(item.name) }     // a pointer: only the pointer goes, never the original
        }
        try? FileManager.default.removeItem(at: clipsDirectory(projectPath).appendingPathComponent(folder, isDirectory: true))
        try? FileManager.default.removeItem(at: previewDirectory(projectPath).appendingPathComponent(folder, isDirectory: true))   // the mirrored folder
    }
    
    /// Moves a file into another folder (a taken name gets "(1)"); returns its new path relative to Clips. Its preview files follow it.
    static func move(_ name: String, toFolder folder: String, projectPath: String) throws -> String {
        let fm = FileManager.default
        let source = clipsDirectory(projectPath).appendingPathComponent(name)
        let links = MediaLinks.of(projectPath)
        if !fm.fileExists(atPath: source.path), links.isLink(name) {        // a pointer: only its name moves
            guard isSafeFolder(folder) else { throw ProjectLibraryError.badFolder }
            if parentFolder(of: name) == folder { return name }
            let leaf = (name as NSString).lastPathComponent
            var newName = join(folder, leaf)
            let ext = (leaf as NSString).pathExtension, stem = (leaf as NSString).deletingPathExtension
            var index = 1
            while links.nameTaken(newName) {
                newName = join(folder, ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)")
                index += 1
            }
            let previews = previewFiles(for: name, projectPath: projectPath)
            links.rename(name, to: newName)
            for preview in previews {
                let moved = renamedPreview(preview, from: name, to: newName, projectPath: projectPath)
                if moved != preview { try? fm.removeItem(at: moved); try? fm.moveItem(at: preview, to: moved) }
            }
            return newName
        }
        guard fm.fileExists(atPath: source.path) else { throw ProjectLibraryError.missing(name) }
        let target = try directory(projectPath, folder: folder, create: true)
        let fileName = (name as NSString).lastPathComponent
        if parentFolder(of: name) == folder { return name }
        let unique = uniqueName(fileName, in: target)
        let previews = previewFiles(for: name, projectPath: projectPath)
        do { try fm.moveItem(at: source, to: target.appendingPathComponent(unique)) }
        catch { throw ProjectLibraryError.io(Lf("Couldn't move the file: %@", error.localizedDescription)) }
        // PreviewClips mirrors Clips: the preview files follow into the new folder.
        let movedName = join(folder, unique)
        for preview in previews {
            let moved = renamedPreview(preview, from: name, to: movedName, projectPath: projectPath)
            if moved != preview { try? fm.removeItem(at: moved); try? fm.moveItem(at: preview, to: moved) }
        }
        // The converted copy / reversed copy that sits next to the file moves with it.
        let sourceDir = source.deletingLastPathComponent()
        if let siblings = try? fm.contentsOfDirectory(atPath: sourceDir.path) {
            for sibling in siblings where sibling.hasPrefix(fileName + ".") && (sibling.hasSuffix(".reversed.mp4") || MediaCompat.isConvertedCopy(sibling)) {
                try? fm.moveItem(at: sourceDir.appendingPathComponent(sibling), to: target.appendingPathComponent(unique + sibling.dropFirst(fileName.count)))
            }
        }
        return join(folder, unique)
    }
    
    // MARK: Names
    
    /// The new name for the rename field: `typed` without its extension, though the file's own extension may be typed too (it never
    /// changes). A name that can't be used is refused with the reason, never changed behind the user's back (the same on Desktop, Android).
    static func validatedName(_ typed: String, extension ext: String) -> Result<String, ProjectLibraryError> {
        var stem = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ext.isEmpty, stem.lowercased().hasSuffix("." + ext.lowercased()) {
            stem = String(stem.dropLast(ext.count + 1))
        }
        guard !stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.emptyName) }
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        if stem.rangeOfCharacter(from: forbidden) != nil { return .failure(.io(L("A file name can't contain / \\ : * ? \" < > |"))) }
        if stem.hasPrefix(".") { return .failure(.io(L("A file name can't start with a dot."))) }
        let leaf = ext.isEmpty ? stem : "\(stem).\(ext)"
        if leaf.utf8.count > 200 { return .failure(.io(L("The name is too long."))) }
        return .success(leaf)
    }
    
    /// "name.ext" if free, otherwise "name (1).ext", "name (2).ext"...
    static func uniqueName(_ name: String, in directory: URL) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.appendingPathComponent(name).path) { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var index = 1
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            if !fm.fileExists(atPath: directory.appendingPathComponent(candidate).path) { return candidate }
            index += 1
        }
    }
    
    /// A copy next to the file ("a copy.mp4", "a copy (1).mp4"…) as a real file in Clips; returns its name. For media kept as a pointer this
    /// makes a local copy of the original.
    static func duplicate(name: String, projectPath: String) throws -> String {
        let source = mediaURL(projectPath, name)
        guard FileManager.default.fileExists(atPath: source.path) else { throw ProjectLibraryError.io(L("The file is missing, so it can't be copied.")) }
        let folder = parentFolder(of: name)
        let directory = try self.directory(projectPath, folder: folder, create: true)
        let leaf = (name as NSString).lastPathComponent
        let ext = (leaf as NSString).pathExtension, stem = (leaf as NSString).deletingPathExtension
        let unique = uniqueName(ext.isEmpty ? "\(stem) copy" : "\(stem) copy.\(ext)", in: directory)
        try copy(source, to: directory.appendingPathComponent(unique))
        return join(folder, unique)
    }
    
    // MARK: Import
    
    private static func fileSize(_ url: URL) -> Int64 {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
        return size?.int64Value ?? -1
    }
    
    /// Copies a file into Clips and returns the name it has there. The same file imported again
    /// (same name AND same size) is reused; a DIFFERENT file with a name that is taken gets
    /// "name (1).ext" instead of silently standing in for the old one.
    /// The caller owns any security-scoped access to `url`.
    /// `folder` is the sub-folder of Clips to copy it into ("" = Clips itself); the returned name is the path inside Clips.
    static func copyIn(_ url: URL, projectPath: String, folder: String = "") throws -> String {
        let fm = FileManager.default
        let directory = try self.directory(projectPath, folder: folder, create: true)
        
        let name = url.lastPathComponent
        let target = directory.appendingPathComponent(name)
        if fm.fileExists(atPath: target.path) {
            if fileSize(target) == fileSize(url) { return join(folder, name) }
            let unique = uniqueName(name, in: directory)
            try copy(url, to: directory.appendingPathComponent(unique))
            return join(folder, unique)
        }
        try copy(url, to: target)
        return join(folder, name)
    }
    
    /// Imports a file the way the project is set to: a copy in Clips, or - when "Copy imported media" is off and the file lives outside the
    /// app - only a pointer to it (MediaLinks). The caller owns the security-scoped access to `url`. Returns the name clips use.
    static func importFile(_ url: URL, projectPath: String, folder: String = "") throws -> String {
        let links = MediaLinks.of(projectPath)
        if !links.copyImports, MediaLinks.isPointable(url), isSafeFolder(folder), let name = links.linkIn(url, folder: folder) { return name }
        return try copyIn(url, projectPath: projectPath, folder: folder)
    }
    
    private static func copy(_ source: URL, to destination: URL) throws {
        do { try FileManager.default.copyItem(at: source, to: destination) }
        catch { throw ProjectLibraryError.io(Lf("Couldn't copy %@: %@", "\(source.lastPathComponent)", "\(error.localizedDescription)")) }
    }
    
    // MARK: Rename / delete / replace
    
    /// Proxy files in PreviewClips that belong to a clip file (same base name, any extension).
    /// PreviewClips mirrors Clips: the files sit in the same sub-folder as the clip file, with its base name.
    static func previewFiles(for name: String, projectPath: String) -> [URL] {
        let leaf = (name as NSString).lastPathComponent
        let stem = (leaf as NSString).deletingPathExtension
        let folder = (name as NSString).deletingLastPathComponent
        let directory = folder.isEmpty ? previewDirectory(projectPath) : previewDirectory(projectPath).appendingPathComponent(folder, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        return urls.filter { url in
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return false }
            let n = url.lastPathComponent
            return n.hasPrefix(stem + ".") || n.hasPrefix(stem + "_dn") || n.hasPrefix(stem + "_pitch") || n.hasPrefix(stem + "_compat.")
        }
    }
    
    /// Where a preview file of `oldName` goes when the clip file becomes `newName` (it follows into the new folder).
    private static func renamedPreview(_ preview: URL, from oldName: String, to newName: String, projectPath: String) -> URL {
        let oldStem = ((oldName as NSString).lastPathComponent as NSString).deletingPathExtension
        let newStem = ((newName as NSString).lastPathComponent as NSString).deletingPathExtension
        let folder = (newName as NSString).deletingLastPathComponent
        let directory = folder.isEmpty ? previewDirectory(projectPath) : previewDirectory(projectPath).appendingPathComponent(folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(newStem + String(preview.lastPathComponent.dropFirst(oldStem.count)))
    }
    
    static func rename(from oldName: String, to newName: String, projectPath: String) throws {
        let fm = FileManager.default
        let directory = clipsDirectory(projectPath)
        let source = directory.appendingPathComponent(oldName)
        let target = directory.appendingPathComponent(newName)
        let links = MediaLinks.of(projectPath)
        if !fm.fileExists(atPath: source.path), links.isLink(oldName) {     // a pointer: the name changes, the user's original is never renamed
            if links.nameTaken(newName) { throw ProjectLibraryError.nameTaken(newName) }
            let previews = previewFiles(for: oldName, projectPath: projectPath)
            links.rename(oldName, to: newName)
            for preview in previews {
                let renamed = renamedPreview(preview, from: oldName, to: newName, projectPath: projectPath)
                if renamed == preview { continue }
                try? fm.removeItem(at: renamed)
                try? fm.moveItem(at: preview, to: renamed)
            }
            followRename(from: oldName, to: newName, projectPath: projectPath)
            return
        }
        guard fm.fileExists(atPath: source.path) else { throw ProjectLibraryError.missing(oldName) }
        
        // APFS ignores case, so "clip.MP4" -> "clip.mp4" looks like an existing file: go through a
        // temporary name. Any other existing target is a real clash.
        let caseOnly = oldName.caseInsensitiveCompare(newName) == .orderedSame
        if !caseOnly, fm.fileExists(atPath: target.path) { throw ProjectLibraryError.nameTaken(newName) }
        
        let previews = previewFiles(for: oldName, projectPath: projectPath)
        do {
            if caseOnly {
                let temporary = directory.appendingPathComponent(".rename-\(UUID().uuidString)")
                try fm.moveItem(at: source, to: temporary)
                try fm.moveItem(at: temporary, to: target)
            } else {
                try fm.moveItem(at: source, to: target)
            }
        } catch {
            throw ProjectLibraryError.io(Lf("Couldn't rename the file: %@", "\(error.localizedDescription)"))
        }
        
        for preview in previews {
            let renamed = renamedPreview(preview, from: oldName, to: newName, projectPath: projectPath)
            if renamed == preview { continue }
            try? fm.removeItem(at: renamed)         // a stale proxy of an older file with that name
            try? fm.moveItem(at: preview, to: renamed)
        }
        followRename(from: oldName, to: newName, projectPath: projectPath)
    }
    
    /// The reversed copy, the converted copy and the brush strokes of Remove Background are named after the file: they go along with it.
    private static func followRename(from oldName: String, to newName: String, projectPath: String) {
        let fm = FileManager.default
        func follow(_ from: URL, _ to: URL) {
            guard from != to, fm.fileExists(atPath: from.path) else { return }
            if from.path.caseInsensitiveCompare(to.path) != .orderedSame { try? fm.removeItem(at: to) }
            try? fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.moveItem(at: from, to: to)
        }
        let old = clipsDirectory(projectPath).appendingPathComponent(oldName), new = clipsDirectory(projectPath).appendingPathComponent(newName)
        for sibling in (try? fm.contentsOfDirectory(atPath: old.deletingLastPathComponent().path)) ?? []
        where sibling.hasPrefix(old.lastPathComponent + ".") && (sibling.hasSuffix(".reversed.mp4") || MediaCompat.isConvertedCopy(sibling)) {
            follow(old.deletingLastPathComponent().appendingPathComponent(sibling),
                   new.deletingLastPathComponent().appendingPathComponent(new.lastPathComponent + sibling.dropFirst(old.lastPathComponent.count)))
        }
        follow(EditingView.CutoutStrokes.url(projectPath: projectPath, clipName: oldName), EditingView.CutoutStrokes.url(projectPath: projectPath, clipName: newName))
    }
    
    static func delete(name: String, projectPath: String) {
        let fm = FileManager.default
        let real = clipsDirectory(projectPath).appendingPathComponent(name)
        if !fm.fileExists(atPath: real.path), MediaLinks.of(projectPath).isLink(name) {
            MediaLinks.of(projectPath).remove(name)                 // a pointer: forget it, the user's original is never touched
        }
        try? fm.removeItem(at: real)
        for preview in previewFiles(for: name, projectPath: projectPath) { try? fm.removeItem(at: preview) }
    }
    
    /// Puts `url` in the project in place of `oldName` and returns the name clips should use now.
    /// - A file with the SAME name overwrites the old one (old proxies are dropped, they're stale).
    /// - A different name is imported like any file; the caller deletes the old file once the clips
    ///   point at the new one.
    static func replace(oldName: String, with url: URL, projectPath: String) throws -> String {
        let fm = FileManager.default
        let directory = clipsDirectory(projectPath)
        let oldURL = directory.appendingPathComponent(oldName)
        let oldIsPointer = !fm.fileExists(atPath: oldURL.path) && MediaLinks.of(projectPath).isLink(oldName)
        
        if url.standardizedFileURL.path == oldURL.standardizedFileURL.path { throw ProjectLibraryError.sameFile }
        if oldIsPointer, url.standardizedFileURL.path == MediaLinks.of(projectPath).mediaURL(oldName).standardizedFileURL.path { throw ProjectLibraryError.sameFile }
        
        // A pointer is never overwritten (that would write over the user's original): the new file is imported like any other.
        if oldIsPointer { return try importFile(url, projectPath: projectPath, folder: parentFolder(of: oldName)) }
        
        if url.lastPathComponent.caseInsensitiveCompare((oldName as NSString).lastPathComponent) == .orderedSame {
            let temporary = directory.appendingPathComponent(".replace-\(UUID().uuidString)")
            try copy(url, to: temporary)
            do {
                if fm.fileExists(atPath: oldURL.path) { try fm.removeItem(at: oldURL) }
                try fm.moveItem(at: temporary, to: oldURL)
            } catch {
                try? fm.removeItem(at: temporary)
                throw ProjectLibraryError.io(Lf("Couldn't replace the file: %@", "\(error.localizedDescription)"))
            }
            for preview in previewFiles(for: oldName, projectPath: projectPath) { try? fm.removeItem(at: preview) }
            return oldName
        }
        return try copyIn(url, projectPath: projectPath, folder: parentFolder(of: oldName))
    }
    
    // MARK: Solid colour
    
    /// A solid-colour PNG named like Android's (solid_color_0.png, solid_color_1.png ...). Android
    /// renders 100x100 with ffmpeg; this is 1920x1080 so that, as an image clip, it fills a 16:9
    /// canvas without being scaled up (a flat PNG stays a few KB at any size).
    static func createSolidColorImage(_ color: UIColor, projectPath: String, folder: String = "") throws -> String {
        let fm = FileManager.default
        let directory = try self.directory(projectPath, folder: folder, create: true)
        
        var index = 0
        var name: String
        repeat {
            name = "solid_color_\(index).png"
            index += 1
        } while fm.fileExists(atPath: directory.appendingPathComponent(name).path)
        
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let size = CGSize(width: Constants.SOLID_COLOR_IMAGE_WIDTH, height: Constants.SOLID_COLOR_IMAGE_HEIGHT)
        let data = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        do { try data.write(to: directory.appendingPathComponent(name), options: .atomic) }
        catch { throw ProjectLibraryError.io(Lf("Couldn't save the image: %@", "\(error.localizedDescription)")) }
        return join(folder, name)
    }
}
