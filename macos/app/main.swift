import AVFoundation
import AppKit
import ApplicationServices
import Foundation

// MARK: - Diagnostics

enum Log {
    private static let url: URL = {
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("DSHSelectionTranslate.log")
    }()

    static func write(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

// MARK: - Bridge to the DSH plugin

struct BridgeInfo: Decodable {
    let port: Int
    let token: String
}

struct TranslationReply: Decodable {
    let translation: String
    let targetLanguage: String?
    let model: String?
    let engine: String?
}

struct ErrorReply: Decodable {
    let error: String
}

enum BridgeError: LocalizedError {
    case missingConfig
    case invalidConfig
    case badStatus(Int, String)
    case transport(String)
    case invalidReply

    var errorDescription: String? {
        switch self {
        case .missingConfig:
            return "DSH 没有在运行，或划词翻译插件尚未启用。"
        case .invalidConfig:
            return "读不到 DSH 划词翻译的桥接配置。"
        case let .badStatus(code, message):
            return message.isEmpty ? "翻译失败（HTTP \(code)）。" : message
        case let .transport(message):
            return "连不上 DSH：\(message)"
        case .invalidReply:
            return "DSH 返回了无法解析的结果。"
        }
    }
}

final class Bridge {
    static let shared = Bridge()

    private var configURL: URL {
        let env = ProcessInfo.processInfo.environment["DSH_HOME"]
        let home = env.map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dsh")
        return home.appendingPathComponent("selection-translate").appendingPathComponent("bridge.json")
    }

    func translate(text: String, target: String, completion: @escaping (Result<TranslationReply, Error>) -> Void) {
        let info: BridgeInfo
        do {
            let data = try Data(contentsOf: configURL)
            guard let decoded = try? JSONDecoder().decode(BridgeInfo.self, from: data), decoded.port > 0 else {
                throw BridgeError.invalidConfig
            }
            info = decoded
        } catch {
            completion(.failure(BridgeError.missingConfig))
            return
        }

        guard let url = URL(string: "http://127.0.0.1:\(info.port)/translate") else {
            completion(.failure(BridgeError.invalidConfig))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "content-type")
        request.setValue(info.token, forHTTPHeaderField: "x-dsh-selection-token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text, "targetLanguage": target])

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                DispatchQueue.main.async { completion(.failure(BridgeError.transport(error.localizedDescription))) }
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let payload = data ?? Data()
            DispatchQueue.main.async {
                guard status == 200 else {
                    completion(.failure(BridgeError.badStatus(status, Self.message(from: data))))
                    return
                }
                if let reply = try? JSONDecoder().decode(TranslationReply.self, from: payload) {
                    completion(.success(reply))
                } else {
                    completion(.failure(BridgeError.invalidReply))
                }
            }
        }.resume()
    }

    /// Fetch a WAV file with DeepSeek speech for the text from the DSH plugin bridge.
    func speak(text: String, completion: @escaping (Result<Data, Error>) -> Void) {
        let info: BridgeInfo
        do {
            let data = try Data(contentsOf: configURL)
            guard let decoded = try? JSONDecoder().decode(BridgeInfo.self, from: data), decoded.port > 0 else {
                throw BridgeError.invalidConfig
            }
            info = decoded
        } catch {
            completion(.failure(BridgeError.missingConfig))
            return
        }

        guard let url = URL(string: "http://127.0.0.1:\(info.port)/speak") else {
            completion(.failure(BridgeError.invalidConfig))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "content-type")
        request.setValue(info.token, forHTTPHeaderField: "x-dsh-selection-token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text])

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                DispatchQueue.main.async { completion(.failure(BridgeError.transport(error.localizedDescription))) }
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let payload = data ?? Data()
            DispatchQueue.main.async {
                guard status == 200 else {
                    completion(.failure(BridgeError.badStatus(status, Self.message(from: data))))
                    return
                }
                if payload.isEmpty {
                    completion(.failure(BridgeError.invalidReply))
                } else {
                    completion(.success(payload))
                }
            }
        }.resume()
    }

    private static func message(from data: Data?) -> String {
        let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reply = try? JSONDecoder().decode(ErrorReply.self, from: Data(trimmed.utf8)) {
            return reply.error
        }
        return trimmed
    }
}

// MARK: - Read aloud

enum SpeechEngine: String {
    case deepseek
    case system
}

final class SpeechController: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var activeUtterance: AVSpeechUtterance?
    private var generation = 0
    private var active = false

    var onActiveChanged: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isActive: Bool { active }

    func speak(text: String, engine: SpeechEngine) {
        stop()
        generation += 1
        let current = generation
        active = true
        Log.write("speech start engine=\(engine.rawValue) chars=\(text.count)")
        onActiveChanged?(true)

        switch engine {
        case .deepseek:
            Bridge.shared.speak(text: text) { [weak self] result in
                guard let self = self, current == self.generation else { return }
                switch result {
                case let .success(data):
                    do {
                        let player = try AVAudioPlayer(data: data)
                        player.delegate = self
                        player.prepareToPlay()
                        self.player = player
                        if !player.play() {
                            self.fail("DeepSeek 返回的音频无法播放。", current: current)
                        }
                    } catch {
                        self.fail("无法播放 DeepSeek 语音：\(error.localizedDescription)", current: current)
                    }
                case let .failure(error):
                    self.fail(error.localizedDescription, current: current)
                }
            }
        case .system:
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: Self.language(for: text))
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            activeUtterance = utterance
            synthesizer.speak(utterance)
        }
    }

