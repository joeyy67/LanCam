import Foundation
import Network

struct DiscoveredServer: Identifiable, Hashable {
    let id: String
    let name: String
    let endpoint: NWEndpoint

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: DiscoveredServer, rhs: DiscoveredServer) -> Bool {
        lhs.id == rhs.id
    }
}

@MainActor
final class BonjourBrowser: ObservableObject {
    @Published var servers: [DiscoveredServer] = []

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "io.lancam.bonjour", qos: .utility)

    nonisolated init() {}

    func start() {
        stop()
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_lancam._tcp", domain: nil)
        let params = NWParameters()
        params.includePeerToPeer = false
        let browser = NWBrowser(for: descriptor, using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let list: [DiscoveredServer] = results.compactMap { result in
                if case let .service(name, type, domain, _) = result.endpoint {
                    return DiscoveredServer(
                        id: "\(name).\(type).\(domain)",
                        name: name,
                        endpoint: result.endpoint
                    )
                }
                return nil
            }.sorted { $0.name < $1.name }

            Task { @MainActor [weak self] in
                self?.servers = list
            }
        }

        browser.start(queue: queue)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}
