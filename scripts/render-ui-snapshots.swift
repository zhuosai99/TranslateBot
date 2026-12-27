#!/usr/bin/env swift
import AppKit
import Foundation
import WebKit

struct SnapshotJob {
    let filename: String
    let script: String
}

@MainActor
final class SnapshotRenderer: NSObject, WKNavigationDelegate {
    private let outputDir: URL
    private let htmlURL: URL
    private let window: NSWindow
    private let webView: WKWebView
    private var jobs: [SnapshotJob]
    private var currentIndex = 0
    private var exitCode: Int32 = 0

    init(outputDir: URL, htmlURL: URL, jobs: [SnapshotJob]) {
        self.outputDir = outputDir
        self.htmlURL = htmlURL
        self.jobs = jobs

        let frame = NSRect(x: 0, y: 0, width: 436, height: 500)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        self.window = window

        let config = WKWebViewConfiguration()
        let webView = WKWebView(frame: frame, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.layer?.backgroundColor = NSColor.clear.cgColor
        self.webView = webView

        super.init()

        window.contentView = webView
        webView.navigationDelegate = self
    }

    func start() {
        webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Disable CSS transitions in offscreen snapshot capture so programmatic state
        // switches settle immediately before WKWebView.takeSnapshot.
        let prepJS = """
        (() => {
          const style = document.createElement('style');
          style.textContent = '*, *::before, *::after { transition: none !important; } .skeleton-bar { animation: none !important; background-color: var(--skeleton-to) !important; }';
          document.head.appendChild(style);
        })();
        """
        webView.evaluateJavaScript(prepJS) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self.runNextJob()
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fputs("Navigation failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fputs("Provisional navigation failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    private func runNextJob() {
        guard currentIndex < jobs.count else {
            exit(exitCode)
        }

        let job = jobs[currentIndex]
        currentIndex += 1

        webView.evaluateJavaScript(job.script) { _, error in
            if let error {
                fputs("JS error for \(job.filename): \(error.localizedDescription)\n", stderr)
                self.exitCode = 1
                self.runNextJob()
                return
            }

            // Wait for layout, ResizeObserver, and overflow fade-mask recomputation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.captureSnapshot(filename: job.filename)
            }
        }
    }

    private func captureSnapshot(filename: String) {
        let config = WKSnapshotConfiguration()
        config.rect = webView.bounds
        config.snapshotWidth = NSNumber(value: Int(webView.bounds.width * 2))
        config.afterScreenUpdates = true

        webView.takeSnapshot(with: config) { image, error in
            if let error {
                fputs("Snapshot error for \(filename): \(error.localizedDescription)\n", stderr)
                self.exitCode = 1
                self.runNextJob()
                return
            }
            guard let image,
                  let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let pngData = rep.representation(using: .png, properties: [:]) else {
                fputs("Failed to encode PNG for \(filename)\n", stderr)
                self.exitCode = 1
                self.runNextJob()
                return
            }

            let outURL = self.outputDir.appendingPathComponent(filename)
            do {
                try pngData.write(to: outURL)
                print("Saved \(outURL.path)")
            } catch {
                fputs("Write error for \(outURL.path): \(error.localizedDescription)\n", stderr)
                self.exitCode = 1
            }

            self.runNextJob()
        }
    }

    var finalExitCode: Int32 { exitCode }
}

func json(_ object: Any) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [])
    return String(data: data, encoding: .utf8)!
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: swift scripts/render-ui-snapshots.swift <output-dir>\n", stderr)
    exit(2)
}

let outputDir = URL(fileURLWithPath: args[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let htmlURL = cwd.appendingPathComponent("Sources/TranslateBotUI/Resources/panel.html")
guard FileManager.default.fileExists(atPath: htmlURL.path) else {
    fputs("Could not find panel.html at \(htmlURL.path)\n", stderr)
    exit(2)
}

let sampleSource = """
1. Draft docs and search your inbox hands-free with Workspace voice features across Gmail, Google Docs, and Google Keep.
2. Communicate in real time across 63 languages in Google Meet with live translated speech and captions.
3. Summarize complex research threads into clear, structured action items with zero extra formatting work.
"""

let sampleTranslation = """
1. 使用 Workspace 语音功能免提起草文档并搜索收件箱。无需动手即可完成工作与生活事务，在 Gmail、Google Docs 和 Google Keep 中自然说话、提取关键信息并随时记录灵感。

2. 在 Google Meet 通话中实时使用 63 种语言交流，借助实时翻译语音与字幕，跨语言协作不再受限。

3. 将复杂的研究讨论自动整理为清晰、结构化的行动清单，无需手动重新排版即可直接分享给团队成员。

4. 支持系统级浅色与深色中性主题自动切换，提供高对比度主操作按钮与平滑滚动渐隐效果，让长段译文阅读始终专注克制。
"""

let resultPayload = json([
    "sourceText": sampleSource,
    "text": sampleTranslation,
    "elapsedSeconds": 1.4,
    "fromCache": false
])

let loadingPayload = json([
    "sourceText": "Draft docs and search your inbox hands-free with Workspace voice features across Gmail, Google Docs, and Google Keep.",
    "elapsedSeconds": 0.0
])

let jobs: [SnapshotJob] = [
    SnapshotJob(
        filename: "ui-light-result.png",
        script: """
        window.TranslateBotUI.setTheme('light');
        window.TranslateBotUI.setPinned(false);
        window.TranslateBotUI.setSourceExpanded(false);
        window.TranslateBotUI.setResult(\(resultPayload));
        """
    ),
    SnapshotJob(
        filename: "ui-dark-result.png",
        script: """
        window.TranslateBotUI.setTheme('dark');
        window.TranslateBotUI.setPinned(true);
        window.TranslateBotUI.setSourceExpanded(false);
        window.TranslateBotUI.setResult(\(resultPayload));
        """
    ),
    SnapshotJob(
        filename: "ui-light-expanded-copied.png",
        script: """
        window.TranslateBotUI.setTheme('light');
        window.TranslateBotUI.setPinned(false);
        window.TranslateBotUI.setResult(\(resultPayload));
        window.TranslateBotUI.setSourceExpanded(true);
        window.TranslateBotUI.setCopiedState(true);
        """
    ),
    SnapshotJob(
        filename: "ui-dark-loading.png",
        script: """
        window.TranslateBotUI.setTheme('dark');
        window.TranslateBotUI.setPinned(false);
        window.TranslateBotUI.setLoading(\(loadingPayload));
        """
    )
]

let exitStatus: Int32 = MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let renderer = SnapshotRenderer(outputDir: outputDir, htmlURL: htmlURL, jobs: jobs)
    renderer.start()
    app.run()
    return renderer.finalExitCode
}

exit(exitStatus)