    func stop() {
        generation += 1
        resetPlayback()
        if active {
            active = false
            onActiveChanged?(false)
        }
    }

    private func resetPlayback() {
        activeUtterance = nil
        if let player = player {
            self.player = nil
            player.stop()
        }
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    private func fail(_ message: String, current: Int) {
        guard current == generation else { return }
        Log.write("speech failed: \(message)")
        generation += 1
        resetPlayback()
        if active {
            active = false
            onActiveChanged?(false)
        }
        onFailure?(message)
    }

    private func complete() {
        guard active else { return }
        Log.write("speech done")
        player = nil
        activeUtterance = nil
        active = false
        onActiveChanged?(false)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.player === player else { return }
            if flag {
                self.player = nil
                self.complete()
            } else {
                self.fail("语音播放失败。", current: self.generation)
            }
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.player === player else { return }
            self.fail(error?.localizedDescription ?? "音频解码失败。", current: self.generation)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.complete()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        // stop() has already reset the state for a cancellation we requested.
    }

    static func language(for text: String) -> String {
        var kana = false
        var hangul = false
        var han = false
        var cyrillic = false
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value >= 0x3040 && value <= 0x30FF {
                kana = true
            } else if value >= 0xAC00 && value <= 0xD7AF {
                hangul = true
            } else if value >= 0x3400 && value <= 0x9FFF {
                han = true
            } else if value >= 0x0400 && value <= 0x04FF {
                cyrillic = true
            }
        }
        if kana { return "ja-JP" }
        if hangul { return "ko-KR" }
        if han { return "zh-CN" }
        if cyrillic { return "ru-RU" }
        return "en-US"
    }
}

// MARK: - Accessibility selection probe

final class SelectionProbe {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private static let system = AXUIElementCreateSystemWide()

