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
                            Platform.openPrivacySettings()
                        }
                    }
                }
                Section {
                    ForEach(model.devices) { device in
                        DeviceRow(device: device).tag(device.id)
                            .swipeActions { removeButton(device) }
                            .contextMenu { removeButton(device) }
                    }
                } footer: {
                    if model.devices.isEmpty {
                        Text("On the phone, turn on Wireless debugging in Developer options.")
                    }
                }
                // Last, because it comes and goes and must not move the phones.
                if !model.pairingServices.isEmpty {
                    Section {
                        Button("Enter Pairing Code", systemImage: "lock.open") { isPairing = true }
                    }
                }
            }
            .navigationTitle("Phones")
            .toolbar(hidesToolbar ? .hidden : .automatic, for: .navigationBar)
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
                    .toolbar(hidesToolbar ? .hidden : .automatic, for: .navigationBar)
            } else {
                ContentUnavailableView("No Phone Selected", systemImage: "candybarphone")
            }
        }
        .sheet(isPresented: $isPairing) {
            // On a Mac, the sheet does not get the model from this view.
            PairingView().environment(model)
        }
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

    /// On a Mac, the toolbar stays above the mirror, also in full screen.
    private var hidesToolbar: Bool {
        guard Platform.isMac, let selection = model.selection else { return false }
        return model.existingSession(for: selection)?.mirror != nil
    }

    @ViewBuilder private func removeButton(_ device: Device) -> some View {
        if model.isManual(device) {
            Button("Remove", role: .destructive) { model.remove(device) }
        }
    }
}

private struct DeviceRow: View {
    @Environment(AppModel.self) private var model
    let device: Device

    var body: some View {
        // One line, so the row keeps its height when the status changes.
        HStack {
            Text(model.name(of: device)).truncationMode(.middle)
            Spacer()
            if let status { Text(status).foregroundStyle(.secondary).layoutPriority(1) }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    /// Nothing for a phone in its usual state.
    private var status: String? {
        switch model.existingSession(for: device.id)?.phase {
        case .connected: "Connected"
        case .connecting, .reconnecting, .awaitingApproval: "Connecting…"
        case .disconnected, nil:
            if case .discovered(let service) = device.source, service.kind == .legacy { "Not encrypted" } else { nil }
        }
    }
}
