import ADBKit
import Foundation
import ScrcpyProtocol

/// The "overlay_display_devices" setting stays after a crash. Thus, a command on the device waits
/// for its input to end, then removes the display. This also occurs if the connection stops.
public final class VirtualDisplay: Sendable {
    /// `--display-id` in scrcpy.
    public let id: Int
    private let remover: ADBShellProcess

    private static let setting = "global overlay_display_devices"
    /// Identifies the owner, so an old command cannot remove a new display.
    private static let ownerPath = "/data/local/tmp/scrcpypad-display"

    private init(id: Int, remover: ADBShellProcess) {
        self.id = id
        self.remover = remover
    }

    public static func create(on connection: ADBConnection, size: DisplaySize) async throws -> VirtualDisplay {
        let owner = String(UInt64.random(in: 1...UInt64.max), radix: 16)
        let serverPath = ScrcpySession.serverPath(owner)
        // Start this first, because it also removes the server file.
        let remover = try await connection.startShell(removeCommand(owner: owner))
        do {
            try await connection.push(try ScrcpySession.bundledServer(), to: serverPath)

            // Removes a display from an earlier session. If not, we can use the incorrect one.
            let current = try await connection.shell("settings get \(setting)").output
            if !["", "null"].contains(current.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = try await connection.shell("settings delete \(setting)")
                try await Task.sleep(for: .seconds(1))
            }
            let existing = try await displayIDs(on: connection, serverPath: serverPath)

            let result = try await connection.shell("echo \(owner) > \(ownerPath) && settings put \(setting) \(size)")
            guard result.exitCode == 0 else {
                throw ScrcpyError.noDisplay(result.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            // The check takes approximately one second.
            for _ in 0..<8 {
                if let id = try await displayIDs(on: connection, serverPath: serverPath).first(where: { !existing.contains($0) }) {
                    return VirtualDisplay(id: id, remover: remover)
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            throw ScrcpyError.noDisplay("")
        } catch {
            // Unstructured, because it must run after a cancel.
            await Task { await remover.finish(atMost: .seconds(3)) }.value
            throw error
        }
    }

    public func remove() async { await remover.finish(atMost: .seconds(3)) }

    static func removeCommand(owner: String) -> String {
        "trap '' HUP; cat >/dev/null 2>&1; "
            + "if [ \"$(cat \(ownerPath) 2>/dev/null)\" = \(owner) ]; then "
            + "settings delete \(setting) >/dev/null 2>&1; rm -f \(ownerPath); fi; rm -f \(ScrcpySession.serverPath(owner))"
    }

    /// As `scrcpy --list-displays`. Display 0 is the primary screen.
    private static func displayIDs(on connection: ADBConnection, serverPath: String) async throws -> [Int] {
        let result = try await connection.shell(ServerOptions.listDisplaysCommand(serverPath: serverPath))
        let ids = parseDisplayIDs(result.output + result.errorOutput)
        guard !ids.isEmpty else { throw ScrcpyError.serverStopped(result.output + result.errorOutput) }
        return ids
    }

    static func parseDisplayIDs(_ text: String) -> [Int] {
        text.matches(of: /--display-id=(\d+)/).compactMap { Int($0.1) }
    }
}
