import ADBKit
import Network
import SwiftUI

struct PairingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var serviceID: ADBService.ID?
    @State private var usesAddress = false
    @State private var address = ""
    @State private var code = ""
    @State private var error: String?
    @State private var pairing: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if usesAddress {
                        TextField("IP address and port", text: $address)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else if model.pairingServices.isEmpty {
                        HStack {
                            Text("No phone found yet").foregroundStyle(.secondary)
                            Spacer()
                            ProgressView()
                        }
                    } else {
                        Picker("Phone", selection: $serviceID) {
                            ForEach(model.pairingServices) { Text(name(of: $0)).tag(Optional($0.id)) }
                        }
                    }
                    Toggle("Enter Address", isOn: $usesAddress)
                } footer: {
                    Text("On the phone, open Wireless debugging. Tap “Pair device with pairing code”.")
                }
                Section {
                    TextField("6-digit code", text: $code)
                        .keyboardType(.numberPad)
                        .font(.title2.monospacedDigit())
                        .onChange(of: code) { _, new in code = String(new.filter { "0123456789".contains($0) }.prefix(6)) }
                        .onSubmit(pair)
                } footer: {
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
            .disabled(pairing != nil)
            .navigationTitle("Pair")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        pairing?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if pairing == nil {
                        Button("Pair", action: pair).disabled(endpoint == nil || code.count != 6)
                    } else {
                        ProgressView()
                    }
                }
            }
        }
        .interactiveDismissDisabled(pairing != nil)
        .onChange(of: model.pairingServices, initial: true) { _, services in
            if !services.contains(where: { $0.id == serviceID }) { serviceID = services.first?.id }
        }
    }

    private var endpoint: NWEndpoint? {
        if usesAddress {
            // The pairing port is random.
            guard let address = Address(address), let port = NWEndpoint.Port(rawValue: address.port) else { return nil }
            return .hostPort(host: .init(address.host), port: port)
        }
        return model.pairingServices.first { $0.id == serviceID }?.endpoint
    }

    /// The pairing and connect services have the same name.
    private func name(of service: ADBService) -> String {
        model.modelNames[ADBService(kind: .connect, name: service.name).id] ?? service.name
    }

    private func pair() {
        guard pairing == nil, let endpoint, code.count == 6 else { return }
        error = nil
        pairing = Task {
            do {
                try await model.pair(with: endpoint, code: code)
                dismiss()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
                code = ""
            }
            pairing = nil
        }
    }
}
