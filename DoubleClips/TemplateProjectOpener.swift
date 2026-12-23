import SwiftUI
import Combine

// MARK: - "Edit template" on the preview
//
// Downloads the project the author shared with the template (TemplateProjectZip), makes it a project of the viewer's own through the
// normal ZIP import (an existing project is never overwritten) and has HomeView open it in the editor.

@MainActor
final class TemplateProjectOpener: NSObject, ObservableObject {
    /// What it is doing and how far (nil = no percentage); nil when idle.
    @Published private(set) var status: (text: String, fraction: Double?)?
    @Published var error: String?

    private var download: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?
    private var cancellation: ProjectImporter.Cancellation?

    func open(_ template: TemplateData) {
        guard status == nil, let url = URL(string: template.projectLink) else { return }
        let cancellation = ProjectImporter.Cancellation()
        self.cancellation = cancellation
        status = (L("Downloading the project…"), nil)

        let task = URLSession.shared.downloadTask(with: url) { [weak self] file, response, error in
            // the file is gone when this returns: move it first
            let zip = FileManager.default.temporaryDirectory.appendingPathComponent("template-project-\(UUID().uuidString).zip")
            defer { try? FileManager.default.removeItem(at: zip) }
            let result = Result { () throws -> ProjectData in
                if let error { throw error }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard let file, (200...299).contains(code) else {
                    throw ZipError.io(Lf("The project couldn't be downloaded (error %lld).", Int64(code)))
                }
                try FileManager.default.moveItem(at: file, to: zip)
                return try Self.importProject(zip, cancellation: cancellation) { fraction in
                    Task { @MainActor in
                        if self?.cancellation === cancellation { self?.status = (L("Opening the project…"), fraction) }
                    }
                }
            }
            Task { @MainActor in self?.finish(result, template: template, cancellation: cancellation) }
        }
        observation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = progress.totalUnitCount > 0 ? progress.fractionCompleted : nil
            Task { @MainActor in
                if self?.cancellation === cancellation, task.state == .running { self?.status = (L("Downloading the project…"), fraction) }
            }
        }
        download = task
        task.resume()
    }

    func cancel() {
        cancellation?.cancel()
        download?.cancel()
        clear()
    }

    private func clear() {
        observation = nil
        download = nil
        cancellation = nil
        status = nil
    }

    private func finish(_ result: Result<ProjectData, Error>, template: TemplateData, cancellation: ProjectImporter.Cancellation) {
        guard self.cancellation === cancellation else {
            // cancelled in the last moment: what was made isn't wanted
            if case .success(let project) = result { try? FileManager.default.removeItem(atPath: project.projectPath) }
            return
        }
        clear()
        switch result {
        case .success(let project):
            TemplateUseCounter.increment(template.templateId)       // editing it counts as using it
            AppNotifications.shared.requestOpenProject(project.projectPath)
        case .failure(let failure):
            error = failure.localizedDescription
        }
    }

    /// Blocking.
    nonisolated static func importProject(_ zip: URL, cancellation: ProjectImporter.Cancellation,
                                          progress: @escaping (Double) -> Void) throws -> ProjectData {
        let outcome = try ProjectImporter.importZip(at: zip, progress: { progress($0.fraction) }, cancellation: cancellation)
        outcome.recoverable.forEach(ProjectImporter.discard)
        var found: ProjectData?
        for project in outcome.imported {
            let folder = URL(fileURLWithPath: project.projectPath)
            // A list of linked files only means something on the device that made it: never follow someone else's.
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(MediaLinks.fileName))
            let hasTimeline = FileManager.default.fileExists(atPath: folder.appendingPathComponent(Constants.DEFAULT_TIMELINE_FILENAME).path)
            if found == nil, hasTimeline, !project.isCreator { found = project } else { try? FileManager.default.removeItem(at: folder) }
        }
        guard let found else { throw ZipError.io(L("There is no project in the template's file.")) }
        return found
    }
}

/// The dimmed card over the preview while the project is on its way.
struct TemplateProjectOpenerOverlay: View {
    @ObservedObject var opener: TemplateProjectOpener

    var body: some View {
        if let status = opener.status {
            ZStack {
                Color.black.opacity(0.55).contentShape(Rectangle()).onTapGesture { }
                VStack(spacing: 14) {
                    Text("Edit template").font(.system(size: 18, weight: .bold))
                    if let fraction = status.fraction {
                        ProgressView(value: min(1, max(0, fraction))).tint(Color.mdPrimary)
                    } else {
                        ProgressView()
                    }
                    Text(status.text + (status.fraction.map { " \(Int($0 * 100))%" } ?? ""))
                        .font(.system(size: 13)).foregroundColor(Color.mdOnSurfaceVariant)
                    Button("Cancel", role: .cancel) { opener.cancel() }.font(.system(size: 15, weight: .semibold))
                }
                .padding(24)
                .frame(maxWidth: 320)
                .background(Color.mdSurface)
                .cornerRadius(20)
            }
        }
    }
}