    private static func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }

    private static func role(of element: AXUIElement) -> String {
        (attribute(element, kAXRoleAttribute as CFString) as? String) ?? "?"
    }

    private static func selectedText(of element: AXUIElement) -> String? {
        guard let raw = attribute(element, kAXSelectedTextAttribute as CFString) as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : raw
    }

    private static func selectionBounds(of element: AXUIElement) -> CGRect? {
        guard let rangeValue = attribute(element, kAXSelectedTextRangeAttribute as CFString),
              CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range) else { return nil }
        guard let axRange = AXValueCreate(.cfRange, &range) else { return nil }
        var boundsValue: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            axRange,
            &boundsValue
        ) == .success, let bounds = boundsValue, CFGetTypeID(bounds) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(bounds as! AXValue, .cgRect, &rect), rect.width > 0, rect.height > 0 else { return nil }
        return rect
    }

    private static func parent(of element: AXUIElement) -> AXUIElement? {
        guard let raw = attribute(element, kAXParentAttribute as CFString),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private static func element(at point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success else {
            return nil
        }
        return element
    }

    private static func focusedElement(of pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        guard let raw = attribute(application, kAXFocusedUIElementAttribute as CFString),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    /// Read the current selection of the frontmost app.
    /// - Parameter mouse: Cocoa screen point of the gesture (bottom-left origin).
    /// - Returns: selected text plus the Cocoa rect of the selection when known.
    static func currentSelection(mouse: CGPoint) -> (text: String, anchor: CGRect?, diagnostic: String)? {
        var candidates: [AXUIElement] = []
        var diagnostics: [String] = []

        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            if let focused = focusedElement(of: front.processIdentifier) {
                candidates.append(focused)
                diagnostics.append("app=\(front.localizedName ?? "?")/focused=\(role(of: focused))")
            }
        }

        if let focusedRaw = attribute(system, kAXFocusedUIElementAttribute as CFString),
           CFGetTypeID(focusedRaw) == AXUIElementGetTypeID() {
            candidates.append(focusedRaw as! AXUIElement)
        }

        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        let axPoint = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
        if let hit = element(at: axPoint) {
            diagnostics.append("point=\(role(of: hit))")
            candidates.append(hit)
            var cursor: AXUIElement? = hit
            for _ in 0..<8 {
                guard let element = cursor else { break }
                candidates.append(element)
                cursor = parent(of: element)
            }
        } else {
            diagnostics.append("point=nil")
        }

        var seen = Set<CFHashCode>()
        for element in candidates {
            let hash = CFHash(element)
            if seen.contains(hash) { continue }
            seen.insert(hash)
            guard let text = selectedText(of: element) else { continue }
            let anchor = selectionBounds(of: element).map { cocoaRect(fromAX: $0) }
            return (text, anchor, diagnostics.joined(separator: " "))
        }
        return nil
    }

    private static func cocoaRect(fromAX rect: CGRect) -> CGRect {
        let primary = NSScreen.screens.first?.frame ?? .zero
        return CGRect(x: rect.minX, y: primary.maxY - rect.maxY, width: rect.width, height: rect.height)
    }
}

// MARK: - Clipboard fallback capture

enum ClipboardSelection {
    /// Copy the current selection with Cmd+C, read it, and put the previous clipboard text back.
    /// Used only after a drag or double-click gesture, and only when Accessibility exposes no selection.
    static func capture() -> String? {
        let pasteboard = NSPasteboard.general
        let before = pasteboard.changeCount
        let previous = pasteboard.string(forType: .string)
        postCopy()
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline {
            if pasteboard.changeCount != before {
                let copied = pasteboard.string(forType: .string)
                if let copied = copied, !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let previous = previous {
                        pasteboard.clearContents()
                        pasteboard.setString(previous, forType: .string)
                    }
                    return copied
                }
                return nil
            }
            usleep(25000)
        }
        return nil
    }

    private static func postCopy() {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0x08, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0x08, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - Floating translate button

final class TranslateButton: NSView {
    var onClick: (() -> Void)?
    private var highlighted = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: bounds, xRadius: 11, yRadius: 11)
        (highlighted ? NSColor.systemBlue.blended(withFraction: 0.2, of: .white) ?? .systemBlue : NSColor.systemBlue).setFill()
        path.fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        let text = "译" as NSString
        let height = text.size(withAttributes: attributes).height
        text.draw(in: NSRect(x: 0, y: (self.bounds.height - height) / 2, width: self.bounds.width, height: height), withAttributes: attributes)
    }

    override func mouseDown(with event: NSEvent) {
        highlighted = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        highlighted = false
        needsDisplay = true
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }
}

final class FloatingButton: NSPanel {
    private let button = TranslateButton(frame: NSRect(x: 0, y: 0, width: 34, height: 34))

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 34, height: 34), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        collectionBehavior = [.fullScreenAuxiliary, .transient]
        contentView = button
        button.onClick = { [weak self] in
            self?.orderOut(nil)
            (NSApp.delegate as? AppDelegate)?.translateCurrentSelection()
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(near anchor: CGRect) {
        let origin = CGPoint(x: anchor.maxX + 6, y: anchor.midY - 17)
        let visible = NSScreen.screens.first { $0.frame.intersects(CGRect(origin: origin, size: CGSize(width: 34, height: 34))) }
        var point = origin
        if let screen = visible {
            point.x = min(max(point.x, screen.visibleFrame.minX + 4), screen.visibleFrame.maxX - 38)
            point.y = min(max(point.y, screen.visibleFrame.minY + 4), screen.visibleFrame.maxY - 38)
        }
        setFrameOrigin(point)
        orderFrontRegardless()
    }
}

