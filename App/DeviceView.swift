import ADBKit
import ScrcpyProtocol
import SwiftUI

struct DeviceView: View {
    let name: String
    let session: DeviceSession
    let onPair: () -> Void
    @State private var showsTerminal = false

    var body: some View {
        Group {
            switch session.phase {
            case .connected(let info):
                Group {
                    if showsTerminal {
                        ShellView(session: session)
                    } else {
                        ContentUnavailableView {
                            Label("Connected", systemImage: "rectangle.on.rectangle")
                        } actions: {
                            Button("Start Mirroring") { session.startMirroring() }.buttonStyle(.borderedProminent)
                        }
                    }
                }
                    .safeAreaInset(edge: .top) {
                        if !info.isEncrypted {
                            Label("Not encrypted. Use only on a network that you trust.", systemImage: "lock.open")
                                .font(.footnote)
                                .padding(8)
                                .frame(maxWidth: .infinity)
                                .background(.yellow.opacity(0.25))
                        }
                    }
            case .connecting:
                waiting("Connecting…")
            case .reconnecting:
                waiting("Reconnecting…")
            case .awaitingApproval:
                waiting("Tap “Allow” on the phone.")
            case .disconnected(let error):
                ContentUnavailableView {
                    Label(error == nil ? "Not Connected" : "Connection Failed", systemImage: "candybarphone")
                } description: {
                    if let error { Text(error.localizedDescription) }
                } actions: {
                    if error == .notPaired {
                        Button("Pair", action: onPair).buttonStyle(.borderedProminent)
                    }
                    Button(error == nil ? "Connect" : "Try Again") { session.connect() }
                }
            }
        }
        .fullScreenCover(isPresented: Binding { session.mirror != nil } set: { if !$0 { session.stopMirroring() } }) {
            if let mirror = session.mirror {
                MirrorView(mirror: mirror, isReconnecting: session.phase == .reconnecting) {
                    session.startMirroring($0, mirror.options)
                } onClose: {
                    session.stopMirroring()
                }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case .connected = session.phase {
                Button("Mirror", systemImage: "rectangle.on.rectangle") {
                    session.startMirroring()
                }
                Toggle("Terminal", systemImage: "terminal", isOn: $showsTerminal)
                Button("Disconnect") { session.disconnect() }
            }
        }
    }

    private func waiting(_ text: String) -> some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(text)
            Button("Cancel") { session.disconnect() }
        }
    }
}

private struct ShellView: View {
    let session: DeviceSession
    @State private var command = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(session.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("$ " + entry.command).bold()
                        if !entry.output.isEmpty { Text(entry.output) }
                        if let error = entry.error {
                            Text(error).foregroundStyle(.red)
                        } else if let code = entry.exitCode, code != 0 {
                            Text("Exit code \(code)").foregroundStyle(.red)
                        }
                    }
                }
            }
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .defaultScrollAnchor(.bottom)
        .safeAreaInset(edge: .bottom) {
            HStack {
                TextField("Shell command", text: $command)
                    .font(.body.monospaced())
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isFocused)
                    .onSubmit(run)
                if session.isRunningCommand {
                    Button("Stop", role: .destructive) { session.stopCommand() }
                } else {
                    Button("Run", action: run).disabled(trimmed.isEmpty)
                }
            }
            .padding()
            .background(.bar)
        }
        .onAppear { isFocused = true }
    }

    private var trimmed: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func run() {
        isFocused = true
        guard !trimmed.isEmpty, !session.isRunningCommand else { return }
        session.run(trimmed)
        command = ""
    }
}
