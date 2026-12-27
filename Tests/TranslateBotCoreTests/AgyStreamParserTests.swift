import Foundation
import XCTest
@testable import TranslateBotCore

private final class MockProcessHandle: AgyProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var _terminated = false
    private var _stdinClosed = false
    private var _stdinWrites: [Data] = []
    var shouldThrowOnWrite: Error?

    var isTerminated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _terminated
    }

    var isStdinClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stdinClosed
    }

    var stdinLines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _stdinWrites.compactMap { String(data: $0, encoding: .utf8) }
    }

    func writeStdin(_ data: Data) throws {
        lock.lock()
        if let err = shouldThrowOnWrite {
            lock.unlock()
            throw err
        }
        _stdinWrites.append(data)
        lock.unlock()
    }

    func closeStdin() {
        lock.lock()
        _stdinClosed = true
        lock.unlock()
    }

    func terminate() {
        lock.lock()
        _stdinClosed = true
        _terminated = true
        lock.unlock()
    }
}

private final class MockProcessInvocation: @unchecked Sendable {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
    let workingDirectory: URL
    let handle = MockProcessHandle()
    private let onStdoutLine: @Sendable (String) -> Void
    private let onStderrData: @Sendable (String) -> Void
    private let onExit: @Sendable (Int32) -> Void

    init(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        onStdoutLine: @escaping @Sendable (String) -> Void,
        onStderrData: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.onStdoutLine = onStdoutLine
        self.onStderrData = onStderrData
        self.onExit = onExit
    }

    func sendStdout(_ line: String) {
        onStdoutLine(line)
    }

    func sendStderr(_ text: String) {
        onStderrData(text)
    }

    func exit(code: Int32) {
        onExit(code)
    }
}

private final class MockProcessRunner: AgyProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _invocations: [MockProcessInvocation] = []
    var shouldThrowOnStart: Error?
    var failWriteOnInvocationIndex: Int?
    var onStartInvocation: (@Sendable (Int, MockProcessInvocation) -> Void)?

    var invocations: [MockProcessInvocation] {
        lock.lock()
        defer { lock.unlock() }
        return _invocations
    }

    func start(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        onStdoutLine: @escaping @Sendable (String) -> Void,
        onStderrData: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> AgyProcessHandle {
        if let error = shouldThrowOnStart {
            throw error
        }
        let invocation = MockProcessInvocation(
            executablePath: executablePath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            onStdoutLine: onStdoutLine,
            onStderrData: onStderrData,
            onExit: onExit
        )
        lock.lock()
        let index = _invocations.count
        if failWriteOnInvocationIndex == index {
            invocation.handle.shouldThrowOnWrite = AgyProcessError.stdinWriteFailed("broken pipe")
        }
        _invocations.append(invocation)
        let callback = onStartInvocation
        lock.unlock()

        callback?(index, invocation)
        return invocation.handle
    }
}

private final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [TranslationEvent] = []

    func append(_ event: TranslationEvent) {
        lock.lock()
        _events.append(event)
        lock.unlock()
    }

    var events: [TranslationEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }
}

final class AgyStreamParserTests: XCTestCase {
    func testBuildPromptAndEncodeUserMessageLine() throws {
        let prompt = AgyStreamParser.buildPrompt(text: "Hello world")
        XCTAssertTrue(prompt.contains("Translate to Simplified Chinese only."))
        XCTAssertTrue(prompt.contains("<source_text>\nHello world\n</source_text>"))
        XCTAssertLessThan(prompt.count, 200)

        let lineData = try AgyStreamParser.encodeUserMessageLine(prompt: prompt)
        let lineString = try XCTUnwrap(String(data: lineData, encoding: .utf8))
        XCTAssertTrue(lineString.hasSuffix("\n"))
        let jsonData = Data(lineString.trimmingCharacters(in: .newlines).utf8)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(obj["event"] as? String, "user")
        let message = try XCTUnwrap(obj["message"] as? [String: Any])
        XCTAssertEqual(message["content"] as? String, prompt)
    }

