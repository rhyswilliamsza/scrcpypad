import ADBKit
import SwiftUI

struct DeviceListView: View {
    @Environment(AppModel.self) private var model
    @State private var isPairing = false
    @State private var isAdding = false
    @State private var isShowingSettings = false
    @State private var newAddress = ""

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selection) {
                if model.isNetworkDenied {
                    Section {
                        Text(ADBError.localNetworkDenied.localizedDescription)
                        Button("Open Settings") {
                            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                        }
                    }
                }
                if !model.pairingServices.isEmpty {
                    Section {
                        Button("Enter Pairing Code", systemImage: "lock.open") { isPairing = true }
                    } footer: {
                        Text("A phone shows a pairing code.")
                    }
                }
                Section {
                    ForEach(model.devices) { device in
                        DeviceRow(device: device).tag(device.id)
                            .swipeActions {
                                if model.isManual(device) {
                                    Button("Remove", role: .destructive) { model.remove(device) }
                                }
                            }
                    }
                } footer: {
                    if model.devices.isEmpty {
                        Text("On the phone, turn on Wireless debugging in Developer options.")
                    }
                }
            }
            .navigationTitle("Phones")
            .toolbar {
                Button("Settings", systemImage: "gearshape") { isShowingSettings = true }
                Menu("Add Phone", systemImage: "plus") {
                    Button("Pair with Code…", systemImage: "lock.open") { isPairing = true }
                    Button("Connect by Address…", systemImage: "network") { isAdding = true }
                }
            }
        } detail: {
            if let device = model.devices.first(where: { $0.id == model.selection }) {
                DeviceView(name: model.name(of: device), session: model.session(for: device)) { isPairing = true }
                    .id(device.id)
            } else {
                ContentUnavailableView(
                    "No Phone Selected", systemImage: "candybarphone", description: Text("Select a phone."))
            }
        }
        .sheet(isPresented: $isPairing) { PairingView() }
        .sheet(isPresented: $isShowingSettings) { SettingsView() }
        .alert("Connect by Address", isPresented: $isAdding) {
            TextField("192.168.1.20:5555", text: $newAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) { newAddress = "" }
            Button("Add") {
                if let address = Address(newAddress, defaultPort: 5555) { model.add(address) }
                newAddress = ""
            }
            .disabled(Address(newAddress, defaultPort: 5555) == nil)
        } message: {
            Text("Use this if the phone is not in the list.")
        }
    }
}

private struct DeviceRow: View {
    @Environment(AppModel.self) private var model
    let device: Device

    var body: some View {
        VStack(alignment: .leading) {
            Text(model.name(of: device))
            Text(status).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var status: String {
        switch model.existingSession(for: device.id)?.phase {
        case .connected: "Connected"
        case .connecting, .reconnecting, .awaitingApproval: "Connecting…"
        case .disconnected, nil:
            switch device.source {
            case .discovered(let service): service.kind == .legacy ? "Nearby, not encrypted" : "Nearby"
            case .manual: "Added by address"
            }
        }
    }
}
