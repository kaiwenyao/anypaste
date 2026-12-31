import AppKit
import ApplicationServices
import Carbon

/// Posts synthetic keystrokes that replay clipboard text into the focused app.
final class KeystrokeTyper {
    static let shared = KeystrokeTyper()

    enum TypingError: LocalizedError {
        case notTrusted
        case secureInput
        case cancelled
        case busy

        var errorDescription: String? {
            switch self {
            case .notTrusted:
                return "需要「辅助功能」权限才能向其它应用输入文字"
            case .secureInput:
                return "当前应用处于安全输入状态(例如密码框),系统会忽略模拟按键"
            case .cancelled:
                return "已停止输入"
            case .busy:
                return "正在输入中"
            }
        }
    }

    private let queue = DispatchQueue(label: "com.anypaste.keystroke", qos: .userInitiated)
    private let stateLock = NSLock()
    private var running = false
    private var cancelRequested = false
    private var globalEscapeMonitor: Any?
    private var localEscapeMonitor: Any?

    private enum Mode {
        case text(String)
        case tags(text: String, separator: String, returnDelayMs: Int)
    }

    private init() {}

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    /// Starts a typing session. Returns false when another session is active.
    @discardableResult
    func start(
        text: String,
        delayMs: Int,
        layout: KeyboardLayout = .shared,
        progress: ((Int, Int) -> Void)? = nil,
        completion: @escaping (Result<Int, Error>) -> Void
    ) -> Bool {
        start(
            mode: .text(text),
            delayMs: delayMs,
            layout: layout,
            progress: progress,
            completion: completion
        )
    }

    /// Tag mode: types each non-empty item followed by a real Return, pausing
    /// only between items. Runs on the same serial queue and escape monitors.
    @discardableResult
    func startTags(
        text: String,
        separator: String,
        returnDelayMs: Int,
        delayMs: Int,
        layout: KeyboardLayout = .shared,
        progress: ((Int, Int) -> Void)? = nil,
        completion: @escaping (Result<Int, Error>) -> Void
    ) -> Bool {
        start(
            mode: .tags(text: text, separator: separator, returnDelayMs: returnDelayMs),
            delayMs: delayMs,
            layout: layout,
            progress: progress,
            completion: completion
        )
    }

    private func start(
        mode: Mode,
        delayMs: Int,
        layout: KeyboardLayout,
        progress: ((Int, Int) -> Void)?,
        completion: @escaping (Result<Int, Error>) -> Void
    ) -> Bool {
        stateLock.lock()
        if running {
            stateLock.unlock()
            completion(.failure(TypingError.busy))
            return false
        }
        running = true
        cancelRequested = false
        stateLock.unlock()

        installEscapeMonitors()

        queue.async { [weak self] in
            guard let self else { return }
            let result = self.perform(mode: mode, delayMs: delayMs, layout: layout, progress: progress)
            self.stateLock.lock()
            self.running = false
            self.cancelRequested = false
            self.stateLock.unlock()
            self.removeEscapeMonitors()
            DispatchQueue.main.async { completion(result) }
        }
        return true
    }

    func cancel() {
        stateLock.lock()
        cancelRequested = true
        stateLock.unlock()
    }

    // MARK: - Private

