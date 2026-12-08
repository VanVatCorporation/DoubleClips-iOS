import SwiftUI
import UniformTypeIdentifiers

// MARK: - Clip and track files (Android: exportSingularClip / importSingularClip / exportSingularTrack / importSingularTrack;
//                              Desktop: "Export clip..." / "Import clip..." / "Export track..." / "Import track...")
//
// A clip file is one clip in the project file's JSON layout (several selected clips: a JSON array, which Desktop and iOS read; Android
// reads one clip). A track file is one track in the same layout. Both are named like Android names them.

/// A JSON file waiting to be saved: its bytes and the name offered in the save sheet.
struct JSONExport: Identifiable {
    let id = UUID()
    let name: String
    let data: Data
}

enum JSONImportKind { case clip, track }

/// The bytes of a JSON file, for SwiftUI's file exporter.
struct JSONExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// The save sheet, the open sheet and the message of the clip / track file exchange. The sheets sit on their own background views:
/// SwiftUI only honours one file importer / exporter per view, and the editor's own media importer is on the main one.
struct FileExchangeDialogs: ViewModifier {
    @Binding var export: JSONExport?
    @Binding var showImporter: Bool
    let importKind: JSONImportKind
    @Binding var note: String?
    let onImport: (JSONImportKind, URL) -> Void

    func body(content: Content) -> some View {
        content
            .background(Color.clear.fileExporter(
                isPresented: Binding(get: { export != nil }, set: { if !$0 { export = nil } }),
                document: JSONExportDocument(data: export?.data ?? Data()),
                contentType: .json,
                defaultFilename: export?.name ?? "export"
            ) { result in
                if case .failure(let error) = result { note = error.localizedDescription }
            })
            .background(Color.clear.fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls): if let url = urls.first { onImport(importKind, url) }
                case .failure(let error): note = error.localizedDescription
                }
            })
            .alert("Couldn't do that", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(note ?? "")
            }
    }
}

/// A file name that every system accepts.
func safeExportFileName(_ text: String) -> String {
    let bad = CharacterSet(charactersIn: "\\/:*?\"<>|")
    let cleaned = text.components(separatedBy: bad).joined(separator: "_").trimmingCharacters(in: .whitespaces)
    return cleaned.isEmpty ? "clip" : cleaned
}

func prettyJSON<T: Encodable>(_ value: T) -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try? encoder.encode(value)
}
