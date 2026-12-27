import XCTest
@testable import TranslateBotCore

final class EnglishTextFilterTests: XCTestCase {
    func testAllowsCleanEnglishWordsAndSentences() {
        let validInputs = [
            "Hello",
            "world",
            "well-known",
            "don't",
            "OpenAI",
            "The quick brown fox jumps over the lazy dog.",
            "Swift 5.9 introduces macros, which reduce boilerplate.",
            "Use {name} as a placeholder in the template.",
            "Input -> Output: fast and accurate.",
            "\u{200B}  Translate this English sentence.\u{FEFF}\n"
        ]

        for input in validInputs {
            let decision = EnglishTextFilter.evaluate(input)
            guard case .allow(let cleaned) = decision else {
                XCTFail("Expected allow for \(input.debugDescription), got \(decision)")
                continue
            }
            XCTAssertFalse(cleaned.isEmpty)
            XCTAssertFalse(cleaned.contains("\u{200B}"))
            XCTAssertFalse(cleaned.contains("\u{FEFF}"))
        }
    }

    func testRejectsEmptyShortAndTooLong() {
        XCTAssertEqual(EnglishTextFilter.evaluate(""), .reject(reason: "empty"))
        XCTAssertEqual(EnglishTextFilter.evaluate("   \n\t\u{200B}  "), .reject(reason: "empty"))
        XCTAssertEqual(EnglishTextFilter.evaluate("a"), .reject(reason: "too_short"))

        let tooLong = String(repeating: "a", count: 4001)
        XCTAssertEqual(EnglishTextFilter.evaluate(tooLong), .reject(reason: "too_long"))
    }

    func testRejectsURLsEmailsAndFilePaths() {
        let rejected = [
            "https://example.com/docs/getting-started",
            "http://localhost:8080/api/v1",
            "www.apple.com/macos",
            "github.com/apple/swift",
            "alice@example.com",
            "dev.team+alerts@sub.domain.org",
            "/Users/zhuosai/code/TranslateBot",
            "~/Library/Caches/TranslateBot",
            "./scripts/build-app.sh",
            "../README.md",
            #"C:\Users\dev\Documents\notes.txt"#
        ]

        for input in rejected {
            if case .allow = EnglishTextFilter.evaluate(input) {
                XCTFail("Expected reject for \(input)")
            }
        }
    }

    func testRejectsHashesUUIDsHexDatesIPsAndSemver() {
        let rejected = [
            "93cbb06c-9e6b-4814-86c9-724dd06b03a4",
            "0xDEADBEEF",
            "deadbeef",
            "a1b2c3d4e5f67890",
            "f4a91c2",
            "123456789",
            "2026-12-26",
            "2026-12-26T15:17:06Z",
            "12:30 PM",
            "192.168.1.1",
            "10.0.0.1:8080",
            "2001:0db8:85a3:0000:0000:8a2e:0370:7334",
            "v1.2.3-beta.1",
            "2.0.0"
        ]

        for input in rejected {
            if case .allow = EnglishTextFilter.evaluate(input) {
                XCTFail("Expected reject for \(input)")
            }
        }
    }

    func testRejectsNonEnglishAndMixedCJKDominant() {
        let rejected = [
            "使用 AI 写代码",
            "你好世界",
            "TranslateBot 是一款本地划词翻译工具",
            "こんにちは世界",
            "A 1 B 2"
        ]

        for input in rejected {
            if case .allow = EnglishTextFilter.evaluate(input) {
                XCTFail("Expected reject for \(input)")
            }
        }
    }

    func testRejectsSingleTokenCodeIdentifiers() {
        let rejected = [
            "camelCase",
            "getUserById",
            "snake_case",
            "max_retry_count",
            "item123",
            "foo.bar",
            "NSApp.shared",
            "foo-",
            "foo--bar"
        ]

        for input in rejected {
            if case .allow = EnglishTextFilter.evaluate(input) {
                XCTFail("Expected reject for single-token identifier \(input)")
            }
        }
    }

    func testRejectsDenseCodeBlocks() {
        let codeBlocks = [
            "const add = (a, b) => { if (a === b) return a; };",
            "for (int i = 0; i < n; i++) { sum += arr[i]; }",
            #"{"event": "result", "status": "SUCCESS", "count": 42}"#,
            """
            func compute(x: Int) -> Int {
                let y = x * 2;
                return y;
            }
            """
        ]

        for code in codeBlocks {
            let decision = EnglishTextFilter.evaluate(code)
            XCTAssertEqual(decision, .reject(reason: "code_block"), "Expected code_block reject for: \(code)")
        }
    }
}