    func testParsesVerifiedAgyStreamJSONLines() {
        let initLine = #"{"event":"init","conversation_id":"conv-1","init":{"model":"gemini-helium-low","cwd":"/tmp"}}"#
        XCTAssertEqual(
            AgyStreamParser.parseLine(initLine),
            .initialized(model: "gemini-helium-low", conversationID: "conv-1")
        )

        let userStepLine = #"{"event":"step_update","step_update":{"step_index":0,"state":"DONE","step_type":"user_input"}}"#
        XCTAssertEqual(AgyStreamParser.parseLine(userStepLine), .ignored)

        let thinkingStepLine = #"{"event":"step_update","step_update":{"step_index":1,"state":"ACTIVE","step_type":"thinking","text_delta":"secret thought"}}"#
        XCTAssertEqual(AgyStreamParser.parseLine(thinkingStepLine), .ignored)

        let deltaLine = #"{"event":"step_update","step_update":{"step_index":1,"state":"ACTIVE","step_type":"agent_response","text_delta":"你好世界"}}"#
        XCTAssertEqual(AgyStreamParser.parseLine(deltaLine), .delta("你好世界"))

        let resultLine = #"{"event":"result","result":{"status":"SUCCESS","response":"你好世界\n","duration_seconds":1.42}}"#
        XCTAssertEqual(
            AgyStreamParser.parseLine(resultLine),
            .completed(text: "你好世界\n", durationSeconds: 1.42)
        )

        let errorResultLine = #"{"event":"result","result":{"status":"ERROR","error":"quota exceeded","duration_seconds":0.3}}"#
        XCTAssertEqual(
            AgyStreamParser.parseLine(errorResultLine),
            .failed(message: "quota exceeded", durationSeconds: 0.3)
        )
    }

    func testPlainTextFallbackAndGlogFiltering() {
        XCTAssertEqual(AgyStreamParser.parseLine("I1226 23:17:12.686 server.go:4119] Starting"), .ignored)
        XCTAssertEqual(AgyStreamParser.parseLine("ERROR: logging before google.Init"), .ignored)
        XCTAssertEqual(AgyStreamParser.parseLine("你好世界"), .delta("你好世界"))
        XCTAssertEqual(AgyStreamParser.sanitizeOutput("```\n你好世界\n```"), "你好世界")
    }

    func testTranslationCacheDefaultCapacityLRUAndDiskPersistence() throws {
        let defaultCache = TranslationCache()
        XCTAssertEqual(defaultCache.capacity, 256)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslateBotCacheTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent("translation-cache.json")

        let cache1 = TranslationCache(capacity: 2, persistenceURL: cacheURL, writeDebounceSeconds: 0.05)
        cache1.set("一", for: "one", targetLanguage: "Simplified Chinese")
        cache1.set("二", for: "two", targetLanguage: "Simplified Chinese")
        XCTAssertEqual(cache1.count, 2)

        // Touch "one" so "two" becomes least-recently-used
        XCTAssertEqual(cache1.get(source: "  one ", targetLanguage: "Simplified Chinese"), "一")

        // Insert "three" -> evicts "two"
        cache1.set("三", for: "three", targetLanguage: "Simplified Chinese")
        XCTAssertEqual(cache1.count, 2)
        XCTAssertNil(cache1.get(source: "two", targetLanguage: "Simplified Chinese"))

        // Flush to disk and reload in a brand-new cache instance
        cache1.flushPersistence()
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        let cache2 = TranslationCache(capacity: 2, persistenceURL: cacheURL, writeDebounceSeconds: 0.05)
        XCTAssertEqual(cache2.count, 2)
        XCTAssertEqual(cache2.get(source: "one", targetLanguage: "Simplified Chinese"), "一")
        XCTAssertEqual(cache2.get(source: "three", targetLanguage: "Simplified Chinese"), "三")
        XCTAssertNil(cache2.get(source: "two", targetLanguage: "Simplified Chinese"))
    }

