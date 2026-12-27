import XCTest
@testable import TranslateBotCore

final class TextFormatterTests: XCTestCase {
    func testMergesAccidentalHardLineBreaksInEnglish() {
        let raw = "The quick brown\nfox jumps over\nthe lazy dog."
        XCTAssertEqual(
            TextFormatter.formatParagraphs(raw),
            ["The quick brown fox jumps over the lazy dog."]
        )
    }

    func testMergesAccidentalHardLineBreaksInChineseWithoutExtraSpaces() {
        let raw = "这是一个被意外\n断开的中文句子，\n需要平滑合并。"
        XCTAssertEqual(
            TextFormatter.formatParagraphs(raw),
            ["这是一个被意外断开的中文句子，需要平滑合并。"]
        )
    }

    func testPreservesSpaceAcrossMixedCJKAndLatinLineBreaks() {
        let raw = "支持\nmacOS\n系统与\nSwift 语言。"
        XCTAssertEqual(
            TextFormatter.formatParagraphs(raw),
            ["支持 macOS 系统与 Swift 语言。"]
        )
    }

    func testSplitsDoubleNewlinesIntoDistinctParagraphs() {
        let raw = "第一段内容。\n第二行属于第一段。\n\n第二段内容。\n\n\n第三段内容。"
        XCTAssertEqual(
            TextFormatter.formatParagraphs(raw),
            [
                "第一段内容。第二行属于第一段。",
                "第二段内容。",
                "第三段内容。"
            ]
        )
    }

    func testSplitsGluedDotNumberedListMidParagraph() {
        let raw = "主要步骤如下：1. 安装依赖 2. 运行构建 3. 启动应用"
        XCTAssertEqual(
            TextFormatter.formatParagraphs(raw),
            [
                "主要步骤如下：",
                "1. 安装依赖",
                "2. 运行构建",
                "3. 启动应用"
            ]
        )
    }

    func testSplitsGluedChinesePauseNumberedListMidParagraph() {
        let raw = "核心优势：1、轻量高效 2、本地隐私 3、极简界面"
        XCTAssertEqual(
            TextFormatter.formatParagraphs(raw),
            [
                "核心优势：",
                "1、轻量高效",
                "2、本地隐私",
                "3、极简界面"
            ]
        )
    }

    func testPreservesSeparateLineNumberedListItems() {
        let raw = "1. 第一项内容\n跨行补充说明。\n2. 第二项内容。\n3. 第三项内容。"
        XCTAssertEqual(
            TextFormatter.formatParagraphs(raw),
            [
                "1. 第一项内容跨行补充说明。",
                "2. 第二项内容。",
                "3. 第三项内容。"
            ]
        )
    }

    func testDoesNotSplitDecimalsOrVersionNumbers() {
        let raw = "Swift 5.9 requires macOS 13.0 and approximates pi as 3.14."
        XCTAssertEqual(
            TextFormatter.formatParagraphs(raw),
            ["Swift 5.9 requires macOS 13.0 and approximates pi as 3.14."]
        )
    }

    func testCleanForCopyJoinsFormattedParagraphs() {
        let raw = "第一段\n合并行。\n\n1. 要点一 2. 要点二"
        XCTAssertEqual(
            TextFormatter.cleanForCopy(raw),
            "第一段合并行。\n\n1. 要点一\n\n2. 要点二"
        )
        XCTAssertEqual(TextFormatter.cleanForCopy("   \n\n  "), "")
    }
}