    /// Escape aborts a run. A key event monitor catches both real and injected
    /// key presses; the hardware key-state poll below stays as a safety net for
    /// the case where the monitor could not be installed.
    private func installEscapeMonitors() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.globalEscapeMonitor == nil {
                self.globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                    if event.keyCode == 53 { self?.cancel() }
                }
            }
            if self.localEscapeMonitor == nil {
                self.localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                    guard event.keyCode == 53 else { return event }
                    self?.cancel()
                    return nil
                }
            }
        }
    }

    private func removeEscapeMonitors() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let monitor = self.globalEscapeMonitor {
                NSEvent.removeMonitor(monitor)
                self.globalEscapeMonitor = nil
            }
            if let monitor = self.localEscapeMonitor {
                NSEvent.removeMonitor(monitor)
                self.localEscapeMonitor = nil
            }
        }
    }

    private func isCancelRequested() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelRequested
    }

    private func perform(
        mode: Mode,
        delayMs: Int,
        layout: KeyboardLayout,
        progress: ((Int, Int) -> Void)?
    ) -> Result<Int, Error> {
        guard AXIsProcessTrusted() else { return .failure(TypingError.notTrusted) }
        guard !IsSecureEventInputEnabled() else { return .failure(TypingError.secureInput) }

        switch mode {
        case .text(let text):
            let strokes = KeystrokePlanner.strokes(for: text, layout: layout)
            return perform(strokes: strokes, delayMs: delayMs, progress: progress)
        case .tags(let text, let separator, let returnDelayMs):
            let tagSteps = KeystrokePlanner.tagSteps(
                for: text,
                separator: separator,
                returnDelayMs: returnDelayMs,
                layout: layout
            )
            return perform(tagSteps: tagSteps, delayMs: delayMs, progress: progress)
        }
    }

    private func perform(
        strokes: [Stroke],
        delayMs: Int,
        progress: ((Int, Int) -> Void)?
    ) -> Result<Int, Error> {
        guard !strokes.isEmpty else { return .success(0) }
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return .failure(TypingError.notTrusted)
        }

        // Wait out a held Escape so a leftover key press cannot abort instantly.
        var waited = 0
        while escapeIsDown() && waited < 40 {
            usleep(25_000)
            waited += 1
        }

        let delayMicroseconds = useconds_t(max(0, min(delayMs, 200)) * 1000)
        var sent = 0

        for stroke in strokes {
            if isCancelRequested() || escapeIsDown() { return .failure(TypingError.cancelled) }

            post(stroke: stroke, source: source)
            sent += 1

            if let progress, sent % 8 == 0 || sent == strokes.count {
                DispatchQueue.main.async { progress(sent, strokes.count) }
            }
            if delayMicroseconds > 0 && sent < strokes.count {
                usleep(delayMicroseconds)
            }
        }

        if let progress {
            DispatchQueue.main.async { progress(strokes.count, strokes.count) }
        }
        return .success(sent)
    }

    private func perform(
        tagSteps: [TagStep],
        delayMs: Int,
        progress: ((Int, Int) -> Void)?
    ) -> Result<Int, Error> {
        let total = tagSteps.reduce(0) { sum, step in
            if case .strokes(let strokes) = step { return sum + strokes.count }
            return sum
        }
        guard total > 0 else { return .success(0) }
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return .failure(TypingError.notTrusted)
        }

        var waited = 0
        while escapeIsDown() && waited < 40 {
            if isCancelRequested() { return .failure(TypingError.cancelled) }
            usleep(25_000)
            waited += 1
        }

        let delayMicroseconds = useconds_t(max(0, min(delayMs, 200)) * 1000)
        var sent = 0

        for step in tagSteps {
            switch step {
            case .strokes(let strokes):
                for (index, stroke) in strokes.enumerated() {
                    if isCancelRequested() || escapeIsDown() { return .failure(TypingError.cancelled) }
                    post(stroke: stroke, source: source)
                    sent += 1
                    let isItemEnd = index == strokes.count - 1
                    if let progress, sent % 8 == 0 || isItemEnd {
                        DispatchQueue.main.async { progress(sent, total) }
                    }
                    // Per-character delay stays inside a tag; the configured
                    // return wait and final tag get no extra delay afterwards.
                    if delayMicroseconds > 0 && !isItemEnd {
                        usleep(delayMicroseconds)
                    }
                }
            case .wait(let milliseconds):
                guard waitCancellably(milliseconds: milliseconds) else {
                    return .failure(TypingError.cancelled)
                }
            }
        }

        return .success(sent)
    }

    /// Sleeps on the worker queue in short slices so Esc or menu Stop takes
    /// effect promptly without blocking the main thread.
    private func waitCancellably(milliseconds: Int) -> Bool {
        let deadline = Date().addingTimeInterval(TimeInterval(max(0, milliseconds)) / 1000)
        while true {
            if isCancelRequested() || escapeIsDown() { return false }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return true }
            usleep(useconds_t(min(remaining, 0.04) * 1_000_000))
        }
    }

    private func post(stroke: Stroke, source: CGEventSource) {
        let virtualKey = stroke.keyCode ?? 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false)
        else { return }

        down.flags = stroke.flags
        up.flags = stroke.flags

        if stroke.text.isEmpty {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return
        }

        // CGEvent carries at most 20 UTF-16 units per keyboard event.
        let units = Array(stroke.text.utf16)
        var offset = 0
        while offset < units.count {
            let end = min(offset + 20, units.count)
            let chunk = Array(units[offset..<end])
            chunk.withUnsafeBufferPointer { buffer in
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buffer.baseAddress)
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buffer.baseAddress)
            }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            offset = end
        }
    }

    private func escapeIsDown() -> Bool {
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(53))
    }
}
