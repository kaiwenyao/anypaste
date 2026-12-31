import AppKit
import Foundation

struct DiagnosticsCheck: Codable {
    let name: String
    let ok: Bool
    let detail: String
}

struct DiagnosticsReport: Codable {
    let ok: Bool
    let version: String
    let build: String
    let axTrusted: Bool
    let checks: [DiagnosticsCheck]

    var failed: [DiagnosticsCheck] { checks.filter { !$0.ok } }
}

/// Headless verification channel: `AnyPaste --self-test` prints this report as
/// JSON so installation can be validated without any UI interaction.
enum Diagnostics {
    /// - Parameter requireAccessibility: pass `false` in headless CI, where the
    ///   runner cannot grant Accessibility. The report still records the real
    ///   trust state; only the permission check is treated as not applicable.
    static func run(requireAccessibility: Bool = true) -> DiagnosticsReport {
        var checks: [DiagnosticsCheck] = []

        func add(_ name: String, _ ok: Bool, _ detail: String) {
            checks.append(DiagnosticsCheck(name: name, ok: ok, detail: detail))
        }

        // Menu contracts: ⌘W must close the key window, ⌘Q must terminate.
        checks.append(contentsOf: shortcutChecks())

        // Keystroke planning: these cover every translation rule in the planner.
        let layout = KeyboardLayout.shared
        add("layout.active", true, "\(layout.displayName),物理布局=\(layout.hasPhysicalLayout)")

        let newlineStrokes = KeystrokePlanner.strokes(for: "a\nb", layout: layout)
        add(
            "mapping.return",
            newlineStrokes.contains { $0.keyCode == KeystrokePlanner.returnKey },
            "换行→Return(\(KeystrokePlanner.returnKey)),共 \(newlineStrokes.count) 个事件"
        )

        let tabStrokes = KeystrokePlanner.strokes(for: "a\tb", layout: layout)
        add(
            "mapping.tab",
            tabStrokes.contains { $0.keyCode == KeystrokePlanner.tabKey },
            "Tab→\(KeystrokePlanner.tabKey),共 \(tabStrokes.count) 个事件"
        )

        let asciiText = "AnyPaste 123 !@#;'[]"
        let asciiStrokes = KeystrokePlanner.strokes(for: asciiText, layout: layout)
        add(
            "mapping.ascii",
            asciiStrokes.count == asciiText.count,
            "\(asciiStrokes.count)/\(asciiText.count) 个事件,键码事件 \(asciiStrokes.filter { $0.keyCode != nil }.count) 个"
        )

        // Raw semantics: braces, carets and bangs must survive untouched.
        let rawText = "{}^+!#%~`"
        let rawStrokes = KeystrokePlanner.strokes(for: rawText, layout: layout)
        let rawRoundTrip = rawStrokes.map(\.text).joined()
        add(
            "mapping.raw",
            rawRoundTrip == rawText && rawStrokes.count == rawText.count,
            "原文=\(rawText) 还原=\(rawRoundTrip)"
        )

        let cjkText = "中文测试👍"
        let cjkStrokes = KeystrokePlanner.strokes(for: cjkText, layout: layout)
        add(
            "mapping.unicode",
            cjkStrokes.count == cjkText.count && cjkStrokes.map(\.text).joined() == cjkText,
            "\(cjkStrokes.count) 个事件,全部为 Unicode 注入=\(cjkStrokes.allSatisfy { $0.keyCode == nil })"
        )

        // Preferences round trip.
        let probeKey = "anypaste.selftest.probe"
        UserDefaults.standard.set("ok", forKey: probeKey)
        let roundTrip = UserDefaults.standard.string(forKey: probeKey) == "ok"
        UserDefaults.standard.removeObject(forKey: probeKey)
        add("prefs.roundtrip", roundTrip, "UserDefaults 读写")

        let settings = AppSettings.shared
        add("prefs.hotkey", settings.hotKey.isUsable, "当前热键=\(settings.hotKey.displayString)")

        // Tag mode: pure planning checks (never posts keystrokes).
        let normalTagText = KeystrokePlanner.strokes(for: "a,b", layout: layout)
        add(
            "tag.normalModeUnchanged",
            normalTagText.count == 3 && normalTagText.allSatisfy { $0.keyCode != KeystrokePlanner.returnKey },
            "普通模式逗号仍为普通字符,不自动追加 Return"
        )

        let defaultsOK = AppSettings.defaultTagSeparator == ","
            && AppSettings.defaultTagReturnDelayMs == 1000
            && AppSettings.clampTagReturnDelayMs(-5) == 100
            && AppSettings.clampTagReturnDelayMs(100) == 100
            && AppSettings.clampTagReturnDelayMs(1000) == 1000
            && AppSettings.clampTagReturnDelayMs(2000) == 2000
            && AppSettings.clampTagReturnDelayMs(99_999) == 10_000
        add("tag.prefDefaultsAndRange", defaultsOK, "默认分隔符=英文逗号,默认回车等待=1秒,范围=0.1–10秒")

        func itemTexts(_ steps: [TagStep]) -> [String] {
            steps.compactMap { step in
                guard case .strokes(let strokes) = step else { return nil }
                return strokes.dropLast().map(\.text).joined()
            }
        }

        let delimiterCases: [(input: String, separator: String, expected: [String])] = [
            (" a , , b , c ", ",", ["a", "b", "c"]),
            ("甲，乙，  ，丙", "，", ["甲", "乙", "丙"]),
            ("one two  three", " ", ["one", "two", "three"]),
            ("a::b:c::::d", "::", ["a", "b:c", "d"]),
        ]
        let delimitersOK = delimiterCases.allSatisfy {
            itemTexts(KeystrokePlanner.tagSteps(
                for: $0.input, separator: $0.separator, returnDelayMs: 1000, layout: layout
            )) == $0.expected
        }
        add("tag.literalDelimitersAndTrim", delimitersOK, "字面匹配:英文/中文逗号、空格、多字符;trim 并跳过空项")

        let boundarySteps = KeystrokePlanner.tagSteps(
            for: " a\nb\tc\u{8} , , 最后 ",
            separator: ",",
            returnDelayMs: 2000,
            layout: layout
        )
        let groups: [[Stroke]] = boundarySteps.compactMap { step in
            if case .strokes(let strokes) = step { return strokes }
            return nil
        }
        var waits: [Int] = []
        for step in boundarySteps {
            if case .wait(let ms) = step { waits.append(ms) }
        }
        let endsWithReturn = groups.allSatisfy {
            $0.last?.keyCode == KeystrokePlanner.returnKey && $0.last?.text == "\r"
                && $0.dropLast().allSatisfy {
                    $0.keyCode != KeystrokePlanner.returnKey
                        && $0.keyCode != KeystrokePlanner.tabKey
                        && $0.keyCode != KeystrokePlanner.deleteKey
                }
        }
        func isStrokes(_ step: TagStep) -> Bool {
            if case .strokes = step { return true }
            return false
        }
        let lastIsItem = groups.count == 2 && waits == [2000]
            && boundarySteps.last.map(isStrokes) == true
        add(
            "tag.returnAndWaitBoundaries",
            endsWithReturn && lastIsItem && itemTexts(boundarySteps) == ["a b c", "最后"],
            "每项(含末项)恰好一次真实 Return;仅项间等待(\(waits) ms);标签内换行/Tab/退格不泄漏"
        )

        let singleSteps = KeystrokePlanner.tagSteps(for: "only", separator: ",", returnDelayMs: 1000, layout: layout)
        let allEmptySteps = KeystrokePlanner.tagSteps(for: " ,  ,\t\n ", separator: ",", returnDelayMs: 1000, layout: layout)
        let emptySepSteps = KeystrokePlanner.tagSteps(for: "a,b", separator: "", returnDelayMs: 1000, layout: layout)
        let singleNoWait = singleSteps.count == 1 && singleSteps.first.map(isStrokes) == true
        add(
            "tag.emptyAndSingleItem",
            singleNoWait && allEmptySteps.isEmpty && emptySepSteps.isEmpty,
            "单项无等待;全空或空分隔符计划为空(不发键)"
        )

        // Version display contract: Settings explains both numbers, so both must
        // stay parseable and a build number must remain a positive integer.
        let parsedBuild = Int(AppInfo.build) ?? 0
        add(
            "version.parse",
            VersionNumber(AppInfo.version) != nil && parsedBuild > 0,
            "发布版本=\(AppInfo.version),构建号=\(AppInfo.build)"
        )

        // Update comparison is pure logic; the self-test never touches the network.
        let compareCaseList: [(latest: String, current: String, expected: Bool)] = [
            ("1.2.0", "1.1.0", true),
            ("1.10.0", "1.9.9", true),
            ("v1.1.0", "1.1.0", false),
            ("1.1", "1.1.0", false),
            ("1.1.9", "1.2.0", false),
        ]
        let comparesCorrectly = compareCaseList.allSatisfy {
            UpdateChecker.isNewer(latestTag: $0.latest, than: $0.current) == $0.expected
        }
        let rejectsInvalidInput = UpdateChecker.isNewer(latestTag: "not-a-version", than: AppInfo.version) == nil
        add(
            "update.versionCompare",
            comparesCorrectly && rejectsInvalidInput,
            "语义化版本比较(1.10 > 1.9、v 前缀、缺省分段、非法输入)"
        )

        // Hotkey registration. A registration failure caused by another running
        // instance is expected and reported as a passing skip.
        do {
            try HotKeyManager.shared.register(settings.hotKey)
            add("hotkey.register", true, "已注册 \(settings.hotKey.displayString)")
            HotKeyManager.shared.unregister()
            add("hotkey.unregister", HotKeyManager.shared.isRegistered == false, "已注销")
        } catch {
            let description = error.localizedDescription
            let occupied = description.contains("占用")
            add("hotkey.register", occupied, occupied ? "跳过:\(description)" : description)
            add("hotkey.unregister", true, "未注册")
        }

        let clipboardText = ClipboardService.text()
        add(
            "clipboard.read",
            true,
            "类型=\(ClipboardService.types().joined(separator: ",")),文本长度=\(clipboardText?.count ?? 0)"
        )

        let trusted = PermissionService.isAccessibilityTrusted
        if requireAccessibility {
            add("permission.accessibility", trusted, trusted ? "已授权" : "未授权(无法向其它应用输入文字)")
        } else {
            add("permission.accessibility", true, "跳过:CI 不要求辅助功能(实际=\(trusted))")
        }
        add(
            "permission.secureInput",
            true,
            PermissionService.isSecureInputEnabled ? "当前处于安全输入状态" : "正常"
        )

        add("launchAtLogin", true, LaunchAtLogin.statusDescription)

        return DiagnosticsReport(
            ok: checks.allSatisfy(\.ok),
            version: AppInfo.version,
            build: AppInfo.build,
            axTrusted: trusted,
            checks: checks
        )
    }

