import Foundation
import Network
import Combine

/// Finds the projects hosted on this network right now (Bonjour service `_doubleclips._tcp`).
@MainActor
final class LanFinder: ObservableObject {
    struct Found: Identifiable, Equatable {
        let id: String, project: String, host: String
        let endpoint: NWEndpoint
    }

    @Published private(set) var found: [Found] = []
    /// The person did not let the app reach devices on this network.
    @Published private(set) var denied = false
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_doubleclips._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let all = results.prefix(100).compactMap { r -> Found? in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                var project = "", host = ""
                if case .bonjour(let txt) = r.metadata { project = LanLink.clean(txt["project"] ?? "", 100); host = LanLink.clean(txt["host"] ?? "", 100) }
                return Found(id: name, project: project.isEmpty ? LanLink.clean(name, 100) : project, host: host, endpoint: r.endpoint)
            }
            // The same host seen over two networks (Wi-Fi and cable) is one row.
            let one = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }).values.sorted { ($0.project, $0.id) < ($1.project, $1.id) }
            MainActor.assumeIsolated { self?.found = one; self?.denied = false }
        }
        b.stateUpdateHandler = { [weak self] s in
            var no = false
            if case .waiting(let e) = s, case .dns(let code) = e, code == -65570 { no = true }   // kDNSServiceErr_PolicyDenied
            MainActor.assumeIsolated { self?.denied = no }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() { browser?.cancel(); browser = nil }
}
