import Foundation

extension ADBConnection {
    public func push(_ contents: Data, to path: String, permissions: UInt32 = 0o644) async throws {
        let stream = try await open("sync:")
        var request = Data()
        // Regular file type and permissions, in decimal.
        let target = Data("\(path),\(0o100000 | permissions)".utf8)
        request.append(syncID: "SEND", UInt32(target.count))
        request.append(target)
        var rest = contents[...]
        while !rest.isEmpty {
            // The adbd limit for one DATA block is 64 KiB.
            let block = rest.prefix(64 * 1024)
            request.append(syncID: "DATA", UInt32(block.count))
            request.append(block)
            rest = rest.dropFirst(block.count)
        }
        request.append(syncID: "DONE", UInt32(Date().timeIntervalSince1970))

        // If the write fails, the cause is still available to read.
        var writeError: (any Error)?
        do { try await stream.write(request) } catch { writeError = error }

        var reader = ADBStreamReader(stream)
        guard let reply = try await reader.read(8) else { throw writeError ?? ADBError.connectionClosed }
        switch String(decoding: reply.prefix(4), as: UTF8.self) {
        case "OKAY":
            try? await stream.write(Data("QUIT".utf8) + Data(count: 4))
            await stream.close()
        case "FAIL":
            let length = Int(reply.le32(at: 4))
            let message = length <= 64 * 1024 ? try await reader.read(length) : nil
            throw ADBError.pushFailed(String(decoding: message ?? Data(), as: UTF8.self))
        default:
            throw ADBError.protocolViolation("bad sync reply")
        }
    }
}

extension Data {
    fileprivate mutating func append(syncID: String, _ value: UInt32) {
        append(contentsOf: syncID.utf8)
        append(le: value)
    }
}
