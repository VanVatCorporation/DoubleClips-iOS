import Foundation

// MARK: - Creator project (Swift port of CreatorProject.java, identical rules)
//
// A creator project is the editable draft of a shared package (`SharedPackage`). Instead of exporting a video it exports a bundle
// (.zip: manifest.json, package.json and a preview picture) that the app's package import takes, or just the package .json for
// posting as a "package" asset.
//
// The draft is ONE package json kept as text in the project folder (`creator-project.json`). A draft may be half-finished: only
// `check` (the package's own strict validation) says whether it can be installed or exported.
//
// One difference from Android / desktop: Foundation's JSONSerialization has no key order, so a rewritten draft has its keys sorted
// (a json object's order carries no meaning, the items are the same).

enum CreatorProject {

    static let file = "creator-project.json"
    static let bundleFormat = "openeditz-package-bundle"
    static let sections = ["animations", "effects", "transitions", "textAnimations"]
    /// The bundle's preview picture is the one the post asset limit allows.
    static let maxPreviewBytes = 200_000

    struct Item: Identifiable, Hashable {
        let section: String
        let id: String
        let name: String
        var key: String { "\(section):\(id)" }
    }

    // MARK: Creating

    /// A package id made from a title ("My Neon Pack!" -> "my-neon-pack"); never empty.
    static func slug(_ title: String) -> String {
        var out = ""
        var dash = false
        for c in title.lowercased().unicodeScalars where out.count < 48 {
            let keep = (c >= "a" && c <= "z") || (c >= "0" && c <= "9") || c == "_"
            if keep { out.unicodeScalars.append(c); dash = false }
            else if !out.isEmpty && !dash { out.append("-"); dash = true }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "my-package" : out
    }

    /// A new draft that already holds one starter text animation (a package may not be empty).
    static func create(title: String, author: String?) -> String {
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "My package" }
        if name.count > 64 { name = String(name.prefix(64)) }
        var top: [String: Any] = [
            "schema": 1.0, "format": SharedPackage.format, "id": slug(name), "name": name, "version": 1.0, "description": "",
            "textAnimations": [starterItem(section: "textAnimations", id: "text-animation")]
        ]
        if let author, !author.trimmingCharacters(in: .whitespaces).isEmpty { top["author"] = String(author.trimmingCharacters(in: .whitespaces).prefix(64)) }
        return (try? pretty(top)) ?? "{}"
    }

    /// What a new item of this section starts as (a valid, harmless example the creator changes).
    static func starterItem(section: String, id: String) -> [String: Any] {
        (try? ClipAnimationLoader.parseObject(starterText(section, id))) ?? [:]
    }

    private static func starterText(_ section: String, _ id: String) -> String {
        let n = "\"\(id)\""
        let name: String
        switch section {
        case "animations": name = "\"New animation\""
        case "effects": name = "\"New effect\""
        case "transitions": name = "\"New transition\""
        default: name = "\"New text animation\""
        }
        switch section {
        case "animations":
            return "{\"schema\":1,\"id\":\(n),\"name\":\(name),\"direction\":\"in\",\"defaultDuration\":0.5,"
                + "\"channels\":{\"opacity\":{\"kind\":\"knots\",\"points\":[[0,0],[1,1]]},"
                + "\"scale\":{\"kind\":\"knots\",\"points\":[[0,0.8],[1,1]],\"interp\":\"smooth\"}}}"
        case "effects":
            return "{\"schema\":1,\"id\":\(n),\"name\":\(name),\"filters\":[{\"op\":\"blur\",\"radius\":0.01}]}"
        case "transitions":
            return "{\"schema\":1,\"id\":\(n),\"name\":\(name),\"mode\":\"layers\",\"defaultDuration\":0.6,"
                + "\"from\":{\"channels\":{\"opacity\":{\"kind\":\"knots\",\"points\":[[0,1],[1,0]]}}},"
                + "\"to\":{\"channels\":{\"scale\":{\"kind\":\"knots\",\"points\":[[0,1.2],[1,1]],\"interp\":\"smooth\"}}}}"
        default:
            return "{\"id\":\(n),\"name\":\(name),\"unit\":\"character\",\"stagger\":0.5,\"order\":\"forward\"}"
        }
    }

    // MARK: Reading and changing the draft

    private static func parseTop(_ draft: String) throws -> [String: Any] {
        guard draft.count <= SharedPackage.maxChars else { throw ClipAnimationFormatError("file is larger than \(SharedPackage.maxChars) characters") }
        return try ClipAnimationLoader.parseObject(draft)
    }

    static func items(_ draft: String) throws -> [Item] {
        let top = try parseTop(draft)
        var out: [Item] = []
        for section in sections {
            for case let m as [String: Any] in (top[section] as? [Any]) ?? [] {
                out.append(Item(section: section, id: m["id"] as? String ?? "", name: m["name"] as? String ?? ""))
            }
        }
        return out
    }

    /// The package's own fields ("id", "name", "version", "author", "description") as text.
    static func meta(_ draft: String, _ key: String) throws -> String {
        let v = try parseTop(draft)[key]
        if let d = v as? Double { return String(Int(d)) }
        return v as? String ?? ""
    }

