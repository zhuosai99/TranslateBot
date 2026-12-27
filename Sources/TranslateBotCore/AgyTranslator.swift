import Darwin
import Foundation

public protocol TranslationService: Sendable {
    @discardableResult
    func translate(
        text: String,
        targetLanguage: String,
        onEvent: @escaping @Sendable (TranslationEvent) -> Void
    ) -> UUID
    func cancel(requestID: UUID)
    func cancelAll()
    func prewarm()
    func shutdown()
}

public extension TranslationService {
    @discardableResult
    func translate(
        text: String,
        onEvent: @escaping @Sendable (TranslationEvent) -> Void
    ) -> UUID {
        translate(text: text, targetLanguage: "Simplified Chinese", onEvent: onEvent)
    }

    func prewarm() {}
    func shutdown() {}
}

public enum AgyProcessError: Error, LocalizedError {
    case stdinUnavailable
    case stdinWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .stdinUnavailable:
            return "Process stdin pipe is unavailable"
        case .stdinWriteFailed(let detail):
            return "Failed to write to process stdin: \(detail)"
        }
    }
}

public protocol AgyProcessHandle: Sendable {
    func writeStdin(_ data: Data) throws
    func closeStdin()
    func terminate()
}

public extension AgyProcessHandle {
    func writeStdin(_ data: Data) throws {}
    func closeStdin() {}
}

public protocol AgyProcessRunning: Sendable {
    func start(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        onStdoutLine: @escaping @Sendable (String) -> Void,
        onStderrData: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> AgyProcessHandle
}

public final class FoundationProcessHandle: AgyProcessHandle, @unchecked Sendable {
    private let process: Process
    private let stdinPipe: Pipe?
    private let lock = NSLock()
    private var stdinClosed = false
    private var terminated = false

    init(process: Process, stdinPipe: Pipe?) {
        self.process = process
        self.stdinPipe = stdinPipe
        if let fd = stdinPipe?.fileHandleForWriting.fileDescriptor, fd >= 0 {
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        }
    }

    public func writeStdin(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !terminated, !stdinClosed, let stdinPipe else {
            throw AgyProcessError.stdinUnavailable
        }
        guard process.isRunning else {
            throw AgyProcessError.stdinWriteFailed("process is not running")
        }
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: data)
        } catch {
            throw AgyProcessError.stdinWriteFailed(error.localizedDescription)
        }
    }

    public func closeStdin() {
        lock.lock()
        if stdinClosed {
            lock.unlock()
            return
        }
        stdinClosed = true
        let pipe = stdinPipe
        lock.unlock()

        try? pipe?.fileHandleForWriting.close()
    }

    public func terminate() {
        closeStdin()

        lock.lock()
        if terminated {
            lock.unlock()
            return
        }
        terminated = true
        lock.unlock()

        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak process] in
            guard let process, process.isRunning, pid > 0 else { return }
            kill(pid, SIGKILL)
        }
    }
}

public final class FoundationProcessRunner: AgyProcessRunning, @unchecked Sendable {
    public init() {}

    public func start(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        onStdoutLine: @escaping @Sendable (String) -> Void,
        onStderrData: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> AgyProcessHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectory

        let wantsStdinPipe = arguments.contains("--input-format")
        let stdinPipe: Pipe?
        if wantsStdinPipe {
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            stdinPipe = nil
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let lineBufferLock = NSLock()
        var stdoutRemainder = Data()

        func emitBufferedLines(_ data: Data, flushTrailing: Bool) {
            lineBufferLock.lock()
            stdoutRemainder.append(data)
            var linesToEmit: [String] = []

            while let newlineIndex = stdoutRemainder.firstIndex(of: 0x0A) {
                let lineData = stdoutRemainder.prefix(upTo: newlineIndex)
                stdoutRemainder.removeSubrange(...newlineIndex)
                if let line = String(data: lineData, encoding: .utf8) {
                    linesToEmit.append(line)
                }
            }

            if flushTrailing && !stdoutRemainder.isEmpty {
                if let trailing = String(data: stdoutRemainder, encoding: .utf8) {
                    linesToEmit.append(trailing)
                }
                stdoutRemainder.removeAll()
            }
            lineBufferLock.unlock()

            for line in linesToEmit {
                onStdoutLine(line)
            }
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            emitBufferedLines(data, flushTrailing: false)
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                onStderrData(text)
            }
        }

        process.terminationHandler = { terminatedProcess in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil

            let remainingStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            emitBufferedLines(remainingStdout, flushTrailing: true)

            let remainingStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            if !remainingStderr.isEmpty, let text = String(data: remainingStderr, encoding: .utf8) {
                onStderrData(text)
            }

            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            try? stdinPipe?.fileHandleForWriting.close()
            onExit(terminatedProcess.terminationStatus)
        }

        try process.run()
        return FoundationProcessHandle(process: process, stdinPipe: stdinPipe)
    }
}

