import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Photos & Videos picker
//
// iOS keeps the camera roll apart from the Files app, so importing has two doors: "Files" (the file
// importer: iCloud Drive, On My iPhone, other apps) and "Photos & Videos" (this picker).
//
// It is the system's PHPickerViewController, so the app needs no Photos permission and only ever sees
// what the person ticks. Each pick is copied out of the picker's short-lived file into a temp folder
// (the picker deletes its own file as soon as the callback returns) and handed back as plain file URLs,
// so everything downstream (copy into the project, probe, add the clip) is the same code the file
// importer already feeds. The original is delivered as it is (`.current`): no re-encoding of videos.

struct PhotoLibraryPicker: UIViewControllerRepresentable {
    /// Called once with the copied files (empty when the person cancelled) or the first error.
    var onFinish: (Result<[URL], Error>) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = 0                       // as many as the person wants
        configuration.preferredAssetRepresentationMode = .current
        configuration.selection = .ordered                     // numbered ticks, delivered in the order picked
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) { }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onFinish: (Result<[URL], Error>) -> Void
        init(onFinish: @escaping (Result<[URL], Error>) -> Void) { self.onFinish = onFinish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !results.isEmpty else { onFinish(.success([])); return }
            let folder = PhotoLibraryPicker.newTempFolder()
            let group = DispatchGroup()
            let box = PickBox(count: results.count)

            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                // A video first (a Live Photo also carries a still), otherwise the picture; the supertype id lets the provider pick
                // the real format (HEIC, JPEG, PNG, MOV, MP4 ...) and the file keeps its own extension.
                let typeId: String
                if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) { typeId = UTType.movie.identifier }
                else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) { typeId = UTType.image.identifier }
                else { continue }

                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
                    defer { group.leave() }
                    guard let url else {
                        box.fail(error)
                        return
                    }
                    // This runs before the picker removes `url`; copy it now. Own sub-folder per pick so two files with the same name can't clash.
                    let own = folder.appendingPathComponent(String(index), isDirectory: true)
                    do {
                        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
                        let copy = own.appendingPathComponent(url.lastPathComponent)
                        try? FileManager.default.removeItem(at: copy)
                        try FileManager.default.copyItem(at: url, to: copy)
                        box.set(copy, at: index)
                    } catch {
                        box.fail(error)
                    }
                }
            }

            group.notify(queue: .main) { [onFinish] in
                let (urls, failure) = box.snapshot()
                if urls.isEmpty, let failure { onFinish(.failure(failure)) }
                else { onFinish(.success(urls)) }
            }
        }
    }
    
    /// The copies made so far, filled from the picker's background threads.
    private final class PickBox: @unchecked Sendable {
        private let lock = NSLock()
        private var copies: [URL?]
        private var failure: Error?
        init(count: Int) { copies = Array(repeating: nil, count: count) }
        func set(_ url: URL, at index: Int) { lock.lock(); copies[index] = url; lock.unlock() }
        func fail(_ error: Error?) { lock.lock(); if failure == nil { failure = error }; lock.unlock() }
        func snapshot() -> ([URL], Error?) { lock.lock(); defer { lock.unlock() }; return (copies.compactMap { $0 }, failure) }
    }

    // MARK: Temp files

    private static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PhotoPicks", isDirectory: true)
    }

    /// A fresh folder for one pick. Folders older than a day are removed first (a running import still needs its own files).
    static func newTempFolder() -> URL {
        let manager = FileManager.default
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        let limit = Date().addingTimeInterval(-24 * 3600)
        for old in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            if date < limit { try? manager.removeItem(at: old) }
        }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

// MARK: - "Photos & Videos or Files?" on the import buttons

/// Shows the choice, then the matching picker. Used by every "add media" button so they all behave the same.
struct MediaSourceChooser: ViewModifier {
    @Binding var isPresented: Bool
    /// "Files": the caller turns its file importer on.
    var onFiles: () -> Void
    /// What happens with the photos / videos picked (the same handler as the file importer's).
    var onPhotos: (Result<[URL], Error>) -> Void

    @State private var showPhotos = false

    func body(content: Content) -> some View {
        content
            .background(Color.clear.confirmationDialog("Add media", isPresented: $isPresented, titleVisibility: .visible) {
                Button("Photos & Videos") { later { showPhotos = true } }
                Button("Files") { later(onFiles) }
                Button("Cancel", role: .cancel) { }
            })
            .background(Color.clear.sheet(isPresented: $showPhotos) {
                PhotoLibraryPicker { result in
                    showPhotos = false
                    if case .success(let urls) = result, urls.isEmpty { return }      // cancelled
                    onPhotos(result)
                }
                .ignoresSafeArea()
            })
    }

    /// A presentation started while the dialog is still closing is dropped by SwiftUI; wait a beat.
    private func later(_ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
}

extension View {
    func mediaSourceChooser(isPresented: Binding<Bool>, onFiles: @escaping () -> Void,
                            onPhotos: @escaping (Result<[URL], Error>) -> Void) -> some View {
        modifier(MediaSourceChooser(isPresented: isPresented, onFiles: onFiles, onPhotos: onPhotos))
    }
}