// MARK: - Translation window

final class TranslationPanel: NSPanel {
    private let resultView = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let modeControl = NSSegmentedControl(labels: ["划词即译", "点击图标"], trackingMode: .selectOne, target: nil, action: nil)
    private let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let enginePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let speakButton = NSButton(title: "朗读", target: nil, action: nil)
    private let speech = SpeechController()
    private var currentText = ""
    private var lastTargetLanguage: String?
    private var statusBeforeSpeech: String?
    private var requestID = 0

    static let languages: [(String, String)] = [
        ("自动", "auto"),
        ("简体中文", "zh-Hans"),
        ("English", "en"),
        ("日本語", "ja"),
        ("한국어", "ko")
    ]

    private static let defaultWidth: CGFloat = 420

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: TranslationPanel.defaultWidth, height: 170), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        title = "DSH 翻译"
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        collectionBehavior = [.fullScreenAuxiliary]
        minSize = NSSize(width: 360, height: 160)
        buildContent()

        speech.onActiveChanged = { [weak self] active in
            guard let self = self else { return }
            self.speakButton.title = active ? "停止" : "朗读"
            if !active, let previous = self.statusBeforeSpeech {
                self.statusLabel.stringValue = previous
                self.statusBeforeSpeech = nil
            }
        }
        speech.onFailure = { [weak self] message in
            guard let self = self else { return }
            self.statusBeforeSpeech = nil
            self.speakButton.title = "朗读"
            self.statusLabel.stringValue = "朗读失败：\(message)"
        }
    }

    private func buildContent() {
        let content = NSView()

        modeControl.selectedSegment = Preferences.mode == .automatic ? 0 : 1
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.translatesAutoresizingMaskIntoConstraints = false

        languagePopup.addItems(withTitles: TranslationPanel.languages.map { $0.0 })
        let savedLanguage = UserDefaults.standard.string(forKey: "targetLanguage")
        if let savedLanguage = savedLanguage, let index = TranslationPanel.languages.firstIndex(where: { $0.1 == savedLanguage }) {
            languagePopup.selectItem(at: index)
        } else {
            languagePopup.selectItem(withTitle: "自动")
        }
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged)
        languagePopup.translatesAutoresizingMaskIntoConstraints = false

        let engineLabel = NSTextField(labelWithString: "朗读语音")
        engineLabel.font = NSFont.systemFont(ofSize: 11)
        engineLabel.textColor = .secondaryLabelColor
        engineLabel.translatesAutoresizingMaskIntoConstraints = false

        enginePopup.addItems(withTitles: ["DeepSeek 语音", "系统语音"])
        enginePopup.selectItem(at: Preferences.speechEngine == .system ? 1 : 0)
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)
        enginePopup.toolTip = "选择朗读语音的来源"
        enginePopup.translatesAutoresizingMaskIntoConstraints = false

        speakButton.target = self
        speakButton.action = #selector(toggleSpeech)
        speakButton.bezelStyle = .rounded
        speakButton.toolTip = "朗读英文内容（在译文中选中文字时朗读选区）"
        speakButton.translatesAutoresizingMaskIntoConstraints = false

        let copyButton = NSButton(title: "复制", target: self, action: #selector(copyTranslation))
        copyButton.bezelStyle = .rounded
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        resultView.isEditable = false
        resultView.isSelectable = true
        resultView.drawsBackground = false
        resultView.textContainerInset = NSSize(width: 6, height: 6)
        resultView.font = NSFont.systemFont(ofSize: 14)
        resultView.autoresizingMask = [.width]
        resultView.frame = NSRect(x: 0, y: 0, width: TranslationPanel.defaultWidth - 28, height: 80)

        let scrollView = NSScrollView()
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = resultView

        for view in [modeControl, languagePopup, engineLabel, enginePopup, speakButton, copyButton, statusLabel, scrollView] {
            content.addSubview(view)
        }

        NSLayoutConstraint.activate([
            modeControl.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            modeControl.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),

            copyButton.centerYAnchor.constraint(equalTo: modeControl.centerYAnchor),
            copyButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            languagePopup.centerYAnchor.constraint(equalTo: modeControl.centerYAnchor),
            languagePopup.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -8),
            languagePopup.widthAnchor.constraint(equalToConstant: 104),

            engineLabel.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 12),
            engineLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),

            enginePopup.centerYAnchor.constraint(equalTo: engineLabel.centerYAnchor),
            enginePopup.leadingAnchor.constraint(equalTo: engineLabel.trailingAnchor, constant: 8),
            enginePopup.widthAnchor.constraint(equalToConstant: 150),

            speakButton.centerYAnchor.constraint(equalTo: engineLabel.centerYAnchor),
            speakButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: engineLabel.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            scrollView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -6),

            statusLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            statusLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            statusLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8)
        ])

        contentView = content
    }

    var targetLanguage: String {
        let index = languagePopup.indexOfSelectedItem
        return (0..<TranslationPanel.languages.count).contains(index) ? TranslationPanel.languages[index].1 : "auto"
    }

    @objc private func modeChanged() {
        Preferences.mode = modeControl.selectedSegment == 0 ? .automatic : .click
    }

    @objc private func languageChanged() {
        UserDefaults.standard.set(targetLanguage, forKey: "targetLanguage")
        guard !currentText.isEmpty else { return }
        startTranslation(currentText)
    }

    @objc private func engineChanged() {
        let engine: SpeechEngine = enginePopup.indexOfSelectedItem == 1 ? .system : .deepseek
        UserDefaults.standard.set(engine.rawValue, forKey: "speechEngine")
        if speech.isActive { speech.stop() }
    }

    @objc private func copyTranslation() {
        let text = resultView.string
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusLabel.stringValue = "译文已复制到剪贴板"
    }

    private var selectedEngine: SpeechEngine {
        enginePopup.indexOfSelectedItem == 1 ? .system : .deepseek
    }

    @objc private func toggleSpeech() {
        if speech.isActive {
            speech.stop()
            return
        }
        guard let text = readingText(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusBeforeSpeech = nil
            statusLabel.stringValue = "没有可朗读的英文。"
            return
        }
        if selectedEngine == .deepseek && text.count > 5000 {
            statusBeforeSpeech = nil
            statusLabel.stringValue = "一次最多朗读 5000 个字符。"
            return
        }
        statusBeforeSpeech = statusLabel.stringValue
        speakButton.title = "停止"
        statusLabel.stringValue = selectedEngine == .deepseek ? "正在获取 DeepSeek 语音…" : "正在使用系统语音朗读…"
        speech.speak(text: text, engine: selectedEngine)
    }

    /// Prefer an explicit selection in the result, then an English translation,
    /// then an English source. Other source languages fall back to the translation.
    private func readingText() -> String? {
        if resultView.selectedRange().length > 0 {
            let selected = (resultView.string as NSString).substring(with: resultView.selectedRange())
            if !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return selected }
        }
        let translation = resultView.string
        let hasTranslation = !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if lastTargetLanguage == "en", hasTranslation {
            return translation
        }
        if looksEnglish(currentText) { return currentText }
        if hasTranslation { return translation }
        return nil
    }

    private func looksEnglish(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var latin = 0
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if (value >= 0x3040 && value <= 0x30FF) ||
                (value >= 0x3400 && value <= 0x4DBF) ||
                (value >= 0x4E00 && value <= 0x9FFF) ||
                (value >= 0xAC00 && value <= 0xD7AF) {
                return false
            }
            if (value >= 65 && value <= 90) || (value >= 97 && value <= 122) {
                latin += 1
            }
        }
        return latin >= 2
    }

    func demoSpeak(engine: String) {
        enginePopup.selectItem(at: engine == "system" ? 1 : 0)
        toggleSpeech()
    }

    func present(text: String, avoiding selection: CGRect) {
        currentText = text
        resultView.string = ""
        statusLabel.stringValue = "正在翻译…"
        modeControl.selectedSegment = Preferences.mode == .automatic ? 0 : 1
        startTranslation(text)
        fitToText("正在翻译…")
        position(avoiding: selection)
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        Log.write("present chars=\(text.count) window=\(windowNumber)")
    }

    private func startTranslation(_ text: String) {
        requestID += 1
        let current = requestID
        speech.stop()
        lastTargetLanguage = nil
        statusLabel.stringValue = "正在翻译…"
        resultView.string = ""
        let target = targetLanguage
        Bridge.shared.translate(text: text, target: target) { [weak self] result in
            guard let self = self, current == self.requestID else { return }
            switch result {
            case let .success(reply):
                self.resultView.string = reply.translation
                self.lastTargetLanguage = reply.targetLanguage ?? target
                let engine = reply.engine ?? "deepseek"
                let model = reply.model.map { " · \($0)" } ?? ""
                let direction = reply.targetLanguage.map { " → \($0)" } ?? ""
                self.statusLabel.stringValue = "\(engine)\(model)\(direction)"
                self.fitToText(reply.translation)
            case let .failure(error):
                self.resultView.string = ""
                self.statusLabel.stringValue = error.localizedDescription
                self.fitToText(error.localizedDescription)
            }
        }
    }

    override func close() {
        speech.stop()
        super.close()
    }

    /// Resize the window to the translation so short results get a small window.
    private func fitToText(_ text: String) {
        guard let content = contentView else { return }
        let textWidth = max(200, content.bounds.width - 44)
        let bounds = (text as NSString).boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 14)]
        )
        let chrome: CGFloat = 136
        let desired = min(max(bounds.height + chrome, 150), 620)
        let top = frame.maxY
        setContentSize(NSSize(width: frame.width, height: desired))
        var adjusted = frame
        adjusted.origin.y = top - adjusted.height
        setFrame(adjusted, display: true)
    }

    /// Place the window outside the selection: below it when there is room, otherwise above it.
    private func position(avoiding selection: CGRect) {
        let size = frame.size
        let screen = NSScreen.screens.first { $0.frame.intersects(selection) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let gap: CGFloat = 12

        var origin = CGPoint(x: selection.minX, y: selection.minY - size.height - gap)
        if origin.y < visible.minY + 8 {
            origin.y = selection.maxY + gap
        }
        origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
        origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 8)
        setFrameOrigin(origin)
    }
}