    /// One item's json, pretty printed for the editor; nil when it is not there.
    static func itemJson(_ draft: String, section: String, id: String) throws -> String? {
        guard let item = find(try parseTop(draft), section, id) else { return nil }
        return try pretty(item)
    }

    /// The "id" an item's text carries (nil when it has none that is valid).
    static func idOfItem(_ text: String) -> String? {
        guard let id = (try? ClipAnimationLoader.parseObject(text))?["id"] as? String, SharedPackage.isValidId(id) else { return nil }
        return id
    }

    /// Puts an item into the draft: it replaces the item that has `oldId` (nil for a new item). Throws a message for the user.
    static func putItem(_ draft: String, section: String, oldId: String?, itemText: String) throws -> String {
        try checkSection(section)
        let item = try ClipAnimationLoader.parseObject(itemText)
        guard let id = item["id"] as? String, SharedPackage.isValidId(id) else {
            throw ClipAnimationFormatError("\"id\": use a-z, 0-9, '-' and '_' (1 to 64 characters)")
        }
        var top = try parseTop(draft)
        var list = (top[section] as? [Any]) ?? []
        var at: Int?
        for (i, o) in list.enumerated() {
            guard let other = (o as? [String: Any])?["id"] as? String else { continue }
            if other == oldId { at = i }
            else if other == id { throw ClipAnimationFormatError(Lf("There is already an item with the id '%@'.", "\(id)")) }
        }
        if let at { list[at] = item } else { list.append(item) }
        guard list.count <= SharedPackage.maxPerSection else {
            throw ClipAnimationFormatError(Lf("A section holds at most %@ items.", "\(SharedPackage.maxPerSection)"))
        }
        top[section] = list
        return try pretty(top)
    }

    /// Adds a new starter item with an id that nothing in the draft or the app uses yet. Returns the new draft.
    static func addStarter(_ draft: String, section: String) throws -> String {
        try checkSection(section)
        let base: String
        switch section {
        case "animations": base = "animation"
        case "effects": base = "effect"
        case "transitions": base = "transition"
        default: base = "text-animation"
        }
        let top = try parseTop(draft)
        let pkg = top["id"] as? String ?? "pkg"
        for n in 1..<1000 {
            var candidate = "\(pkg)-\(base)" + (n == 1 ? "" : "-\(n)")
            if candidate.count > 64 { candidate = String(candidate.suffix(64)) }
            while candidate.hasPrefix("-") || candidate.hasPrefix("_") { candidate.removeFirst() }
            if find(top, section, candidate) == nil && !takenByApp(section, candidate) {
                return try putItem(draft, section: section, oldId: nil,
                                   itemText: try pretty(starterItem(section: section, id: candidate)))
            }
        }
        throw ClipAnimationFormatError(L("Couldn't find a free id."))
    }

    static func removeItem(_ draft: String, section: String, id: String) throws -> String {
        try checkSection(section)
        var top = try parseTop(draft)
        var list = (top[section] as? [Any]) ?? []
        if let i = list.firstIndex(where: { ($0 as? [String: Any])?["id"] as? String == id }) { list.remove(at: i) }
        if list.isEmpty { top.removeValue(forKey: section) } else { top[section] = list }
        return try pretty(top)
    }

