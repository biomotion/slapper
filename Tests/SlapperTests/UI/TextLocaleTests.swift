// TextLocaleTests.swift — (B-ui) Every Chinese string in Sources/Slapper/UI is Traditional
// Chinese with Taiwan usage (no simplified characters, no mainland terms), and no SwiftUI macro is used.
import Foundation
import Testing

@Suite("B-ui text is Traditional Chinese (Taiwan)")
struct TextLocaleTests {
    static let uiRoot = TestPaths.repoRoot.appendingPathComponent("Sources/Slapper/UI")

    static func swiftFiles() -> [URL] {
        let e = FileManager.default.enumerator(at: uiRoot, includingPropertiesForKeys: nil)
        return (e?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
    }

    static let simplified: Set<Character> = Set("这个们设时间电开关声应发动页选择显录络网备连样认读写转换键盘闭头线机单项钮内语铃级仅态录")
    static let mainlandTerms = ["默認", "屏幕", "視頻", "軟件", "菜單", "設置", "信息", "文件夾", "鼠標", "硬盤", "U盤", "優盤", "手柄",
                                "打印機", "攝像頭", "網絡", "端口", "串口", "設備", "支持", "激活", "登錄", "保存", "數據", "內存",
                                "插件", "程序", "質量", "反饋", "鏈接", "運行", "窗口", "賬號", "適配器", "充電寶", "U 盤"]

    @Test("no simplified characters or mainland terms in UI strings")
    func traditional() throws {
        let files = Self.swiftFiles()
        #expect(files.count >= 18)
        var problems: [String] = []
        var cjkLines = 0
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                guard line.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) else { continue }
                cjkLines += 1
                if let c = line.first(where: { Self.simplified.contains($0) }) {
                    problems.append("\(url.lastPathComponent):\(n + 1) simplified '\(c)': \(line)")
                }
                for term in Self.mainlandTerms where line.contains(term) {
                    problems.append("\(url.lastPathComponent):\(n + 1) mainland term '\(term)': \(line)")
                }
            }
        }
        #expect(cjkLines > 300)
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    }

    @Test("no @State / @Entry / #Preview macros (CLT has no SwiftUI macro plugin)")
    func noMacros() throws {
        for url in Self.swiftFiles() {
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                #expect(!line.contains("@State ") && !line.contains("@State(") && !line.contains("@Entry") && !line.contains("#Preview"),
                        "\(url.lastPathComponent): \(line)")
            }
        }
    }
}