public final class AgyTranslator: TranslationService, @unchecked Sendable {
    public static var defaultCacheFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/TranslateBot/translation-cache.json", isDirectory: false)
    }

    public let config: TranslationConfig
    public let cache: TranslationCache
    public let usePersistentWorker: Bool
    public let maxPersistentTurns: Int
    public let maxPersistentChars: Int

    private let runner: AgyProcessRunning
    private let agyPathResolver: @Sendable (String?) -> String?
    private let callbackQueue: DispatchQueue
    private let prewarmQueue: DispatchQueue
    private let stateLock = NSLock()

    private final class PersistentWorker {
        let id = UUID()
        var handle: AgyProcessHandle?
        var turnsCompleted: Int = 0
        var cumulativeChars: Int = 0
        var isAlive: Bool = true
        var isBusy: Bool = false
        var stderrBuffer: String = ""
    }

    private final class ActiveRequest {
        let id: UUID
        let startedAt: Date
        let sourceText: String
        let targetLanguage: String
        let agyPath: String
        let onEvent: @Sendable (TranslationEvent) -> Void
        var isPersistent: Bool
        var worker: PersistentWorker?
        var singleShotHandle: AgyProcessHandle?
        var timeoutItem: DispatchWorkItem?
        var accumulator = AgyStreamAccumulator()
        var stderrBuffer = ""
        var didFallbackToSingleShot = false
        var finished = false

        init(
            id: UUID,
            startedAt: Date,
            sourceText: String,
            targetLanguage: String,
            agyPath: String,
            isPersistent: Bool,
            onEvent: @escaping @Sendable (TranslationEvent) -> Void
        ) {
            self.id = id
            self.startedAt = startedAt
            self.sourceText = sourceText
            self.targetLanguage = targetLanguage
            self.agyPath = agyPath
            self.isPersistent = isPersistent
            self.onEvent = onEvent
        }
    }

    private var idleWorker: PersistentWorker?
    private var activeRequest: ActiveRequest?
    private var isShutDown = false

    public init(
        config: TranslationConfig = .default,
        cache: TranslationCache? = nil,
        runner: AgyProcessRunning = FoundationProcessRunner(),
        agyPathResolver: (@Sendable (String?) -> String?)? = nil,
        usePersistentWorker: Bool = true,
        maxPersistentTurns: Int = 20,
        maxPersistentChars: Int = 12_000
    ) {
        self.config = config
        self.cache = cache ?? TranslationCache(capacity: 256, persistenceURL: Self.defaultCacheFileURL)
        self.runner = runner
        self.agyPathResolver = agyPathResolver ?? { configPath in
            AgyTranslator.discoverAgyBinary(configPath: configPath)
        }
        self.usePersistentWorker = usePersistentWorker
        self.maxPersistentTurns = max(1, maxPersistentTurns)
        self.maxPersistentChars = max(1, maxPersistentChars)
        self.callbackQueue = DispatchQueue(label: "com.translatebot.agy.translator", qos: .userInitiated)
        self.prewarmQueue = DispatchQueue(label: "com.translatebot.agy.prewarm", qos: .utility)
    }

    deinit {
        shutdown()
    }

    public func prewarm() {
        guard usePersistentWorker else { return }
        prewarmQueue.async { [weak self] in
            self?.spawnIdleWorkerIfNeeded()
        }
    }

    public func shutdown() {
        var handlesToTerminate: [AgyProcessHandle] = []

        stateLock.lock()
        isShutDown = true

        if let current = activeRequest {
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            if let worker = current.worker {
                worker.isAlive = false
                worker.isBusy = false
                if let handle = worker.handle {
                    handlesToTerminate.append(handle)
                }
            }
            if let singleHandle = current.singleShotHandle {
                handlesToTerminate.append(singleHandle)
            }
            activeRequest = nil
        }

        if let idle = idleWorker {
            idle.isAlive = false
            if let handle = idle.handle {
                handlesToTerminate.append(handle)
            }
            idleWorker = nil
        }
        stateLock.unlock()

        for handle in handlesToTerminate {
            handle.terminate()
        }
        cache.flushPersistence()
    }

    @discardableResult
    public func translate(
        text: String,
        targetLanguage: String = "Simplified Chinese",
        onEvent: @escaping @Sendable (TranslationEvent) -> Void
    ) -> UUID {
        let requestID = UUID()
        let startedAt = Date()
        let cleaned = EnglishTextFilter.cleanInput(text)

        // Monotonic cancellation: always terminate any previous in-flight request
        cancelAll()

        if cleaned.isEmpty {
            onEvent(.started)
            onEvent(.failed(message: "待翻译文本为空。", elapsedSeconds: Date().timeIntervalSince(startedAt)))
            return requestID
        }

        // Fast path: LRU cache hit (does not disturb warm idle worker)
        if let cached = cache.get(source: cleaned, targetLanguage: targetLanguage) {
            onEvent(.started)
            onEvent(.completed(
                text: cached,
                elapsedSeconds: max(0, Date().timeIntervalSince(startedAt)),
                fromCache: true
            ))
            return requestID
        }

        guard let agyPath = agyPathResolver(config.agyPath) else {
            onEvent(.started)
            onEvent(.failed(
                message: "未找到 agy 命令，请确认已安装 agy CLI 并在 PATH 中可用。",
                elapsedSeconds: max(0, Date().timeIntervalSince(startedAt))
            ))
            return requestID
        }

        let request = ActiveRequest(
            id: requestID,
            startedAt: startedAt,
            sourceText: cleaned,
            targetLanguage: targetLanguage,
            agyPath: agyPath,
            isPersistent: usePersistentWorker,
            onEvent: onEvent
        )

        stateLock.lock()
        if isShutDown {
            stateLock.unlock()
            onEvent(.started)
            onEvent(.failed(
                message: "翻译引擎已关闭。",
                elapsedSeconds: max(0, Date().timeIntervalSince(startedAt))
            ))
            return requestID
        }
        activeRequest = request
        stateLock.unlock()

        onEvent(.started)
        scheduleTimeoutWatchdog(for: request)

        if usePersistentWorker {
            dispatchOnPersistentWorker(request: request)
        } else {
            startSingleShot(request: request)
        }

        return requestID
    }

    public func cancel(requestID: UUID) {
        var handleToTerminate: AgyProcessHandle?
        var shouldPrewarm = false

        stateLock.lock()
        if let current = activeRequest, current.id == requestID {
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            if let worker = current.worker {
                // Terminate busy persistent worker to prevent stale token bleed
                worker.isAlive = false
                worker.isBusy = false
                handleToTerminate = worker.handle
                shouldPrewarm = usePersistentWorker && !isShutDown && idleWorker == nil
            } else {
                handleToTerminate = current.singleShotHandle
            }
            activeRequest = nil
        }
        stateLock.unlock()

        handleToTerminate?.terminate()
        if shouldPrewarm {
            prewarm()
        }
    }

    public func cancelAll() {
        var handleToTerminate: AgyProcessHandle?

        stateLock.lock()
        if let current = activeRequest {
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            if let worker = current.worker {
                worker.isAlive = false
                worker.isBusy = false
                handleToTerminate = worker.handle
            } else {
                handleToTerminate = current.singleShotHandle
            }
            activeRequest = nil
        }
        stateLock.unlock()

        handleToTerminate?.terminate()
    }

    // MARK: - CLI Arguments & Environment

    public static func buildArguments(
        text: String,
        targetLanguage: String,
        config: TranslationConfig
    ) -> [String] {
        let prompt = AgyStreamParser.buildPrompt(text: text, targetLanguage: targetLanguage)
        let timeoutInt = max(1, Int(config.timeoutSeconds.rounded()))
        return [
            "-p", prompt,
            "--model", config.model,
            "--effort", config.effort,
            "--disable-slash-commands",
            "--output-format", "stream-json",
            "--print-timeout", "\(timeoutInt)s"
        ]
    }

    public static func buildPersistentArguments(config: TranslationConfig) -> [String] {
        [
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--model", config.model,
            "--effort", config.effort,
            "--disable-slash-commands",
            "--print="
        ]
    }

    public static func enrichedEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = base
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let preferredPaths = [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existingPaths = (env["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }

        var combined: [String] = []
        var seen = Set<String>()
        for path in preferredPaths + existingPaths where seen.insert(path).inserted {
            combined.append(path)
        }
        env["PATH"] = combined.joined(separator: ":")
        return env
    }

    public static func ensureEmptyWorkingDirectory() -> URL {
        let fm = FileManager.default
        let cachesURL = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/TranslateBot/empty-cwd", isDirectory: true)
        do {
            try fm.createDirectory(at: cachesURL, withIntermediateDirectories: true)
            return cachesURL
        } catch {
            let fallback = fm.temporaryDirectory.appendingPathComponent("TranslateBot-empty-cwd", isDirectory: true)
            try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
            return fallback
        }
    }

    public static func discoverAgyBinary(
        configPath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        var candidates: [String] = []
        if let configPath = configPath?.trimmingCharacters(in: .whitespacesAndNewlines), !configPath.isEmpty {
            candidates.append(expandTilde(configPath, home: home))
        }
        if let envPath = environment["TRANSLATEBOT_AGY_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty
        {
            candidates.append(expandTilde(envPath, home: home))
        }

        candidates.append("\(home)/.local/bin/agy")
        candidates.append("/opt/homebrew/bin/agy")
        candidates.append("/usr/local/bin/agy")

        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append("\(dir)/agy")
            }
        }

        for candidate in candidates {
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }

        // Login shell PATH lookup as final fallback
        if let shellPath = lookupViaLoginShell(), fm.isExecutableFile(atPath: shellPath) {
            return shellPath
        }

        return nil
    }

    private static func expandTilde(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home + String(path.dropFirst())
        }
        return path
    }

    private static func lookupViaLoginShell() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "command -v agy"]
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let deadline = Date().addingTimeInterval(2.0)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                process.terminate()
                return nil
            }
            guard process.terminationStatus == 0 else { return nil }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            let resolved = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (resolved?.isEmpty == false) ? resolved : nil
        } catch {
            return nil
        }
    }

    // MARK: - Persistent Worker Management

    private func spawnIdleWorkerIfNeeded() {
        stateLock.lock()
        let shouldSpawn = usePersistentWorker && !isShutDown && idleWorker == nil
        stateLock.unlock()
        guard shouldSpawn else { return }

        guard let agyPath = agyPathResolver(config.agyPath) else { return }
        guard let worker = try? spawnPersistentWorker(agyPath: agyPath) else { return }

        var shouldTerminateDuplicate = false
        stateLock.lock()
        if !isShutDown && idleWorker == nil && worker.isAlive {
            idleWorker = worker
        } else {
            worker.isAlive = false
            shouldTerminateDuplicate = true
        }
        stateLock.unlock()

        if shouldTerminateDuplicate {
            worker.handle?.terminate()
        }
    }

    private func spawnPersistentWorker(agyPath: String) throws -> PersistentWorker {
        let worker = PersistentWorker()
        let workingDirectory = Self.ensureEmptyWorkingDirectory()
        let environment = Self.enrichedEnvironment()
        let arguments = Self.buildPersistentArguments(config: config)

        let handle = try runner.start(
            executablePath: agyPath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            onStdoutLine: { [weak self, weak worker] line in
                guard let self, let worker else { return }
                self.handlePersistentStdoutLine(line, from: worker)
            },
            onStderrData: { [weak self, weak worker] chunk in
                guard let self, let worker else { return }
                self.handlePersistentStderr(chunk, from: worker)
            },
            onExit: { [weak self, weak worker] exitCode in
                guard let self, let worker else { return }
                self.handlePersistentExit(exitCode: exitCode, from: worker)
            }
        )

        stateLock.lock()
        if worker.isAlive {
            worker.handle = handle
            stateLock.unlock()
            return worker
        } else {
            stateLock.unlock()
            handle.terminate()
            throw AgyProcessError.stdinUnavailable
        }
    }

    private func dispatchOnPersistentWorker(request: ActiveRequest) {
        // 1. Grab existing warm idle worker if available
        var candidate: PersistentWorker?
        stateLock.lock()
        if let idle = idleWorker, idle.isAlive {
            idleWorker = nil
            idle.isBusy = true
            idle.stderrBuffer = ""
            candidate = idle
        }
        stateLock.unlock()

        // 2. Otherwise spawn a fresh persistent worker
        if candidate == nil {
            do {
                let fresh = try spawnPersistentWorker(agyPath: request.agyPath)
                stateLock.lock()
                fresh.isBusy = true
                candidate = fresh
                stateLock.unlock()
            } catch {
                fallbackToSingleShot(request: request)
                return
            }
        }

        guard let worker = candidate else {
            fallbackToSingleShot(request: request)
            return
        }

        // 3. Attach worker to request (unless request was cancelled concurrently)
        var attached = false
        stateLock.lock()
        if activeRequest?.id == request.id && !request.finished && worker.isAlive {
            request.worker = worker
            request.isPersistent = true
            attached = true
        } else {
            worker.isAlive = false
            worker.isBusy = false
        }
        stateLock.unlock()

        guard attached else {
            worker.handle?.terminate()
            return
        }

        // 4. Write NDJSON user turn to stdin
        do {
            let prompt = AgyStreamParser.buildPrompt(text: request.sourceText, targetLanguage: request.targetLanguage)
            let lineData = try AgyStreamParser.encodeUserMessageLine(prompt: prompt)
            guard let handle = worker.handle else {
                throw AgyProcessError.stdinUnavailable
            }
            try handle.writeStdin(lineData)
        } catch {
            stateLock.lock()
            worker.isAlive = false
            worker.isBusy = false
            if activeRequest?.id == request.id {
                request.worker = nil
            }
            stateLock.unlock()
            worker.handle?.terminate()

            fallbackToSingleShot(request: request)
        }
    }

    private func fallbackToSingleShot(request: ActiveRequest) {
        var shouldStart = false
        stateLock.lock()
        if activeRequest?.id == request.id && !request.finished && !request.didFallbackToSingleShot {
            request.didFallbackToSingleShot = true
            request.isPersistent = false
            request.worker = nil
            request.accumulator = AgyStreamAccumulator()
            request.stderrBuffer = ""
            shouldStart = true
        }
        stateLock.unlock()

        if shouldStart {
            startSingleShot(request: request)
        }
    }

    private func startSingleShot(request: ActiveRequest) {
        let workingDirectory = Self.ensureEmptyWorkingDirectory()
        let environment = Self.enrichedEnvironment()
        let arguments = Self.buildArguments(
            text: request.sourceText,
            targetLanguage: request.targetLanguage,
            config: config
        )

        do {
            let handle = try runner.start(
                executablePath: request.agyPath,
                arguments: arguments,
                environment: environment,
                workingDirectory: workingDirectory,
                onStdoutLine: { [weak self] line in
                    self?.handleSingleShotStdoutLine(line, requestID: request.id)
                },
                onStderrData: { [weak self] chunk in
                    self?.handleSingleShotStderr(chunk, requestID: request.id)
                },
                onExit: { [weak self] exitCode in
                    self?.handleSingleShotExit(exitCode: exitCode, requestID: request.id)
                }
            )

            var shouldTerminateImmediately = false
            stateLock.lock()
            if activeRequest?.id == request.id && !request.finished {
                request.singleShotHandle = handle
            } else {
                shouldTerminateImmediately = true
            }
            stateLock.unlock()

            if shouldTerminateImmediately {
                handle.terminate()
            }
        } catch {
            var shouldEmit = false
            stateLock.lock()
            if activeRequest?.id == request.id && !request.finished {
                request.finished = true
                request.timeoutItem?.cancel()
                request.timeoutItem = nil
                activeRequest = nil
                shouldEmit = true
            }
            stateLock.unlock()

            if shouldEmit {
                request.onEvent(.failed(
                    message: "启动 agy 进程失败：\(error.localizedDescription)",
                    elapsedSeconds: max(0, Date().timeIntervalSince(request.startedAt))
                ))
            }
        }
    }

    // MARK: - Persistent Worker Callbacks

    private func handlePersistentStdoutLine(_ line: String, from worker: PersistentWorker) {
        var eventToEmit: TranslationEvent?
        var callback: (@Sendable (TranslationEvent) -> Void)?
        var handleToTerminate: AgyProcessHandle?
        var shouldPrewarmReplacement = false

        stateLock.lock()
        guard let current = activeRequest,
              current.isPersistent,
              current.worker?.id == worker.id,
              !current.finished
        else {
            stateLock.unlock()
            return
        }

        let parsed = current.accumulator.ingestLine(line)
        let elapsed = max(0, Date().timeIntervalSince(current.startedAt))
        callback = current.onEvent

        switch parsed {
        case .delta(let chunk):
            if !chunk.isEmpty {
                eventToEmit = .delta(chunk)
            }

        case .completed(let text, let duration):
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            current.worker = nil
            activeRequest = nil

            let sanitized = AgyStreamParser.sanitizeOutput(text)
            let finalText = sanitized.isEmpty ? current.accumulator.fallbackText() : sanitized
            let reportedElapsed = duration ?? elapsed

            worker.isBusy = false
            worker.turnsCompleted += 1
            worker.cumulativeChars += current.sourceText.count + finalText.count

            let needsRecycle = worker.turnsCompleted >= maxPersistentTurns
                || worker.cumulativeChars >= maxPersistentChars
            if needsRecycle || isShutDown || !worker.isAlive {
                worker.isAlive = false
                handleToTerminate = worker.handle
                shouldPrewarmReplacement = usePersistentWorker && !isShutDown && idleWorker == nil
            } else if idleWorker == nil {
                idleWorker = worker
            } else {
                worker.isAlive = false
                handleToTerminate = worker.handle
            }

            if finalText.isEmpty {
                eventToEmit = .failed(message: "翻译结果为空，请重试。", elapsedSeconds: reportedElapsed)
            } else {
                cache.set(finalText, for: current.sourceText, targetLanguage: current.targetLanguage)
                eventToEmit = .completed(text: finalText, elapsedSeconds: reportedElapsed, fromCache: false)
            }

        case .failed(let message, let duration):
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            current.worker = nil
            activeRequest = nil

            worker.isBusy = false
            worker.isAlive = false
            handleToTerminate = worker.handle
            shouldPrewarmReplacement = usePersistentWorker && !isShutDown && idleWorker == nil

            eventToEmit = .failed(message: message, elapsedSeconds: duration ?? elapsed)

        case .initialized, .ignored:
            break
        }
        stateLock.unlock()

        handleToTerminate?.terminate()
        if shouldPrewarmReplacement {
            prewarm()
        }
        if let eventToEmit, let callback {
            callback(eventToEmit)
        }
    }

    private func handlePersistentStderr(_ chunk: String, from worker: PersistentWorker) {
        stateLock.lock()
        if worker.stderrBuffer.count < 4096 {
            worker.stderrBuffer += chunk
        }
        if let current = activeRequest,
           current.isPersistent,
           current.worker?.id == worker.id,
           !current.finished,
           current.stderrBuffer.count < 4096
        {
            current.stderrBuffer += chunk
        }
        stateLock.unlock()
    }

    private func handlePersistentExit(exitCode: Int32, from worker: PersistentWorker) {
        var eventToEmit: TranslationEvent?
        var callback: (@Sendable (TranslationEvent) -> Void)?
        var requestToFallback: ActiveRequest?
        var shouldPrewarmReplacement = false

        stateLock.lock()
        worker.isAlive = false
        worker.isBusy = false

        if idleWorker?.id == worker.id {
            idleWorker = nil
            stateLock.unlock()
            return
        }

        guard let current = activeRequest,
              current.isPersistent,
              current.worker?.id == worker.id,
              !current.finished
        else {
            stateLock.unlock()
            return
        }

        let elapsed = max(0, Date().timeIntervalSince(current.startedAt))
        let fallback = current.accumulator.fallbackText()

        if exitCode == 0 && !fallback.isEmpty {
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            current.worker = nil
            activeRequest = nil
            cache.set(fallback, for: current.sourceText, targetLanguage: current.targetLanguage)
            eventToEmit = .completed(text: fallback, elapsedSeconds: elapsed, fromCache: false)
            callback = current.onEvent
            shouldPrewarmReplacement = usePersistentWorker && !isShutDown && idleWorker == nil
        } else if !current.didFallbackToSingleShot && !isShutDown {
            // Transparent fallback to single-shot `-p` when persistent worker exits unexpectedly
            current.worker = nil
            requestToFallback = current
        } else {
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            current.worker = nil
            activeRequest = nil
            let stderr = current.stderrBuffer.isEmpty ? worker.stderrBuffer : current.stderrBuffer
            eventToEmit = .failed(
                message: Self.summarizeFailure(exitCode: exitCode, stderr: stderr),
                elapsedSeconds: elapsed
            )
            callback = current.onEvent
        }
        stateLock.unlock()

        if let requestToFallback {
            fallbackToSingleShot(request: requestToFallback)
            return
        }
        if shouldPrewarmReplacement {
            prewarm()
        }
        if let eventToEmit, let callback {
            callback(eventToEmit)
        }
    }

    // MARK: - Single-Shot Callbacks

    private func handleSingleShotStdoutLine(_ line: String, requestID: UUID) {
        var eventToEmit: TranslationEvent?
        var callback: (@Sendable (TranslationEvent) -> Void)?

        stateLock.lock()
        guard let current = activeRequest,
              current.id == requestID,
              !current.isPersistent,
              !current.finished
        else {
            stateLock.unlock()
            return
        }

        let parsed = current.accumulator.ingestLine(line)
        let elapsed = max(0, Date().timeIntervalSince(current.startedAt))
        callback = current.onEvent

        switch parsed {
        case .delta(let chunk):
            if !chunk.isEmpty {
                eventToEmit = .delta(chunk)
            }

        case .completed(let text, let duration):
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            activeRequest = nil

            let sanitized = AgyStreamParser.sanitizeOutput(text)
            let finalText = sanitized.isEmpty ? current.accumulator.fallbackText() : sanitized
            let reportedElapsed = duration ?? elapsed

            if finalText.isEmpty {
                eventToEmit = .failed(message: "翻译结果为空，请重试。", elapsedSeconds: reportedElapsed)
            } else {
                cache.set(finalText, for: current.sourceText, targetLanguage: current.targetLanguage)
                eventToEmit = .completed(text: finalText, elapsedSeconds: reportedElapsed, fromCache: false)
            }

        case .failed(let message, let duration):
            current.finished = true
            current.timeoutItem?.cancel()
            current.timeoutItem = nil
            activeRequest = nil
            eventToEmit = .failed(message: message, elapsedSeconds: duration ?? elapsed)

        case .initialized, .ignored:
            break
        }
        stateLock.unlock()

        if let eventToEmit, let callback {
            callback(eventToEmit)
        }
    }

    private func handleSingleShotStderr(_ chunk: String, requestID: UUID) {
        stateLock.lock()
        if let current = activeRequest,
           current.id == requestID,
           !current.isPersistent,
           !current.finished,
           current.stderrBuffer.count < 4096
        {
            current.stderrBuffer += chunk
        }
        stateLock.unlock()
    }

    private func handleSingleShotExit(exitCode: Int32, requestID: UUID) {
        var eventToEmit: TranslationEvent?
        var callback: (@Sendable (TranslationEvent) -> Void)?

        stateLock.lock()
        guard let current = activeRequest,
              current.id == requestID,
              !current.isPersistent,
              !current.finished
        else {
            stateLock.unlock()
            return
        }

        current.finished = true
        current.timeoutItem?.cancel()
        current.timeoutItem = nil
        activeRequest = nil

        let elapsed = max(0, Date().timeIntervalSince(current.startedAt))
        let fallback = current.accumulator.fallbackText()
        callback = current.onEvent

        if exitCode == 0 && !fallback.isEmpty {
            cache.set(fallback, for: current.sourceText, targetLanguage: current.targetLanguage)
            eventToEmit = .completed(text: fallback, elapsedSeconds: elapsed, fromCache: false)
        } else {
            let message = Self.summarizeFailure(exitCode: exitCode, stderr: current.stderrBuffer)
            eventToEmit = .failed(message: message, elapsedSeconds: elapsed)
        }
        stateLock.unlock()

        if let eventToEmit, let callback {
            callback(eventToEmit)
        }
    }

    // MARK: - Timeout & Error Helpers

    private func scheduleTimeoutWatchdog(for request: ActiveRequest) {
        let requestID = request.id
        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.handleTimeout(requestID: requestID)
        }

        stateLock.lock()
        if activeRequest?.id == requestID && !request.finished {
            request.timeoutItem = timeoutItem
            callbackQueue.asyncAfter(deadline: .now() + max(0.05, config.timeoutSeconds), execute: timeoutItem)
        }
        stateLock.unlock()
    }

    private func handleTimeout(requestID: UUID) {
        var handleToTerminate: AgyProcessHandle?
        var elapsed: Double = 0
        var callback: (@Sendable (TranslationEvent) -> Void)?
        var shouldPrewarmReplacement = false

        stateLock.lock()
        if let current = activeRequest, current.id == requestID, !current.finished {
            current.finished = true
            current.timeoutItem = nil
            if let worker = current.worker {
                worker.isAlive = false
                worker.isBusy = false
                handleToTerminate = worker.handle
                shouldPrewarmReplacement = usePersistentWorker && !isShutDown && idleWorker == nil
            } else {
                handleToTerminate = current.singleShotHandle
            }
            elapsed = max(0, Date().timeIntervalSince(current.startedAt))
            callback = current.onEvent
            activeRequest = nil
        }
        stateLock.unlock()

        handleToTerminate?.terminate()
        if shouldPrewarmReplacement {
            prewarm()
        }
        if let callback {
            let timeoutSecondsInt = max(1, Int(config.timeoutSeconds.rounded()))
            callback(.failed(message: "翻译请求超时（\(timeoutSecondsInt)s），请重试。", elapsedSeconds: elapsed))
        }
    }

    private static func summarizeFailure(exitCode: Int32, stderr: String) -> String {
        let lines = stderr
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { line in
                !(line.hasPrefix("I") || line.hasPrefix("W")) || !line.contains("]")
            }

        if let lastMeaningful = lines.last {
            return String(lastMeaningful.prefix(240))
        }
        return "agy 翻译进程异常退出（exit code \(exitCode)）。"
    }
}
