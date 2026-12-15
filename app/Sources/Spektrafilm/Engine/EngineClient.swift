import Foundation

struct EngineError: LocalizedError, Sendable {
    let code: String
    let message: String
    var errorDescription: String? { message }
    var isSuperseded: Bool { code == "superseded" }
}

/// Where the Python engine lives. A bundled engine wins; development builds use the uv tool environment.
enum EngineLocation {
    static var python: URL {
        if let bundled = Bundle.main.url(forResource: "python3", withExtension: nil, subdirectory: "Engine/python/bin") {
            return bundled
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/share/uv/tools/spektrafilm/bin/python")
    }
    static var script: URL {
        if let bundled = Bundle.main.url(forResource: "run_engine", withExtension: "py", subdirectory: "Engine") {
            return bundled
        }
        // a development build sits at <repository>/app/build/Spektrafilm.app; the engine at <repository>/engine
        return Bundle.main.bundleURL
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/run_engine.py")
    }
    /// Scratch space for small transient buffers (the app reads and deletes each one at once;
    /// large images stay in the engine's shared memory). One folder per app process: folders
    /// left by processes that are gone are removed first, and the app removes its own at quit.
    static let workdir: URL = {
        removeStaleWorkdirs()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Spektrafilm-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static func removeStaleWorkdirs() {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
        let me = ProcessInfo.processInfo.processIdentifier
        guard let names = try? manager.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix("Spektrafilm-") {
            guard let pid = Int32(name.dropFirst("Spektrafilm-".count)), pid != me else { continue }
            // kill(pid, 0) fails with ESRCH only when no such process exists
            if kill(pid, 0) == 0 || errno != ESRCH { continue }
            try? manager.removeItem(at: root.appendingPathComponent(name))
        }
    }

    static func removeWorkdir() {
        try? FileManager.default.removeItem(at: workdir)
    }
    static let logFile: URL = {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs.appendingPathComponent("Spektrafilm Engine.log")
    }()
}

/// One long-lived engine process speaking JSON lines over stdin/stdout.
actor EngineClient {
    enum Role: String, Sendable { case interactive, render }

    let role: Role
    private var process: Process?
    private var input: FileHandle?
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var eventHandlers: [Int: @Sendable (Data) -> Void] = [:]
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []
    private var isReady = false
    private var nextID = 0

    init(role: Role) { self.role = role }

    private struct Header: Decodable {
        let id: Int?
        let ok: Bool?
        let event: String?
        let error: ErrorBody?
        struct ErrorBody: Decodable { let code: String; let message: String }
    }

    func start() throws {
        guard process == nil else { return }
        let process = Process()
        process.executableURL = EngineLocation.python
        process.arguments = ["-I", EngineLocation.script.path, "--workdir", EngineLocation.workdir.path, "--role", role.rawValue]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        if !FileManager.default.fileExists(atPath: EngineLocation.logFile.path) {
            FileManager.default.createFile(atPath: EngineLocation.logFile.path, contents: nil)
        }
        let log = try FileHandle(forWritingTo: EngineLocation.logFile)
        log.seekToEndOfFile()
        process.standardError = log
        process.terminationHandler = { [weak self] _ in
            Task { await self?.terminated() }
        }
        try process.run()
        self.process = process
        input = stdinPipe.fileHandleForWriting
        // readabilityHandler + an ordered stream: reliable for child-process pipes.
        let (chunks, sink) = AsyncStream<Data>.makeStream()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                sink.finish()
            } else {
                sink.yield(chunk)
            }
        }
        Task { [weak self] in
            var buffer = Data()
            for await chunk in chunks {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    await self?.handle(line)
                }
            }
        }
    }

    func waitUntilReady() async throws {
        if process == nil { try start() }
        if isReady { return }
        try await withCheckedThrowingContinuation { readyWaiters.append($0) }
    }

    /// Sends a command and waits for its reply. Events for the request go to `onEvent`.
    func request(_ command: String, _ body: some Encodable & Sendable, onEvent: (@Sendable (Data) -> Void)? = nil) async throws -> Data {
        try await waitUntilReady()
        nextID += 1
        let id = nextID
        var object = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any]) ?? [:]
        object["id"] = id
        object["cmd"] = command
        var line = try JSONSerialization.data(withJSONObject: object)
        line.append(0x0A)
        if let onEvent { eventHandlers[id] = onEvent }
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            input?.write(line)
        }
    }

    private func handle(_ data: Data) {
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else { return }
        if header.event == "ready" {
            isReady = true
            readyWaiters.forEach { $0.resume() }
            readyWaiters.removeAll()
            return
        }
        if header.event != nil, let id = header.id {
            eventHandlers[id]?(data)
            return
        }
        guard let id = header.id, let continuation = pending.removeValue(forKey: id) else { return }
        eventHandlers[id] = nil
        if header.ok == true {
            continuation.resume(returning: data)
        } else {
            continuation.resume(throwing: EngineError(code: header.error?.code ?? "internal",
                                                      message: header.error?.message ?? "The engine failed."))
        }
    }

    private func terminated() {
        let error = EngineError(code: "engine_exit", message: "The rendering engine stopped. Details are in ~/Library/Logs/Spektrafilm Engine.log.")
        pending.values.forEach { $0.resume(throwing: error) }
        pending.removeAll()
        readyWaiters.forEach { $0.resume(throwing: error) }
        readyWaiters.removeAll()
        eventHandlers.removeAll()
        process = nil
        input = nil
        isReady = false
    }
}

/// The two engines shared by every window: one for interactive work, one for full-quality rendering.
enum Engines {
    static let interactive = EngineClient(role: .interactive)
    static let render = EngineClient(role: .render)
}
