import Darwin
import Foundation

struct CodexModel: Codable, Sendable {
    struct Effort: Codable, Sendable {
        let reasoningEffort: String
        let description: String?
    }
    let supportedReasoningEfforts: [Effort]?
    let defaultReasoningEffort: String?
    let multiAgentVersion: String?
    let model: String
    let displayName: String
    let isDefault: Bool?
    let hidden: Bool?
}

struct CodexModelCatalog: Codable, Sendable {
    let models: [CodexModel]
    let fetchedAt: Date

    private struct Response<Result: Decodable>: Decodable {
        let id: Int
        let result: Result?
    }

    private struct Page: Decodable {
        let data: [CodexModel]
        let nextCursor: String?
    }

    private enum LoadError: Error {
        case executableNotFound, noResponse, invalidResponse
    }

    static func load() throws -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        let searchPath = [
            environment["PATH"],
            home.appendingPathComponent(".npm-global/bin").path,
            home.appendingPathComponent(".local/bin").path,
            home.appendingPathComponent(".volta/bin").path,
            "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        ].compactMap { $0 }.joined(separator: ":")
        let directories = searchPath.split(separator: ":").filter { $0.hasPrefix("/") }
        guard let executable = directories.lazy.map({ "\($0)/codex" })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw LoadError.executableNotFound
        }
        environment["PATH"] = searchPath

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.currentDirectoryURL = home
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        let deadline = DispatchTime.now() + .seconds(15)
        let decoder = JSONDecoder()
        var buffer = Data()

        func send(_ message: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: message)
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
        }

        func receive<Result: Decodable>(_ id: Int, as type: Result.Type) throws -> Result {
            while DispatchTime.now() < deadline {
                if let end = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<end])
                    buffer.removeSubrange(...end)
                    guard let response = try? decoder.decode(Response<Result>.self, from: line),
                          response.id == id else { continue }
                    guard let result = response.result else { throw LoadError.invalidResponse }
                    return result
                }
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline.uptimeNanoseconds else { break }
                let timeout = Int32((deadline.uptimeNanoseconds - now) / 1_000_000 + 1)
                let descriptor = output.fileHandleForReading.fileDescriptor
                var pending = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pending, 1, timeout)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { break }
                var chunk = [UInt8](repeating: 0, count: 8192)
                let count = Darwin.read(descriptor, &chunk, chunk.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0, buffer.count < 1_048_576 else { break }
                buffer.append(contentsOf: chunk.prefix(count))
            }
            throw LoadError.noResponse
        }

        struct Initialized: Decodable {}
        try send([
            "id": 1, "method": "initialize",
            "params": ["clientInfo": ["name": "codex_tray", "version": "1.0"]],
        ])
        _ = try receive(1, as: Initialized.self)
        try send(["method": "initialized"])

        var requestID = 2
        var models: [CodexModel] = []
        var cursor: String?
        var seenCursors = Set<String>()
        var seenModels = Set<String>()
        repeat {
            var params: [String: Any] = ["limit": 100, "includeHidden": false]
            if let cursor { params["cursor"] = cursor }
            try send(["id": requestID, "method": "model/list", "params": params])
            let page = try receive(requestID, as: Page.self)
            models.append(contentsOf: page.data.filter {
                $0.hidden != true && !$0.model.isEmpty && seenModels.insert($0.model).inserted
            })
            if let next = page.nextCursor, !seenCursors.insert(next).inserted {
                throw LoadError.invalidResponse
            }
            cursor = page.nextCursor
            requestID += 1
        } while cursor != nil
        return Self(models: models, fetchedAt: Date())
    }
}
