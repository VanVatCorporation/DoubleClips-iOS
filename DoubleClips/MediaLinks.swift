import Foundation
import UIKit

// MARK: - Media a project only points at
//
// Imported media can stay where it is: a project keeps a POINTER to the original file instead of a copy in Clips/ (same model as the
// Desktop's and Android's MediaLinks). The pointers live in <project>/MediaLinks.json next to the project's setting "copy imported
// media into the project" (default: yes, which is how every project has always worked).
//
// A pointer has the NAME clips use (`clipName`, a path inside Clips), so the timeline, the Project Files panel and PreviewClips don't
// know the difference: only the place the bytes are read from changes (`ProjectLibrary.mediaURL`). A file that really exists in Clips
// always wins over a pointer of the same name.
//
// iOS can only reach a file outside the app through a security-scoped bookmark, so a pointer stores one (plus the last path, for the
// Link media sheet). The bookmark follows the file when it is moved or renamed. While the project is open the access stays started
// (the closest iOS has to "the file is held"; the system can't stop the user from deleting it in Files). A pointer is "lost" when the
// bookmark no longer resolves, the file is gone, or its size is no longer the one recorded.
//
// What can't be pointed at is copied as before: Photos picks and anything already inside the app's own container.

final class MediaLinks {
    
    static let fileName = "MediaLinks.json"
    /// The app-wide default for NEW projects (Settings > "Copy imported media"); true until the user changes it.
    static let globalKey = "import_copies_media"
    
    /// The project the editor has open: timeline clips ask it whether their media is lost.
    static var activeProject: String?
    
    static var globalCopyImports: Bool {
        UserDefaults.standard.object(forKey: globalKey) as? Bool ?? true
    }
    
    struct Link: Codable, Equatable, Identifiable {
        /// The name clips use (a path inside Clips).
        var name: String
        /// Where the original file was last seen.
        var path: String
        var size: Int64
        var modified: Double
        /// Seconds (video and audio), for the Link media sheet; 0 for a picture.
        var duration: Double
        /// Security-scoped bookmark of the file.
        var bookmark: Data?
        
        var id: String { name }
    }
    
    private struct Store: Codable {
        var version = 1
        var copyImports = true
        var links: [Link] = []
    }
    
    // MARK: Registry
    
    private static var registry: [String: MediaLinks] = [:]
    private static let openLock = NSLock()
    
    /// The links of a project (loaded once, then kept until `close`).
    static func of(_ projectPath: String) -> MediaLinks {
        let key = URL(fileURLWithPath: projectPath).standardizedFileURL.path
        openLock.lock()
        defer { openLock.unlock() }
        if let known = registry[key] { return known }
        let links = MediaLinks(projectPath: key)
        registry[key] = links
        return links
    }
    
    /// Leaves the project: the access to the pointed-at files is given back.
    static func close(_ projectPath: String) {
        let key = URL(fileURLWithPath: projectPath).standardizedFileURL.path
        openLock.lock()
        let links = registry.removeValue(forKey: key)
        openLock.unlock()
        links?.releaseAll()
    }
    
    /// A new project: its setting starts as the app's. Nothing is written for the default (copy), like every project before this.
    static func initNewProject(_ projectPath: String, copyImports: Bool) {
        guard !copyImports else { return }
        MediaLinks.of(projectPath).setCopyImportsOnly(false)
    }
    
    /// Can this file be pointed at? Not what lives in the app's own container (a Photos pick, the Inbox, temporary files): that goes away
    /// by itself, so it is copied.
    static func isPointable(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        return !path.hasPrefix(home + "/") && !path.hasPrefix("/private" + home + "/")
    }
    
    private let projectPath: String
    private var store = Store()
    private var held: [String: URL] = [:]               // name -> the resolved URL, access started
    private var checked: [String: (at: Date, lost: Bool)] = [:]
    private let lock = NSRecursiveLock()
    private static let checkInterval: TimeInterval = 1.5
    
    private init(projectPath: String) {
        self.projectPath = projectPath
        load()
    }
    