    private static func shortcutChecks() -> [DiagnosticsCheck] {
        let menu = NSApp.mainMenu ?? AppMenu.build()

        let closeItem = AppMenu.item(in: menu, keyEquivalent: AppMenu.closeWindowKeyEquivalent)
        let closeOK = closeItem.map {
            $0.keyEquivalent == AppMenu.closeWindowKeyEquivalent
                && $0.keyEquivalentModifierMask == .command
                && $0.action == #selector(NSWindow.performClose(_:))
                && $0.target == nil
        } ?? false
        let closeDetail = closeOK
            ? "⌘W → performClose:(nil target,关闭当前窗口)"
            : "缺少 ⌘W → performClose: 菜单项"

        let quitItem = AppMenu.item(in: menu, keyEquivalent: AppMenu.quitKeyEquivalent)
        let quitOK = quitItem.map {
            $0.keyEquivalent == AppMenu.quitKeyEquivalent
                && $0.keyEquivalentModifierMask == .command
                && $0.action == #selector(NSApplication.terminate(_:))
                && $0.target === NSApp
        } ?? false
        let quitDetail = quitOK
            ? "⌘Q → terminate:(target=NSApp)"
            : "缺少 ⌘Q → terminate: 菜单项"

        let keepsRunning = (NSApp.delegate as? AppDelegate)?
            .applicationShouldTerminateAfterLastWindowClosed(NSApp) == false

        return [
            DiagnosticsCheck(name: "menu.closeWindow", ok: closeOK, detail: closeDetail),
            DiagnosticsCheck(name: "menu.quit", ok: quitOK, detail: quitDetail),
            DiagnosticsCheck(
                name: "window.closeKeepsAppRunning",
                ok: keepsRunning,
                detail: keepsRunning ? "关闭最后一个窗口后进程继续运行" : "关闭最后一个窗口会退出应用"
            ),
        ]
    }

    static func encode(_ report: DiagnosticsReport) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":\"encode-failed\"}"
        }
        return text
    }

    static func save(_ report: DiagnosticsReport) {
        AppInfo.ensureDirectories()
        let url = AppInfo.logDirectory.appendingPathComponent("selftest-last.json")
        try? encode(report).data(using: .utf8)?.write(to: url)
    }

    static func saveEndToEnd(_ payload: [String: String], ok: Bool) {
        AppInfo.ensureDirectories()
        var merged: [String: Any] = payload
        merged["ok"] = ok
        let data = (try? JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys]))
            ?? Data("{\"ok\":false}".utf8)
        try? data.write(to: AppInfo.logDirectory.appendingPathComponent("e2e-last.json"))
    }
}