// MARK: - Preferences

enum TranslateMode: String {
    case automatic
    case click
}

enum Preferences {
    private static let key = "translateMode"
    static var mode: TranslateMode {
        get { TranslateMode(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .click }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    static var speechEngine: SpeechEngine {
        get {
            SpeechEngine(rawValue: UserDefaults.standard.string(forKey: "speechEngine") ?? "") ?? .deepseek
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "speechEngine") }
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var modeItem: NSMenuItem?
    private var monitor: Any?
    private let floating = FloatingButton()
    private let panel = TranslationPanel()
    private var mouseDown: (point: CGPoint, at: Date)?
    private var lastSelection = ""
    private var lastSelectionAt = Date.distantPast
    private var pendingWork: DispatchWorkItem?
    private var trustTimer: Timer?
    private var lastTrust: Bool?
    private var latestAnchor: CGRect?
    private var latestText: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        lastTrust = SelectionProbe.isTrusted
        Log.write("launch pid=\(ProcessInfo.processInfo.processIdentifier) trusted=\(SelectionProbe.isTrusted)")

        if !SelectionProbe.isTrusted {
            SelectionProbe.requestTrust()
        }

        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            guard let self = self else { return }
            let point = NSEvent.mouseLocation
            self.mouseDown = (point, Date())
            if self.panel.isVisible, !self.panel.frame.contains(point) {
                self.panel.orderOut(nil)
            }
        }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            self?.handleMouseUp(event)
        }

        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            let trusted = SelectionProbe.isTrusted
            if self?.lastTrust != trusted {
                self?.lastTrust = trusted
                Log.write("trust=\(trusted)")
            }
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "译"
        item.button?.toolTip = "DSH 划词翻译"

