import Foundation

/// The server accepts only the same client version. Update the file and this module together.
public enum ScrcpyRelease {
    public static let version = "5.2"
    public static let serverSHA256 = "24c077cb675b72adfa759e9d46a561585201a999fba172e196de85c71aae7e56"
}

public enum VideoCodec: String, CaseIterable, Codable, Sendable {
    case h264, h265
}

public enum AudioCodec: String, CaseIterable, Codable, Sendable {
    case opus, aac
}

public struct ServerOptions: Equatable, Codable, Sendable {
    public var videoCodec = VideoCodec.h264
    /// Bits for each second.
    public var videoBitRate = 8_000_000
    /// In pixels. 0 keeps the device resolution.
    public var maxSize = 0
    /// 0 is no limit.
    public var maxFPS = 0
    public var audio = true
    public var audioCodec = AudioCodec.opus
    public var audioBitRate = 128_000
    public var control = true
    /// `-w` in scrcpy. Changes a device setting until the server stops. Needs `control`.
    public var stayAwake = false
    /// In minutes. 0 is no change. Other values change a device setting until the server stops.
    public var screenTimeout = 0
    /// Needs `control`.
    public var clipboardSync = true
    /// 0 is the primary screen.
    public var displayID = 0

    public init() {}

    /// All values are numbers or enums, so quotation marks are not necessary.
    public func command(serverPath: String, connectionID: UInt32) -> String {
        var arguments = [
            "CLASSPATH=\(serverPath)", "app_process", "/", "com.genymobile.scrcpy.Server", ScrcpyRelease.version,
            "scid=" + Self.hex(connectionID),
            "log_level=info",
            // We connect to the server, so a reverse tunnel is not necessary.
            "tunnel_forward=true",
            "video_codec=\(videoCodec.rawValue)",
            "video_bit_rate=\(videoBitRate)",
            "audio=\(audio)",
            "control=\(control)",
        ]
        if stayAwake, control { arguments.append("stay_awake=true") }
        if screenTimeout > 0 { arguments.append("screen_off_timeout=\(screenTimeout * 60_000)") }
        if !clipboardSync { arguments.append("clipboard_autosync=false") }
        if displayID != 0 { arguments.append("display_id=\(displayID)") }
        if maxSize > 0 { arguments.append("max_size=\(maxSize)") }
        if maxFPS > 0 { arguments.append("max_fps=\(maxFPS)") }
        if audio { arguments += ["audio_codec=\(audioCodec.rawValue)", "audio_bit_rate=\(audioBitRate)"] }
        return arguments.joined(separator: " ")
    }

    /// No cleanup, because it deletes the server file.
    public static func listDisplaysCommand(serverPath: String) -> String {
        "CLASSPATH=\(serverPath) app_process / com.genymobile.scrcpy.Server \(ScrcpyRelease.version) list_displays=true cleanup=false"
    }

    public static func socketName(connectionID: UInt32) -> String { "scrcpy_" + hex(connectionID) }

    /// The server reads a signed integer, so only 31 bits are available.
    public static func randomConnectionID() -> UInt32 { .random(in: 0...0x7fff_ffff) }

    private static func hex(_ id: UInt32) -> String {
        let digits = String(id, radix: 16)
        return String(repeating: "0", count: 8 - digits.count) + digits
    }
}
