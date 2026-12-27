import ScrcpyProtocol
import SwiftUI

struct MirrorSettings: Codable, Equatable {
    var videoCodec = VideoCodec.h264
    var megabitsPerSecond = 8
    /// In pixels.
    var longestSide = DisplaySize.safeLongestSide
    /// 0 is no limit.
    var maxFPS = 0
    var leavesRoomForHomeBar = true
    var playsAudio = true
    var audioCodec = AudioCodec.opus
    var syncsClipboard = true
    var keepsDeviceAwake = true
    /// Some phones do not permit the virtual keyboard device, and the server then stops.
    var usesHardwareKeyboard = true
    /// These change phone settings - off by default.
    var staysAwakeWhileCharging = false
    var extendsScreenTimeout = false

    private static let key = "mirrorSettings"

    static func load() -> MirrorSettings {
        // Saved values replace the defaults, so a new setting does not reset the others.
        guard let saved = UserDefaults.standard.data(forKey: key),
            let values = try? JSONSerialization.jsonObject(with: saved) as? [String: Any],
            let defaults = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Self())) as? [String: Any],
            let merged = try? JSONSerialization.data(withJSONObject: defaults.merging(values) { $1 })
        else { return Self() }
        return (try? JSONDecoder().decode(Self.self, from: merged)) ?? Self()
    }

    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }

    var serverOptions: ServerOptions {
        var options = ServerOptions()
        options.videoCodec = videoCodec
        options.videoBitRate = megabitsPerSecond * 1_000_000
        options.maxFPS = maxFPS
        options.audio = playsAudio
        options.audioCodec = audioCodec
        options.clipboardSync = syncsClipboard
        options.stayAwake = staysAwakeWhileCharging
        // Has a limit, because the phone cannot restore the setting if it restarts.
        options.screenTimeout = extendsScreenTimeout ? 120 : 0
        return options
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var settings = MirrorSettings.load()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Resolution", selection: $settings.longestSide) {
                        Text("Full").tag(DisplaySize.safeLongestSide)
                        Text("1920 pixels").tag(1920)
                        Text("1600 pixels").tag(1600)
                        Text("1280 pixels").tag(1280)
                    }
                    Picker("Bit Rate", selection: $settings.megabitsPerSecond) {
                        ForEach([2, 4, 8, 16, 32], id: \.self) { Text("\($0) Mbps").tag($0) }
                    }
                    Picker("Frame Rate", selection: $settings.maxFPS) {
                        Text("No limit").tag(0)
                        Text("60 fps").tag(60)
                        Text("30 fps").tag(30)
                    }
                    Picker("Codec", selection: $settings.videoCodec) {
                        Text("H.264").tag(VideoCodec.h264)
                        Text("H.265").tag(VideoCodec.h265)
                    }
                    Toggle("Space for Home Bar", isOn: $settings.leavesRoomForHomeBar)
                    OptionLabel("Virtual Display (Always On)", changes: "Simulate secondary displays")
                } header: {
                    Text("Picture")
                } footer: {
                    Text("If the picture is not smooth, decrease the resolution or bit rate.")
                }
                Section {
                    Toggle("Play on iPad", isOn: $settings.playsAudio)
                    if settings.playsAudio {
                        Picker("Codec", selection: $settings.audioCodec) {
                            Text("Opus").tag(AudioCodec.opus)
                            Text("AAC").tag(AudioCodec.aac)
                        }
                    }
                } header: {
                    Text("Sound")
                } footer: {
                    Text("The phone is then silent. Android 11 or later.")
                }
                Section {
                    Toggle(isOn: $settings.keepsDeviceAwake) {
                        OptionLabel("While Mirroring", "No change to phone settings")
                    }
                    Toggle(isOn: $settings.staysAwakeWhileCharging) {
                        OptionLabel("While Charging", changes: "Stay awake")
                    }
                    Toggle(isOn: $settings.extendsScreenTimeout) {
                        OptionLabel("2-Hour Screen Timeout", changes: "Screen timeout")
                    }
                } header: {
                    Text("Keep Phone Awake")
                } footer: {
                    Text("The app restores changed settings when the mirror stops. If the phone restarts first, check them.")
                }
                Section {
                    Toggle("Sync with Phone", isOn: $settings.syncsClipboard)
                    if settings.syncsClipboard {
                        Button("Open Settings") {
                            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                        }
                    }
                } header: {
                    Text("Clipboard")
                } footer: {
                    Text("To stop the iPadOS prompt, set “Paste from Other Apps” to “Allow”.")
                }
                Section {
                    Toggle("Connect to Phone", isOn: $settings.usesHardwareKeyboard)
                } header: {
                    Text("Hardware Keyboard")
                } footer: {
                    Text("If the mirror stops when a keyboard is connected, turn this off. You can then only type text.")
                }
                Section {
                } footer: {
                    Text("Changes apply at the next start.")
                }
            }
            .navigationTitle("Mirroring")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onChange(of: settings) { settings.save() }
    }
}

/// An orange line shows that an option changes a phone setting.
private struct OptionLabel: View {
    private let title: String
    private let detail: Text

    init(_ title: String, _ detail: String) {
        self.title = title
        self.detail = Text(detail).foregroundStyle(.secondary)
    }

    init(_ title: String, changes phoneSetting: String) {
        self.title = title
        // A `Label` has a different layout in a `Toggle`.
        detail = Text("\(Image(systemName: "exclamationmark.triangle.fill")) Changes phone setting “\(phoneSetting)”")
            .foregroundStyle(.orange)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            detail.font(.footnote)
        }
        .accessibilityElement(children: .combine)
    }
}