    /// Changes the package's own fields. An empty author is left out; the id changes only when `id` is given.
    static func setMeta(_ draft: String, id: String?, name: String, author: String, description: String, version: Int) throws -> String {
        var top = try parseTop(draft)
        if let id {
            guard SharedPackage.isValidId(id) else { throw ClipAnimationFormatError(L("The package id: use a-z, 0-9, '-' and '_' (1 to 64 characters).")) }
            top["id"] = id
        }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { throw ClipAnimationFormatError(L("The package needs a name.")) }
        top["name"] = String(n.prefix(64))
        guard version >= 1 else { throw ClipAnimationFormatError(L("The version is a whole number from 1.")) }
        top["version"] = Double(version)
        let a = author.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { top.removeValue(forKey: "author") } else { top["author"] = String(a.prefix(64)) }
        top["description"] = String(description.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256))
        return try pretty(top)
    }

    // MARK: Check / export / import

    /// The package's own validation, nothing installed. Throws a message for the user.
    static func check(_ draft: String, dir: URL = SharedPackage.directory) throws -> SharedPackageInfo {
        try SharedPackage.check(draft, into: dir)
    }

    /// Writes the bundle: manifest.json, package.json and (when given) preview.jpg. The draft must pass `check`.
    static func exportBundle(_ draft: String, preview: Data?, to out: URL, dir: URL = SharedPackage.directory) throws {
        let info = try check(draft, dir: dir)
        let picture = (preview?.count ?? 0) <= maxPreviewBytes ? preview : nil
        var man: [String: Any] = [
            "format": bundleFormat, "schema": 1.0, "id": info.id, "name": info.name, "version": Double(info.version),
            "author": info.author ?? "", "description": info.descriptionText ?? "",
            "items": ["animations": Double(info.animations), "effects": Double(info.effects), "transitions": Double(info.transitions),
                      "textAnimations": Double(info.textAnimations)],
            "package": "package.json"
        ]
        if picture != nil { man["preview"] = "preview.jpg" }

        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("creator-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        do {
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
            try Data(try pretty(man).utf8).write(to: temp.appendingPathComponent("manifest.json"))
            try Data(draft.utf8).write(to: temp.appendingPathComponent("package.json"))
            if let picture { try picture.write(to: temp.appendingPathComponent("preview.jpg")) }
            let zipURL = temp.appendingPathComponent("bundle.zip")
            let writer = try ZipArchiveWriter(url: zipURL)
            for name in ["manifest.json", "package.json"] + (picture != nil ? ["preview.jpg"] : []) {
                try writer.addFile(at: temp.appendingPathComponent(name), as: name, modified: nil, store: false,
                                   progress: { _ in }, isCancelled: { false })
            }
            try writer.finish()
            try? fm.removeItem(at: out)
            try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: zipURL, to: out)
        } catch let e as ClipAnimationFormatError {
            throw e
        } catch {
            throw ClipAnimationFormatError(Lf("Couldn't write the file: %@", "\(error.localizedDescription)"))
        }
    }

    /// The text of one named entry (read from the zip; only that entry is extracted, and only up to `limit` bytes).
    private static func entryText(_ reader: ZipArchiveReader, _ name: String, limit: Int) throws -> String? {
        guard let entry = reader.entries.first(where: { $0.path == name && !$0.isDirectory }) else { return nil }
        guard entry.uncompressedSize <= UInt64(limit) else { throw ClipAnimationFormatError(L("The file is too large.")) }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("creator-entry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try reader.extract(entry, to: temp, progress: { _ in }, isCancelled: { false })
        guard let data = try? Data(contentsOf: temp), let text = String(data: data, encoding: .utf8) else {
            throw ClipAnimationFormatError(L("Couldn't read the file."))
        }
        return text
    }

    /// True when this zip is a package bundle (has the manifest) and not an animation pack.
    static func isBundle(_ zip: URL) -> Bool {
        guard let reader = try? ZipArchiveReader(url: zip),
              let manifest = try? entryText(reader, "manifest.json", limit: 100_000),
              let man = try? ClipAnimationLoader.parseObject(manifest) else { return false }
        return man["format"] as? String == bundleFormat
    }

    /// The package.json text of a bundle.
    static func readBundlePackage(_ zip: URL) throws -> String {
        let notBundle = ClipAnimationFormatError(L("This is not an OpenEditz package bundle."))
        let reader: ZipArchiveReader
        do { reader = try ZipArchiveReader(url: zip) } catch { throw ClipAnimationFormatError(error.localizedDescription) }
        do {
            guard let manifest = try entryText(reader, "manifest.json", limit: 100_000),
                  let pkg = try entryText(reader, "package.json", limit: SharedPackage.maxChars * 4) else { throw notBundle }
            guard try ClipAnimationLoader.parseObject(manifest)["format"] as? String == bundleFormat else { throw notBundle }
            return pkg
        } catch let e as ClipAnimationFormatError {
            throw e
        } catch {
            throw ClipAnimationFormatError(error.localizedDescription)
        }
    }

    /// Installs a bundle (the same all-or-nothing validation as any package).
    @discardableResult
    static func importBundle(_ zip: URL, into dir: URL = SharedPackage.directory) throws -> SharedPackageInfo {
        try SharedPackage.install(try readBundlePackage(zip), into: dir)
    }

    // MARK: Helpers

    private static func checkSection(_ section: String) throws {
        guard sections.contains(section) else { throw ClipAnimationFormatError(Lf("Unknown section: %@", "\(section)")) }
    }

    private static func find(_ top: [String: Any], _ section: String, _ id: String) -> [String: Any]? {
        ((top[section] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }.first { $0["id"] as? String == id }
    }

    /// True when the app already has an item with this id (so a package using it would be refused).
    private static func takenByApp(_ section: String, _ id: String) -> Bool {
        switch section {
        case "animations": return ClipAnimationLoader.get(id) != nil
        case "effects": return EffectStyleLoader.get(id) != nil
        case "transitions": return TransitionStyleLoader.get(id) != nil
        default: return SharedPackage.textAnimation(id) != nil
        }
    }

    /// The same value with its numbers as decimals: JSONSerialization writes the Double 0.03 as 0.029999999999999999.
    private static func asTyped(_ value: Any) -> Any {
        switch value {
        case let b as Bool: return b
        case let d as Double where d.isFinite: return NSDecimalNumber(string: "\(d)", locale: Locale(identifier: "en_US_POSIX"))
        case let m as [String: Any]: return m.mapValues(asTyped)
        case let a as [Any]: return a.map(asTyped)
        default: return value
        }
    }

    /// Indented json (keys sorted) for the editor and the files.
    static func pretty(_ object: [String: Any]) throws -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: asTyped(object), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { throw ClipAnimationFormatError(L("The text could not be written.")) }
        return text
    }
}
