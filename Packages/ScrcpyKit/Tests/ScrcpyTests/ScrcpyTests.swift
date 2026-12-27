import ADBKit
import Foundation
import TestSupport
import Testing

@testable import ScrcpyProtocol
@testable import ScrcpySession

@Suite struct ScrcpyProtocolTests {
    @Test func command() {
        var options = ServerOptions()
        options.videoCodec = .h265
        options.maxSize = 1920
        #expect(options.command(serverPath: "/p.jar", connectionID: 0xabc) == """
            CLASSPATH=/p.jar app_process / com.genymobile.scrcpy.Server 5.2 scid=00000abc log_level=info \
            tunnel_forward=true video_codec=h265 video_bit_rate=8000000 audio=true control=true \
            max_size=1920 audio_codec=opus audio_bit_rate=128000
            """)
        options.clipboardSync = false
        #expect(options.command(serverPath: "/p.jar", connectionID: 1).contains(" clipboard_autosync=false "))
        // Changes device settings, so off by default.
        #expect(!options.command(serverPath: "/p.jar", connectionID: 1).contains(/stay_awake|screen_off_timeout|show_touches/))
        options.stayAwake = true
        options.screenTimeout = 120
        #expect(options.command(serverPath: "/p.jar", connectionID: 1).contains(" stay_awake=true screen_off_timeout=7200000 "))
        #expect(ServerOptions.socketName(connectionID: 0x7fff_ffff) == "scrcpy_7fffffff")
        #expect((0..<100).allSatisfy { _ in ServerOptions.randomConnectionID() <= 0x7fff_ffff })
    }

    @Test func headers() {
        func header(_ bytes: UInt8...) -> StreamHeader? { StreamHeader(Data(bytes)) }
        #expect(header(0x80, 0, 0, 1, 0, 0, 4, 0x38, 0, 0, 9, 0x24) == .session(width: 1080, height: 2340))
        #expect(header(0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5) == .packet(size: 5, timestamp: nil, isKeyFrame: false))
        #expect(header(0x20, 0, 0, 0, 0, 0, 1, 2, 0, 0, 1, 0) == .packet(size: 256, timestamp: 258, isKeyFrame: true))
        #expect(header(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0) == nil)  // Empty.
        #expect(header(0, 0, 0, 0, 0, 0, 0, 0, 0x7f, 0, 0, 0) == nil)  // Too large.
        #expect(header(0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1) == nil)  // No width.
    }

    @Test func codecs() {
        #expect(StreamStart(Data("h264".utf8)) == .video(.h264))
        #expect(StreamStart(Data("\0aac".utf8)) == .audio(.aac))
        #expect(StreamStart(Data(count: 4)) == .disabled)
        #expect(StreamStart(Data([0, 0, 0, 1])) == .failed)
        #expect(StreamStart(Data("\0av1".utf8)) == .unknown(0x617631))
    }

    @Test func displaySizes() {
        func size(_ width: Int, _ height: Int, _ points: Double) -> String {
            DisplaySize(screenWidth: width, height: height, points: points).description
        }
        #expect(size(2360, 1640, 1180) == "2360x1640/320")  // 11-inch iPad Air.
        #expect(DisplaySize(screenWidth: 2360, height: 1640, points: 1180, reserved: 40).description == "2360x1600/320")
        #expect(DisplaySize(screenWidth: 2360, height: 1640, points: 1180, reserved: 40, longestSide: 1280).description == "1280x864/174")
        #expect(size(1640, 2360, 820) == "1640x2360/320")
        #expect(size(2360, 1640, 1373) == "2360x1640/275")  // "More Space".
        #expect(size(2752, 2064, 1376) == "2560x1920/298")  // 13-inch iPad, above the limit.
        #expect(size(2064, 2752, 1032) == "1920x2560/298")
        #expect(size(3024, 1964, 1512) == "2560x1656/271")  // 14-inch MacBook Pro.
    }

    @Test func parsesDisplays() {
        let text = "[server] INFO: List of displays:\n    --display-id=0    (1080x2340)\n    --display-id=12    (2360x1640)"
        #expect(VirtualDisplay.parseDisplayIDs(text) == [0, 12])
    }

    @Test func malformedDeviceMessages() async {
        for bytes: [UInt8] in [[9], [0, 0xff, 0, 0, 0], [0, 0, 0]] {
            var data = Data(bytes)
            await #expect(throws: (any Error).self) {
                try await DeviceMessage.read { count in
                    guard data.count >= count else { throw CancellationError() }
                    defer { data = Data(data.dropFirst(count)) }
                    return Data(data.prefix(count))
                }
            }
        }
    }

    @Test func bundledServerIsTheOfficialRelease() throws {
        #expect(try ScrcpySession.bundledServer().count == 734_678)
    }
}

#if os(macOS)
@Suite(.enabled(if: FakeDevice.path != nil), .timeLimit(.minutes(1)))
struct ScrcpySessionTests {
    static let key = try! ADBKey(privateKey: ADBKey.generatePrivateKey(), comment: "test")
    let device: FakeDevice
    let connection: ADBConnection

    init() async throws {
        device = try FakeDevice()
        connection = try await ADBConnection.connect(to: device.legacy, key: Self.key)
    }

    @Test func streams() async throws {
        let session = try await ScrcpySession.start(on: connection, options: ServerOptions())
        #expect(session.deviceName == "Fake Phone" && session.control != nil)

        var video = session.video
        #expect(try await video.start() == .video(.h264))
        #expect(try await video.next() == .size(width: 1080, height: 2340))
        #expect(try await video.next() == .packet(MediaPacket(data: Data([0, 0, 0, 1, 0x67]), timestamp: nil, isKeyFrame: false)))
        #expect(try await video.next() == .packet(MediaPacket(data: Data(repeating: 1, count: 200_000), timestamp: 0, isKeyFrame: true)))
        for frame in 1..<30 {
            let data = Data(repeating: UInt8(frame), count: 1000 + frame * 7)
            #expect(try await video.next() == .packet(MediaPacket(data: data, timestamp: UInt64(frame) * 16667, isKeyFrame: false)))
        }
        #expect(try await video.next() == .size(width: 2340, height: 1080))

        var audio = try #require(session.audio)
        #expect(try await audio.start() == .audio(.opus))
        #expect(try await audio.next() == .packet(MediaPacket(data: Data("OpusHead".utf8), timestamp: nil, isKeyFrame: false)))

        await session.stop()
        #expect(session.log.contains("bye"))
        let again = try await ScrcpySession.start(on: connection, options: ServerOptions())
        await again.stop()
    }

    private func overlay(_ connection: ADBConnection) async throws -> String {
        try await connection.shell("settings get global overlay_display_devices").output
    }

    @Test(arguments: [false, true]) func virtualDisplay(hasLeftover: Bool) async throws {
        if hasLeftover { _ = try await connection.shell("leave-overlay") }
        let size = DisplaySize(width: 2360, height: 1640, dpi: 320)
        let display = try await VirtualDisplay.create(on: connection, size: size)
        // Display 5 is the other secondary display.
        #expect(display.id > 5)
        #expect(try await overlay(connection) == "2360x1640/320\n")

        var options = ServerOptions()
        options.displayID = display.id
        let session = try await ScrcpySession.start(on: connection, options: options)
        var video = session.video
        _ = try await video.start()
        #expect(try await video.next() == .size(width: 2360, height: 1640))
        await session.stop()
        await display.remove()
        #expect(try await overlay(connection) == "null\n")
    }

    @Test func droppedConnectionRemovesTheDisplay() async throws {
        let display = try await VirtualDisplay.create(on: connection, size: DisplaySize(width: 800, height: 600, dpi: 160))
        await connection.close()
        let again = try await ADBConnection.connect(to: device.legacy, key: Self.key)
        for _ in 0..<50 where try await overlay(again) != "null\n" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await overlay(again) == "null\n")
        withExtendedLifetime(display) {}
    }

    @Test func oldRemoverLeavesANewerDisplayAlone() async throws {
        let size = DisplaySize(width: 800, height: 600, dpi: 160)
        let old = try await VirtualDisplay.create(on: connection, size: size)
        let new = try await VirtualDisplay.create(on: connection, size: size)
        #expect(new.id != old.id)
        await old.remove()
        #expect(try await overlay(connection) == "800x600/160\n")
        await new.remove()
        #expect(try await overlay(connection) == "null\n")
    }

    /// A real shell, with replacements for the Android parts.
    @Test(arguments: [true, false]) func removeCommandInAShell(isOwner: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let owner = folder.appending(path: "scrcpypad-display"), log = folder.appending(path: "log")
        try Data((isOwner ? "abc\n" : "def\n").utf8).write(to: owner)
        let script = "settings() { echo \"$@\" > '\(log.path)'; }; "
            + VirtualDisplay.removeCommand(owner: "abc").replacing("/data/local/tmp", with: folder.path)
        let process = Process(), input = Pipe()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardInput = input
        try process.run()
        Thread.sleep(forTimeInterval: 0.2)
        kill(process.processIdentifier, SIGHUP)  // As adbd, when the connection stops.
        Thread.sleep(forTimeInterval: 0.1)
        #expect(process.isRunning && !FileManager.default.fileExists(atPath: log.path))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect((try? String(contentsOf: log, encoding: .utf8)) == (isOwner ? "delete global overlay_display_devices\n" : nil))
        #expect(FileManager.default.fileExists(atPath: owner.path) == !isOwner)
    }

    @Test func inputArrivesInOrder() async throws {
        let session = try await ScrcpySession.start(on: connection, options: ServerOptions())
        let input = try #require(session.input)
        var sent = Data()
        // The queue must not remove key presses.
        for index in 0..<2000 {
            let message = ControlMessage.key(index % 2 == 0 ? .down : .up, index % 3 == 0 ? .home : .tab)
            input.send([message])
            sent += message.encoded()
        }
        let expected = sent.map { String(format: "%02x", $0) }.joined()
        var received = ""
        for _ in 0..<100 where received.count < expected.count {
            try await Task.sleep(for: .milliseconds(20))
            received = try await connection.shell("control-log").output
        }
        #expect(received == expected)
        await session.stop()
        input.send([.resetVideo])  // Too late, but not a problem.
    }

    @Test(arguments: [true, false]) func deviceMessages(clipboardSync: Bool) async throws {
        var options = ServerOptions()
        options.clipboardSync = clipboardSync
        let session = try await ScrcpySession.start(on: connection, options: options)
        let expected: [DeviceMessage] = [.clipboardAcknowledged(7), .outputHID(id: 1, Data([2]))]
            + (clipboardSync ? [.clipboard("café €5\0")] : [])
        let reading = Task {
            let (messages, continuation) = AsyncStream<DeviceMessage>.makeStream()
            try? await session.readMessages { _ = continuation.yield($0) }
            continuation.finish()
            return await messages.reduce(into: []) { $0.append($1) }
        }
        try await Task.sleep(for: .milliseconds(200))
        await session.stop()
        #expect(await reading.value == expected)
    }

    @Test func videoOnly() async throws {
        var options = ServerOptions()
        options.audio = false
        options.control = false
        options.videoCodec = .h265
        let session = try await ScrcpySession.start(on: connection, options: options)
        #expect(session.audio == nil && session.control == nil)
        var video = session.video
        #expect(try await video.start() == .video(.h265))
        await session.stop()
    }

    @Test func audioUnavailable() async throws {
        var options = ServerOptions()
        options.audioCodec = .aac  // The fake device has no AAC.
        let session = try await ScrcpySession.start(on: connection, options: options)
        var audio = try #require(session.audio)
        #expect(try await audio.start() == .disabled)
        var video = session.video
        #expect(try await video.start() == .video(.h264))
        await session.stop()
    }

    @Test func serverFailureIsReportedQuickly() async throws {
        var options = ServerOptions()
        options.maxSize = 13  // Causes a failure in the fake device.
        let started = ContinuousClock.now
        await #expect(throws: ScrcpyError.serverStopped("[server] ERROR: Could not create encoder")) {
            _ = try await ScrcpySession.start(on: connection, options: options)
        }
        #expect(ContinuousClock.now - started < .seconds(3))
    }

    @Test func lostConnectionEndsTheStream() async throws {
        let session = try await ScrcpySession.start(on: connection, options: ServerOptions())
        var video = session.video
        _ = try await video.start()
        device.stop()
        await #expect(throws: ADBError.self) { while try await video.next() != nil {} }
    }

    @Test func pushReportsTheDevicesReason() async throws {
        await #expect(throws: ADBError.pushFailed("couldn't create file: Permission denied")) {
            try await connection.push(Data(count: 3_000_000), to: "/system/x")
        }
    }
}
#endif