    func testPersistentWorkerPrewarmAndMultiTurnReuse() {
        let runner = MockProcessRunner()
        let prewarmExp = expectation(description: "Prewarm spawns persistent worker")
        runner.onStartInvocation = { index, _ in
            if index == 0 {
                prewarmExp.fulfill()
            }
        }

        let translator = AgyTranslator(
            config: .default,
            cache: TranslationCache(),
            runner: runner,
            agyPathResolver: { _ in "/Users/test/.local/bin/agy" },
            usePersistentWorker: true
        )
        defer { translator.shutdown() }

        translator.prewarm()
        wait(for: [prewarmExp], timeout: 1.5)
        // Brief pause so prewarm stores the handle into idleWorker
        Thread.sleep(forTimeInterval: 0.03)

        XCTAssertEqual(runner.invocations.count, 1)
        let worker = runner.invocations[0]
        XCTAssertEqual(worker.arguments, [
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--model", "gemini-helium-low",
            "--effort", "low",
            "--disable-slash-commands",
            "--print="
        ])
        XCTAssertTrue((worker.environment["PATH"] ?? "").contains(".local/bin"))
        XCTAssertTrue(worker.workingDirectory.path.contains("empty-cwd"))

        // Turn 1 reuses prewarmed worker (no new process spawned)
        let collector1 = EventCollector()
        translator.translate(text: "Hello world") { collector1.append($0) }
        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertEqual(worker.handle.stdinLines.count, 1)
        XCTAssertTrue(worker.handle.stdinLines[0].contains(#""event":"user""#))
        XCTAssertTrue(worker.handle.stdinLines[0].contains("Hello world"))

        worker.sendStdout(#"{"event":"init","conversation_id":"c1","init":{"model":"gemini-helium-low"}}"#)
        worker.sendStdout(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"你好"}}"#)
        worker.sendStdout(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"世界"}}"#)
        worker.sendStdout(#"{"event":"result","result":{"status":"SUCCESS","response":"你好世界\n","duration_seconds":1.2}}"#)

        // Completed immediately on `result` without process exit
        XCTAssertFalse(worker.handle.isTerminated)
        XCTAssertEqual(collector1.events, [
            .started,
            .delta("你好"),
            .delta("世界"),
            .completed(text: "你好世界", elapsedSeconds: 1.2, fromCache: false)
        ])

        // Turn 2 reuses the SAME persistent worker process!
        let collector2 = EventCollector()
        translator.translate(text: "Good morning") { collector2.append($0) }
        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertEqual(worker.handle.stdinLines.count, 2)
        XCTAssertTrue(worker.handle.stdinLines[1].contains("Good morning"))

        worker.sendStdout(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"早上好"}}"#)
        worker.sendStdout(#"{"event":"result","result":{"status":"SUCCESS","response":"早上好\n","duration_seconds":0.9}}"#)

        XCTAssertFalse(worker.handle.isTerminated)
        XCTAssertEqual(collector2.events, [
            .started,
            .delta("早上好"),
            .completed(text: "早上好", elapsedSeconds: 0.9, fromCache: false)
        ])

        // Cache hit for Turn 1 does not spawn a process or write to stdin
        let cacheCollector = EventCollector()
        translator.translate(text: "Hello world") { cacheCollector.append($0) }
        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertEqual(worker.handle.stdinLines.count, 2)
        if case .completed(let text, _, let fromCache) = cacheCollector.events.last {
            XCTAssertEqual(text, "你好世界")
            XCTAssertTrue(fromCache)
        } else {
            XCTFail("Expected cache hit, got \(cacheCollector.events)")
        }
    }

    func testPersistentMidTurnCancellationIsolatesStaleTokens() {
        let runner = MockProcessRunner()
        let translator = AgyTranslator(
            config: .default,
            cache: TranslationCache(),
            runner: runner,
            agyPathResolver: { _ in "/usr/local/bin/agy" },
            usePersistentWorker: true
        )
        defer { translator.shutdown() }

        let collector1 = EventCollector()
        let collector2 = EventCollector()

        translator.translate(text: "First request") { collector1.append($0) }
        XCTAssertEqual(runner.invocations.count, 1)
        runner.invocations[0].sendStdout(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"旧"}}"#)

        // New request while Turn 1 is still busy -> terminates Worker 1 and spawns Worker 2
        translator.translate(text: "Second request") { collector2.append($0) }
        XCTAssertEqual(runner.invocations.count, 2)
        XCTAssertTrue(runner.invocations[0].handle.isTerminated)
        XCTAssertFalse(runner.invocations[1].handle.isTerminated)

        // Late stale tokens from Worker 1 must NOT bleed into collector1 or collector2
        runner.invocations[0].sendStdout(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"残留"}}"#)
        runner.invocations[0].sendStdout(#"{"event":"result","result":{"status":"SUCCESS","response":"旧结果"}}"#)
        runner.invocations[0].exit(code: 15)

        XCTAssertEqual(collector1.events, [.started, .delta("旧")])
        XCTAssertEqual(collector2.events, [.started])

        // Worker 2 completes Turn 2 cleanly
        runner.invocations[1].sendStdout(#"{"event":"result","result":{"status":"SUCCESS","response":"新结果","duration_seconds":0.7}}"#)
        XCTAssertEqual(collector2.events, [
            .started,
            .completed(text: "新结果", elapsedSeconds: 0.7, fromCache: false)
        ])
    }

    func testPersistentWorkerCrashAndStdinErrorFallbackToSingleShot() {
        // Case 1: Persistent worker crashes with exit code 1 before emitting result
        let runner1 = MockProcessRunner()
        let translator1 = AgyTranslator(
            config: .default,
            cache: TranslationCache(),
            runner: runner1,
            agyPathResolver: { _ in "/usr/local/bin/agy" },
            usePersistentWorker: true
        )
        defer { translator1.shutdown() }

        let collector1 = EventCollector()
        translator1.translate(text: "Crash fallback test") { collector1.append($0) }
        XCTAssertEqual(runner1.invocations.count, 1)
        XCTAssertTrue(runner1.invocations[0].arguments.contains("--input-format"))

        // Simulate persistent worker crash
        runner1.invocations[0].sendStderr("unexpected EOF\n")
        runner1.invocations[0].exit(code: 1)

        // Transparently spawned single-shot `-p` invocation
        XCTAssertEqual(runner1.invocations.count, 2)
        XCTAssertTrue(runner1.invocations[1].arguments.contains("-p"))
        XCTAssertFalse(runner1.invocations[1].arguments.contains("--input-format"))

        runner1.invocations[1].sendStdout(#"{"event":"result","result":{"status":"SUCCESS","response":"降级成功","duration_seconds":1.1}}"#)
        runner1.invocations[1].exit(code: 0)

        XCTAssertEqual(collector1.events, [
            .started,
            .completed(text: "降级成功", elapsedSeconds: 1.1, fromCache: false)
        ])

        // Case 2: writeStdin throws -> terminates persistent worker & falls back to single-shot
        let runner2 = MockProcessRunner()
        runner2.failWriteOnInvocationIndex = 0
        let translator2 = AgyTranslator(
            config: .default,
            cache: TranslationCache(),
            runner: runner2,
            agyPathResolver: { _ in "/usr/local/bin/agy" },
            usePersistentWorker: true
        )
        defer { translator2.shutdown() }

        let collector2 = EventCollector()
        translator2.translate(text: "Broken pipe test") { collector2.append($0) }
        XCTAssertEqual(runner2.invocations.count, 2)
        XCTAssertTrue(runner2.invocations[0].handle.isTerminated)
        XCTAssertTrue(runner2.invocations[1].arguments.contains("-p"))

        runner2.invocations[1].sendStdout(#"{"event":"result","result":{"status":"SUCCESS","response":"管道降级成功","duration_seconds":0.9}}"#)
        runner2.invocations[1].exit(code: 0)
        XCTAssertEqual(collector2.events, [
            .started,
            .completed(text: "管道降级成功", elapsedSeconds: 0.9, fromCache: false)
        ])
    }

    func testPersistentWorkerRecyclesAtTurnLimit() {
        let runner = MockProcessRunner()
        let replacementExp = expectation(description: "Replacement worker prewarmed after recycle")
        runner.onStartInvocation = { index, _ in
            if index == 1 {
                replacementExp.fulfill()
            }
        }

        let translator = AgyTranslator(
            config: .default,
            cache: TranslationCache(),
            runner: runner,
            agyPathResolver: { _ in "/usr/local/bin/agy" },
            usePersistentWorker: true,
            maxPersistentTurns: 2
        )
        defer { translator.shutdown() }

        // Turn 1 on Worker 0
        let c1 = EventCollector()
        translator.translate(text: "Turn one") { c1.append($0) }
        XCTAssertEqual(runner.invocations.count, 1)
        runner.invocations[0].sendStdout(#"{"event":"result","result":{"status":"SUCCESS","response":"第一轮","duration_seconds":0.5}}"#)
        XCTAssertFalse(runner.invocations[0].handle.isTerminated)

        // Turn 2 on Worker 0 -> hits turn limit (2), terminates Worker 0, prewarms Worker 1
        let c2 = EventCollector()
        translator.translate(text: "Turn two") { c2.append($0) }
        XCTAssertEqual(runner.invocations.count, 1)
        runner.invocations[0].sendStdout(#"{"event":"result","result":{"status":"SUCCESS","response":"第二轮","duration_seconds":0.5}}"#)
        XCTAssertTrue(runner.invocations[0].handle.isTerminated)

        wait(for: [replacementExp], timeout: 1.5)
        Thread.sleep(forTimeInterval: 0.03)
        XCTAssertEqual(runner.invocations.count, 2)
        XCTAssertFalse(runner.invocations[1].handle.isTerminated)
    }

    func testPersistentWorkerTimeoutAndShutdownCleanup() {
        let runner = MockProcessRunner()
        let config = TranslationConfig(model: "gemini-helium-low", effort: "low", timeoutSeconds: 0.15)
        let translator = AgyTranslator(
            config: config,
            cache: TranslationCache(),
            runner: runner,
            agyPathResolver: { _ in "/usr/local/bin/agy" },
            usePersistentWorker: true
        )

        let exp = expectation(description: "Timeout fires")
        let collector = EventCollector()
        translator.translate(text: "Slow sentence") { event in
            collector.append(event)
            if case .failed = event {
                exp.fulfill()
            }
        }

        wait(for: [exp], timeout: 1.5)
        XCTAssertTrue(runner.invocations[0].handle.isTerminated)
        if case .failed(let message, _) = collector.events.last {
            XCTAssertTrue(message.contains("超时"))
        } else {
            XCTFail("Expected timeout failure event, got \(collector.events)")
        }

        // Wait briefly for replacement prewarm, then verify shutdown terminates ALL workers
        Thread.sleep(forTimeInterval: 0.05)
        translator.shutdown()
        for invocation in runner.invocations {
            XCTAssertTrue(invocation.handle.isTerminated)
        }
    }

    func testSingleShotModeFallbackPlainTextAndErrors() {
        let runner = MockProcessRunner()
        let translator = AgyTranslator(
            config: .default,
            cache: TranslationCache(),
            runner: runner,
            agyPathResolver: { _ in "/usr/local/bin/agy" },
            usePersistentWorker: false
        )

        // Plain-text fallback on exit 0
        let plainCollector = EventCollector()
        translator.translate(text: "Plain output") { plainCollector.append($0) }
        XCTAssertTrue(runner.invocations[0].arguments.contains("-p"))
        XCTAssertTrue(runner.invocations[0].arguments.contains("30s"))
        runner.invocations[0].sendStdout("纯文本译文")
        runner.invocations[0].exit(code: 0)
        if case .completed(let text, _, let fromCache) = plainCollector.events.last {
            XCTAssertEqual(text, "纯文本译文")
            XCTAssertFalse(fromCache)
        } else {
            XCTFail("Expected plain-text completion, got \(plainCollector.events)")
        }

        // Non-zero exit with stderr error
        let errCollector = EventCollector()
        translator.translate(text: "Failing output") { errCollector.append($0) }
        runner.invocations[1].sendStderr("authentication required: run agy login\n")
        runner.invocations[1].exit(code: 1)
        if case .failed(let message, _) = errCollector.events.last {
            XCTAssertTrue(message.contains("authentication required"))
        } else {
            XCTFail("Expected failed event, got \(errCollector.events)")
        }

        // Missing binary
        let missingTranslator = AgyTranslator(
            config: .default,
            cache: TranslationCache(),
            runner: runner,
            agyPathResolver: { _ in nil }
        )
        let missingCollector = EventCollector()
        missingTranslator.translate(text: "No binary") { missingCollector.append($0) }
        if case .failed(let message, _) = missingCollector.events.last {
            XCTAssertTrue(message.contains("未找到 agy"))
        } else {
            XCTFail("Expected missing binary failure, got \(missingCollector.events)")
        }
    }
}