    private var fileURL: URL { URL(fileURLWithPath: projectPath).appendingPathComponent(MediaLinks.fileName) }
    private var clipsURL: URL { URL(fileURLWithPath: projectPath).appendingPathComponent(Constants.DEFAULT_CLIP_DIRECTORY, isDirectory: true) }
    
    private func realFileExists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: clipsURL.appendingPathComponent(name).path)
    }
    
    private func load() {
        guard let data = try? Data(contentsOf: fileURL), let read = try? JSONDecoder().decode(Store.self, from: data) else { return }
        store = read
    }
    
    private func save() {
        if store.copyImports && store.links.isEmpty {              // the default: no file, as for a project that never had one
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(store) { try? data.write(to: fileURL, options: .atomic) }
    }
    
    // MARK: The setting
    
    var copyImports: Bool {
        lock.lock(); defer { lock.unlock() }
        return store.copyImports
    }
    
    private func setCopyImportsOnly(_ copy: Bool) {
        lock.lock(); defer { lock.unlock() }
        store.copyImports = copy
        save()
    }
    
    /// Sets "copy imported media into the project". Off: what is copied stays copied, new imports become pointers. On: every VALID pointer is
    /// copied into Clips now and stops being one (a lost or changed pointer stays: there is nothing valid to copy). Returns (copied, left as
    /// pointers); run it off the main thread for big files.
    @discardableResult
    func setCopyImports(_ copy: Bool) -> (copied: Int, left: Int) {
        lock.lock(); defer { lock.unlock() }
        store.copyImports = copy
        var copied = 0, left = 0
        if copy {
            for link in store.links {
                let target = clipsURL.appendingPathComponent(link.name)
                if FileManager.default.fileExists(atPath: target.path) { removeLocked(link.name); continue }   // a real file of that name wins already
                guard !isLostLocked(link), let source = resolvedURLLocked(link) else { left += 1; continue }
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: source, to: target)
                    removeLocked(link.name)
                    copied += 1
                } catch {
                    try? FileManager.default.removeItem(at: target)
                    left += 1
                }
            }
        }
        save()
        return (copied, left)
    }
    
    // MARK: Pointers
    
    var links: [Link] {
        lock.lock(); defer { lock.unlock() }
        return store.links
    }
    
    func link(for name: String) -> Link? {
        lock.lock(); defer { lock.unlock() }
        return store.links.first { $0.name == name }
    }
    
    func isLink(_ name: String) -> Bool { link(for: name) != nil }
    
    /// Is the name already used (by a file in Clips or by a pointer)?
    func nameTaken(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return store.links.contains { $0.name == name } || realFileExists(name)
    }
    
    /// Imports `url` as a pointer under the file's own name (made unique among the files and pointers) inside `folder` ("" = top of Clips)
    /// and returns the name; nil when no bookmark could be made (the caller copies instead). The caller keeps the access to `url` started.
    func linkIn(_ url: URL, folder: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return nil }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let path = url.standardizedFileURL.path
        
        let leaf = Self.safeLeaf(url.lastPathComponent)
        let prefix = folder.isEmpty ? "" : folder + "/"
        if let same = store.links.first(where: { $0.path == path && $0.name.hasPrefix(prefix) && !$0.name.dropFirst(prefix.count).contains("/") }) {
            return same.name                                    // the same file imported again reuses its pointer
        }
        var name = prefix + leaf
        let ext = (leaf as NSString).pathExtension
        let stem = (leaf as NSString).deletingPathExtension
        var index = 1
        while store.links.contains(where: { $0.name == name }) || realFileExists(name) {
            name = prefix + (ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)")
            index += 1
        }
        store.links.append(Link(name: name, path: path, size: Int64(values?.fileSize ?? 0),
                                modified: values?.contentModificationDate?.timeIntervalSince1970 ?? 0, duration: 0, bookmark: bookmark))
        save()
        return name
    }
    
    private static func safeLeaf(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = name.components(separatedBy: forbidden).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "media" : cleaned
    }
    
    func setDuration(_ name: String, _ seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        guard seconds > 0, let i = store.links.firstIndex(where: { $0.name == name }), store.links[i].duration != seconds else { return }
        store.links[i].duration = seconds
        save()
    }
    
    func remove(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        removeLocked(name)
        save()
    }
    
    private func removeLocked(_ name: String) {
        if let i = store.links.firstIndex(where: { $0.name == name }) { store.links.remove(at: i) }
        if let url = held.removeValue(forKey: name) { url.stopAccessingSecurityScopedResource() }
        checked[name] = nil
    }
    
    func rename(_ oldName: String, to newName: String) {
        lock.lock(); defer { lock.unlock() }
        guard let i = store.links.firstIndex(where: { $0.name == oldName }) else { return }
        store.links[i].name = newName
        if let url = held.removeValue(forKey: oldName) { held[newName] = url }
        checked[oldName] = nil
        save()
    }
    
    /// Points the pointer at another file (the Link media sheet), refreshing what is recorded about it. The caller keeps the access to
    /// `url` started while this runs; the new bookmark carries it from then on. False when the file can't be bookmarked.
    @discardableResult
    func relink(_ name: String, to url: URL, duration: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let i = store.links.firstIndex(where: { $0.name == name }),
              let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return false }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        if let old = held.removeValue(forKey: name) { old.stopAccessingSecurityScopedResource() }
        store.links[i].path = url.standardizedFileURL.path
        store.links[i].bookmark = bookmark
        store.links[i].size = Int64(values?.fileSize ?? 0)
        store.links[i].modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        if duration > 0 { store.links[i].duration = duration }
        checked[name] = nil
        save()
        return true
    }
    
    // MARK: Is it still there?
    
    private func resolvedURLLocked(_ link: Link) -> URL? {
        if let url = held[link.name] { return url }
        guard let data = link.bookmark else {
            let url = URL(fileURLWithPath: link.path)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()          // kept until the project is closed
        held[link.name] = url
        if let i = store.links.firstIndex(where: { $0.name == link.name }) {
            var changed = false
            if url.standardizedFileURL.path != store.links[i].path { store.links[i].path = url.standardizedFileURL.path; changed = true }   // it was moved
            if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                store.links[i].bookmark = fresh
                changed = true
            }
            if changed { save() }
        }
        return url
    }
    
    private func isLostLocked(_ link: Link) -> Bool {
        if let c = checked[link.name], Date().timeIntervalSince(c.at) < Self.checkInterval { return c.lost }
        var lost = true
        if let url = resolvedURLLocked(link), FileManager.default.fileExists(atPath: url.path) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { Int64($0) } ?? -1
            lost = size != link.size
        }
        checked[link.name] = (Date(), lost)
        return lost
    }
    
    /// The file is gone, or isn't the one that was linked (its size changed). A name that is not a pointer is never lost here.
    func isLost(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if realFileExists(name) { return false }
        guard let link = store.links.first(where: { $0.name == name }) else { return false }
        return isLostLocked(link)
    }
    
    func lostLinks() -> [Link] {
        lock.lock(); defer { lock.unlock() }
        return store.links.filter { link in
            if realFileExists(link.name) { return false }
            checked[link.name] = nil
            return isLostLocked(link)
        }
    }
    
    // MARK: Reading the bytes
    
    /// The file clip media `name` is read from: the copy in Clips if there is one, else its pointer's file, else (missing) Clips/name.
    func mediaURL(_ name: String) -> URL {
        lock.lock(); defer { lock.unlock() }
        let real = clipsURL.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: real.path) { return real }
        if let link = store.links.first(where: { $0.name == name }), let url = resolvedURLLocked(link) { return url }
        return real
    }
    
    /// Keeps the access to every pointed-at file started while the project is open.
    func holdAll() {
        lock.lock(); defer { lock.unlock() }
        for link in store.links where !realFileExists(link.name) { _ = resolvedURLLocked(link) }
    }
    
    func releaseAll() {
        lock.lock(); defer { lock.unlock() }
        for (_, url) in held { url.stopAccessingSecurityScopedResource() }
        held.removeAll()
        checked.removeAll()
    }
}
