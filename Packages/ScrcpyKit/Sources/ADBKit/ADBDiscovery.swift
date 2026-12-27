import Foundation
import Network

public struct ADBService: Hashable, Sendable, Identifiable {
    public enum Kind: String, CaseIterable, Sendable {
        case connect = "_adb-tls-connect._tcp"
        /// Available only while the device shows a pairing code.
        case pairing = "_adb-tls-pairing._tcp"
        /// `adb tcpip 5555` mode, not encrypted.
        case legacy = "_adb._tcp"
    }

    public var kind: Kind
    public var name: String
    public var endpoint: NWEndpoint

    public var id: String { "\(kind.rawValue)/\(name)" }

    public init(kind: Kind, name: String, endpoint: NWEndpoint? = nil) {
        self.kind = kind
        self.name = name
        self.endpoint = endpoint ?? .service(name: name, type: kind.rawValue, domain: "local.", interface: nil)
    }
}

/// Each connection resolves the name again, so a new port is not a problem.
public enum ADBDiscovery {
    public struct Snapshot: Equatable, Sendable {
        public var services: [ADBService] = []
        public var isDenied = false
    }

    public static func snapshots() -> AsyncStream<Snapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let browsers = Browsers(continuation)
            continuation.onTermination = { _ in browsers.cancel() }
            browsers.start()
        }
    }

    /// Use the state only on `queue`.
    private final class Browsers: @unchecked Sendable {
        private let queue = DispatchQueue(label: "adb.discovery")
        private let continuation: AsyncStream<Snapshot>.Continuation
        private var browsers: [ADBService.Kind: NWBrowser] = [:]
        private var found: [ADBService.Kind: [ADBService]] = [:]
        private var denied: Set<ADBService.Kind> = []
        private var isCancelled = false

        init(_ continuation: AsyncStream<Snapshot>.Continuation) { self.continuation = continuation }

        func start() { queue.async { ADBService.Kind.allCases.forEach(self.browse) } }

        func cancel() {
            queue.async {
                self.isCancelled = true
                self.browsers.values.forEach { $0.cancel() }
                self.browsers = [:]
            }
        }

        private func browse(_ kind: ADBService.Kind) {
            guard !isCancelled else { return }
            let browser = NWBrowser(for: .bonjour(type: kind.rawValue, domain: nil), using: NWParameters())
            browsers[kind] = browser
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self else { return }
                found[kind] = results.compactMap { result in
                    guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                    return ADBService(kind: kind, name: name, endpoint: result.endpoint)
                }
                publish()
            }
            browser.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    denied.remove(kind)
                    publish()
                case .waiting(.dns(let code)) where code == kDNSServiceErr_PolicyDenied:
                    denied.insert(kind)
                    publish()
                case .failed:
                    // Occurs after the system suspends the app.
                    browser.cancel()
                    found[kind] = []
                    publish()
                    queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.browse(kind) }
                default:
                    break
                }
            }
            browser.start(queue: queue)
        }

        private func publish() {
            let services = found.values.flatMap { $0 }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
            continuation.yield(Snapshot(services: services, isDenied: !denied.isEmpty))
        }
    }
}
