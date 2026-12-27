import ADBKit
import Network
import Observation
import UIKit

struct Device: Identifiable, Hashable {
    enum Source: Hashable {
        case discovered(ADBService)
        case manual(host: String, port: UInt16)
    }

    var source: Source

    var id: String {
        switch source {
        case .discovered(let service): service.id
        case .manual(let host, let port): "\(host):\(port)"
        }
    }

    var fallbackName: String {
        switch source {
        case .discovered(let service): service.name
        case .manual(let host, let port): "\(host):\(port)"
        }
    }

    var endpoint: NWEndpoint {
        switch source {
        case .discovered(let service): service.endpoint
        case .manual(let host, let port): .hostPort(host: .init(host), port: .init(rawValue: port)!)
        }
    }
}

struct Address: Codable, Hashable {
    var host: String
    var port: UInt16

    init?(_ text: String, defaultPort: UInt16? = nil) {
        let text = text.trimmingCharacters(in: .whitespaces)
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty, !text.contains(" ") else { return nil }
        switch parts.count {
        case 1:
            guard let defaultPort else { return nil }
            port = defaultPort
        case 2:
            guard let number = UInt16(parts[1]), number > 0 else { return nil }
            port = number
        default:
            return nil
        }
        host = String(first)
    }
}

@MainActor @Observable
final class AppModel {
    private(set) var devices: [Device] = []
    private(set) var pairingServices: [ADBService] = []
    private(set) var isNetworkDenied = false
    /// By device ID.
    private(set) var modelNames: [String: String]
    var selection: Device.ID?

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            sessions.values.forEach { $0.setActive(isActive) }
        }
    }

    private var discovered: [ADBService] = []
    private var manual: [Address]
    private var sessions: [Device.ID: DeviceSession] = [:]
    private var loadedKey: ADBKey?
    private let defaults = UserDefaults.standard

    init() {
        modelNames = defaults.dictionary(forKey: "modelNames") as? [String: String] ?? [:]
        manual = defaults.data(forKey: "manualDevices")
            .flatMap { try? JSONDecoder().decode([Address].self, from: $0) } ?? []
        updateDevices()
    }

    func key() throws -> ADBKey {
        if let loadedKey { return loadedKey }
        let key = try KeychainKeyStore(tag: "ScrcpyPad.adb-key").loadOrCreate(comment: "ScrcpyPad@\(UIDevice.current.model)")
        loadedKey = key
        return key
    }

    // MARK: Devices

    func discover() async {
        for await snapshot in ADBDiscovery.snapshots() {
            pairingServices = snapshot.services.filter { $0.kind == .pairing }
            discovered = snapshot.services.filter { $0.kind != .pairing }
            isNetworkDenied = snapshot.isDenied
            updateDevices()
        }
    }

    private func updateDevices() {
        let listed = discovered.map { Device(source: .discovered($0)) }
            + manual.map { Device(source: .manual(host: $0.host, port: $0.port)) }
        // The mirror closes if its device goes away, so keep a device that is in use.
        let inUse = devices.filter { device in
            sessions[device.id]?.isInUse == true && !listed.contains { $0.id == device.id }
        }
        devices = listed + inUse
    }

    func name(of device: Device) -> String { modelNames[device.id] ?? device.fallbackName }

    func isManual(_ device: Device) -> Bool {
        if case .manual = device.source { true } else { false }
    }

    func add(_ address: Address) {
        if !manual.contains(address) { manual.append(address) }
        saveManual()
        selection = "\(address.host):\(address.port)"
    }

    func remove(_ device: Device) {
        guard case .manual(let host, let port) = device.source else { return }
        manual.removeAll { $0.host == host && $0.port == port }
        sessions.removeValue(forKey: device.id)?.disconnect()
        if selection == device.id { selection = nil }
        saveManual()
    }

    private func saveManual() {
        defaults.set(try? JSONEncoder().encode(manual), forKey: "manualDevices")
        updateDevices()
    }

    // MARK: Sessions

    /// Keeps the session if the phone stops its advertisement for a short time.
    func session(for device: Device) -> DeviceSession {
        if let session = sessions[device.id] { return session }
        let session = DeviceSession(
            endpoint: device.endpoint, key: { [unowned self] in try key() },
            onConnect: { [unowned self] info in
                guard !info.model.isEmpty else { return }
                modelNames[device.id] = info.model
                defaults.set(modelNames, forKey: "modelNames")
            })
        session.setActive(isActive)
        sessions[device.id] = session
        return session
    }

    func existingSession(for id: Device.ID) -> DeviceSession? { sessions[id] }

    func pair(with endpoint: NWEndpoint, code: String) async throws {
        let guid = try await ADBPairing.pair(with: endpoint, code: code, key: key())
        guard !guid.isEmpty,
            let device = devices.first(where: {
                if case .discovered(let service) = $0.source { service.kind == .connect && service.name.hasPrefix(guid) }
                else { false }
            })
        else { return }
        selection = device.id
        let session = session(for: device)
        Task {
            // The mirror cannot open while the pairing sheet is open.
            try? await Task.sleep(for: .seconds(1))
            session.connect()
        }
    }
}