        let menu = NSMenu()
        let mode = NSMenuItem(title: "划词即译", action: #selector(toggleMode), keyEquivalent: "")
        mode.target = self
        mode.state = Preferences.mode == .automatic ? .on : .off
        menu.addItem(mode)
        modeItem = mode

        let trust = NSMenuItem(title: "检查辅助功能权限…", action: #selector(checkTrust), keyEquivalent: "")
        trust.target = self
        menu.addItem(trust)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    private func handleMouseUp(_ event: NSEvent) {
        guard SelectionProbe.isTrusted else {
            Log.write("mouseup ignored: untrusted")
            return
        }
        let clickPoint = NSEvent.mouseLocation
        if floating.isVisible, !floating.frame.insetBy(dx: -8, dy: -8).contains(clickPoint) {
            floating.orderOut(nil)
        }

        let down = mouseDown
        mouseDown = nil
        let isDouble = event.clickCount >= 2
        let isDrag = down.map { hypot(clickPoint.x - $0.point.x, clickPoint.y - $0.point.y) > 4 } ?? false
        guard isDouble || isDrag else { return }

        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let mouse = clickPoint
            var selection = SelectionProbe.currentSelection(mouse: mouse)
            if selection == nil {
                for _ in 0..<2 {
                    usleep(130_000)
                    if let retry = SelectionProbe.currentSelection(mouse: mouse) {
                        selection = retry
                        break
                    }
                }
            }
            if selection == nil, let copied = ClipboardSelection.capture() {
                selection = (copied, nil, "clipboard")
            }
            guard let selection = selection else {
                Log.write("mouseup: no selection double=\(isDouble) drag=\(isDrag)")
                return
            }
            let text = selection.text
            guard text.count >= 2 else { return }
            if text == self.lastSelection, Date().timeIntervalSince(self.lastSelectionAt) < 1.5 { return }
            self.lastSelection = text
            self.lastSelectionAt = Date()
            Log.write("selection chars=\(text.count) anchor=\(selection.anchor.map { NSStringFromRect($0) } ?? "mouse") mode=\(Preferences.mode.rawValue) \(selection.diagnostic)")
            self.latestText = text
            let anchor = selection.anchor ?? CGRect(origin: mouse, size: .zero)
            self.latestAnchor = anchor
            if Preferences.mode == .automatic {
                self.floating.orderOut(nil)
                self.panel.present(text: text, avoiding: anchor)
            } else {
                self.floating.show(near: anchor)
            }
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func translateCurrentSelection() {
        floating.orderOut(nil)
        guard let text = latestText else { return }
        panel.present(text: text, avoiding: latestAnchor ?? CGRect(origin: NSEvent.mouseLocation, size: .zero))
    }

    func demoTranslate(_ text: String) {
        latestText = text
        panel.present(text: text, avoiding: CGRect(origin: NSEvent.mouseLocation, size: .zero))
    }

    func demoSpeak(engine: String) {
        panel.demoSpeak(engine: engine)
    }

    @objc private func toggleMode() {
        Preferences.mode = Preferences.mode == .automatic ? .click : .automatic
        modeItem?.state = Preferences.mode == .automatic ? .on : .off
        if Preferences.mode == .click {
            floating.orderOut(nil)
        }
    }

    @objc private func checkTrust() {
        if SelectionProbe.isTrusted {
            let alert = NSAlert()
            alert.messageText = "辅助功能权限已开启"
            alert.informativeText = "选中文字后会出现「译」按钮。"
            alert.runModal()
        } else {
            SelectionProbe.requestTrust()
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

if CommandLine.arguments.contains("--check-trust") {
    print(AXIsProcessTrusted() ? "trusted" : "untrusted")
    exit(0)
}

let app = NSApplication.shared

if let index = CommandLine.arguments.firstIndex(of: "--demo"), index + 1 < CommandLine.arguments.count {
    let text = CommandLine.arguments[index + 1]
    let demo = AppDelegate()
    app.delegate = demo
    app.setActivationPolicy(.accessory)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
        demo.demoTranslate(text)
    }
    if let speakIndex = CommandLine.arguments.firstIndex(of: "--demo-speak") {
        let engine = speakIndex + 1 < CommandLine.arguments.count ? CommandLine.arguments[speakIndex + 1] : "deepseek"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            demo.demoSpeak(engine: engine)
        }
    }
    app.run()
}

let delegate = AppDelegate()
app.delegate = delegate
app.run()
