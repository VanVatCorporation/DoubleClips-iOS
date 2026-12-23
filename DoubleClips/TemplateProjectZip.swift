import Foundation

// MARK: - "Edit with my resources": the author's project as a ZIP that goes up with a template
//
// The same ZIP Android and desktop make (TemplateProjectZip.java), read by every app's normal project import.
//
// Unlike a backup it goes to strangers, so it holds only what the timeline USES: the timeline, the canvas settings, the media, fonts and
// cut-outs of its clips (media the project only links to is put in as a real file). Left out: media that is in the project but on no
// clip, the version history, earlier exports, caches, and every path of this device.

enum TemplateProjectZip {

    /// The multipart part the ZIP is posted as.
    static let partName = "projectZip"
    static let postedName = "project.zip"

    struct Contents {
        /// The timeline without anything that only means something on this device.
        let timelineJSON: Data
        /// Path inside the project folder -> the file on this device.
        let files: [(entry: String, url: URL)]
        /// Media the timeline uses that isn't on this device any more.
        let missing: [String]
        let bytes: Int64
        let durationMs: Int64
    }

    /// `timelineJSON` is the project's own timeline ({"tracks":[...]}), not the posted one: that one has other file names.
    static func collect(projectPath: String, timelineJSON: Data) throws -> Contents {
        guard var timeline = (try? JSONSerialization.jsonObject(with: timelineJSON)) as? [String: Any],
              var tracks = timeline["tracks"] as? [[String: Any]] else {
            throw ZipError.io(L("The timeline couldn't be read."))
        }
        let project = URL(fileURLWithPath: projectPath, isDirectory: true)
        let cutouts = ((try? FileManager.default.contentsOfDirectory(at: project.appendingPathComponent("Cutouts"),
                                                                     includingPropertiesForKeys: nil)) ?? []).filter(isFile)
        var files: [(entry: String, url: URL)] = []
        var taken = Set<String>()
        var missing: [String] = []
        var end = 0.0

        func add(_ entry: String, _ url: URL) {
            if isFile(url), taken.insert(entry).inserted { files.append((entry, url)) }
        }
        func addMedia(_ name: String) {
            guard !taken.contains("Clips/" + name), !missing.contains(name) else { return }
            let url = ProjectLibrary.mediaURL(projectPath, name)
            if isSafe(name), isFile(url) { add("Clips/" + name, url) } else { missing.append(name) }
        }
        /// A font of the project goes along; one from elsewhere on this device can't, and its path means nothing there: the family name stays.
        func keepFont(_ holder: inout [String: Any], _ key: String) {
            guard let font = holder[key] as? String, !font.isEmpty else { return }
            let absolute = font.hasPrefix("/") || font.hasPrefix("\\") || font.dropFirst().first == ":"
            if absolute || !isSafe(font) { holder[key] = nil } else { add(font, project.appendingPathComponent(font)) }
        }

        for t in tracks.indices {
            guard var clips = tracks[t]["clips"] as? [[String: Any]] else { continue }
            for c in clips.indices {
                end = max(end, number(clips[c]["startTime"]) + number(clips[c]["duration"]))
                clips[c]["reversedCopy"] = nil                                  // the editor makes it again
                let name = clips[c]["clipName"] as? String ?? ""
                if ["VIDEO", "IMAGE", "AUDIO"].contains(clips[c]["type"] as? String ?? ""), !name.isEmpty { addMedia(name) }
                if let texture = clips[c]["textureClipName"] as? String, !texture.isEmpty { addMedia(texture) }
                keepFont(&clips[c], "textFontFile")
                if var style = clips[c]["textStyle"] as? [String: Any] {
                    keepFont(&style, "fontFile")
                    keepFont(&style, "fontPath")
                    clips[c]["textStyle"] = style
                }
                if clips[c]["removeBackground"] as? Bool == true {
                    // The finished cut-outs and the brush strokes, not the raw masks: those are only needed to redo it.
                    let base = (name as NSString).deletingPathExtension
                    let flat = base.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
                    for url in cutouts {
                        let n = url.lastPathComponent
                        if Set([base, flat]).contains(where: { (n.hasPrefix($0 + "_cutout") || n.hasPrefix($0 + "_strokes_")) && !n.hasPrefix($0 + "_cutout_raw") }) {
                            add("Cutouts/" + n, url)
                        }
                    }
                }
            }
            tracks[t]["clips"] = clips
        }
        timeline["tracks"] = tracks
        add("project.settings", project.appendingPathComponent("project.settings"))
        add("preview.png", project.appendingPathComponent("preview.png"))
        return Contents(timelineJSON: try JSONSerialization.data(withJSONObject: timeline), files: files, missing: missing,
                        bytes: files.reduce(0) { $0 + size($1.url) }, durationMs: Int64((end * 1000).rounded()))
    }

    /// Blocking. Writes the ZIP (one folder named after the template, like every project export) and returns it; the caller deletes it.
    /// A failed or cancelled one is deleted here.
    static func write(_ contents: Contents, title: String, progress: @escaping (Double) -> Void,
                      isCancelled: @escaping () -> Bool) throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("template-project-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let margin: Int64 = 50 * 1024 * 1024
        // twice: the upload's body is written to a file as well
        if let available = try? work.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, available < contents.bytes * 2 + margin {
            throw ZipError.notEnoughSpace(needed: contents.bytes * 2, available: available)
        }

        let clean = ProjectData.sanitizedFolderName(title)
        let name = clean.isEmpty ? "Template" : clean
        let properties = ProjectData(projectPath: "", projectTitle: name,       // the app that opens it writes its own path
                                     projectTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
                                     projectSize: contents.bytes, projectDuration: contents.durationMs)
        let propertiesURL = work.appendingPathComponent(Constants.DEFAULT_PROJECT_PROPERTIES_FILENAME)
        let timelineURL = work.appendingPathComponent(Constants.DEFAULT_TIMELINE_FILENAME)
        try JSONEncoder().encode(properties).write(to: propertiesURL)
        try contents.timelineJSON.write(to: timelineURL)

        let output = fm.temporaryDirectory.appendingPathComponent("template-project-\(UUID().uuidString).zip")
        let writer = try ZipArchiveWriter(url: output)
        var done: Int64 = 0
        do {
            for (entry, url) in [(propertiesURL.lastPathComponent, propertiesURL), (timelineURL.lastPathComponent, timelineURL)] + contents.files.map({ ($0.entry, $0.url) }) {
                if isCancelled() { throw ZipError.cancelled }
                let compressed = ["mp4", "mov", "m4v", "mkv", "webm", "3gp", "m4a", "mp3", "aac", "ogg", "opus", "flac",
                                  "jpg", "jpeg", "png", "heic", "gif", "webp"].contains(url.pathExtension.lowercased())
                try writer.addFile(at: url, as: name + "/" + entry, modified: nil, store: compressed,
                                   progress: { read in
                                       done += Int64(read)
                                       progress(min(1, Double(done) / Double(max(1, contents.bytes))))
                                   }, isCancelled: isCancelled)
            }
            try writer.finish()
        } catch {
            writer.abort()
            try? fm.removeItem(at: output)
            throw error
        }
        return output
    }

    private static func isFile(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
    }

    private static func isSafe(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains("..")
    }

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }
}
