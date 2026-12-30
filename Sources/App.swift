import AppKit
import AVFoundation
import CryptoKit

// MARK: - 共通

let minSpeed = 0.25
let maxSpeed = 4.0

func speedText(_ s: Double) -> String { String(format: "%g×", (s * 100).rounded() / 100) }

func timeText(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "0:00" }
    let s = Int(t)
    return s >= 3600
        ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        : String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - チャプターの保存

struct Chapter: Codable, Equatable {
    var id = UUID()
    var time: Double
    var title: String      // 空なら「チャプター 番号」と表示する
}

/// 動画の中身から作った目印で保存するので、ファイル名や場所を変えても引き継がれる
struct ChapterStore {
    let file: URL

    init(video: URL) {
        var hash = SHA256()
        if let h = try? FileHandle(forReadingFrom: video), let size = try? h.seekToEnd() {
            hash.update(data: Data("\(size)".utf8))
            let chunk: UInt64 = 65536
            for offset in [0, size / 2, size > chunk ? size - chunk : 0] {
                try? h.seek(toOffset: offset)
                if let d = try? h.read(upToCount: Int(chunk)) { hash.update(data: d) }
            }
            try? h.close()
        } else {
            hash.update(data: Data(video.path.utf8))
        }
        let name = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        file = support.appendingPathComponent("Hayami/chapters/\(name).json")
    }

    func load() -> [Chapter]? {
        guard let d = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode([Chapter].self, from: d)
    }

    func save(_ chapters: [Chapter]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(chapters).write(to: file, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - 字幕とチャプターのファイル

struct Cue: Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String
}

/// 動画の横に置くファイル。最初に上書きする前に、元の内容を控えておく
final class Sidecar {
    let url: URL
    private var backedUp = false

    init(video: URL, suffix: String) {
        url = video.deletingPathExtension().appendingPathExtension(suffix)
    }

    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    func write(_ text: String) -> Bool {
        let data = Data(text.utf8)
        if !backedUp, let old = try? Data(contentsOf: url), !old.isEmpty, old != data {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Hayami/backups")
            let stamp = Int(Date().timeIntervalSince1970)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try old.write(to: dir.appendingPathComponent("\(stamp)-\(url.lastPathComponent)"))
            } catch {
                return false    // 控えを残せないときは上書きしない
            }
        }
        do {
            try data.write(to: url, options: .atomic)
            backedUp = true
            return true
        } catch {
            return false
        }
    }
}

enum TextFormat {
    static func read(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let head = [UInt8](d.prefix(2))
        var text: String?
        if head == [0xFF, 0xFE] || head == [0xFE, 0xFF] {
            text = String(data: d, encoding: .utf16)
        } else {
            text = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .shiftJIS)
        }
        return text?.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// 「1:23」「01:02:03,456」などを秒にする
    static func seconds(_ s: String) -> Double? {
        let parts = s.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
            .components(separatedBy: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var total = 0.0
        for p in parts {
            guard let v = Double(p), v.isFinite, v >= 0 else { return nil }
            total = total * 60 + v
        }
        return total
    }

    static func stamp(_ t: Double, _ mark: String) -> String {
        let ms = Int((max(t, 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60)
            + mark + String(format: "%03d", ms % 1000)
    }

    /// 空行や区切り記号が混ざると字幕ファイルが壊れるため取り除く
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "-->", with: "→")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    // SRTとWebVTTの両方を読む
    static func cues(_ text: String) -> [Cue] {
        let vtt = text.hasPrefix("WEBVTT")
        let lines = text.components(separatedBy: "\n")
        var result: [Cue] = []
        var i = 0
        while i < lines.count {
            let sides = lines[i].components(separatedBy: "-->")
            i += 1
            guard sides.count == 2, let start = seconds(sides[0]),
                  let endText = sides[1].split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
                  let end = seconds(String(endText)) else { continue }
            var body: [String] = []
            while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                if lines[i].contains("-->") {      // 空行なしで次の字幕が始まっている
                    if let last = body.last, Int(last.trimmingCharacters(in: .whitespaces)) != nil { body.removeLast() }
                    break
                }
                body.append(lines[i])
                i += 1
            }
            var t = clean(body.joined(separator: "\n"))
            if vtt {
                t = t.replacingOccurrences(of: "&lt;", with: "<")
                    .replacingOccurrences(of: "&gt;", with: ">")
                    .replacingOccurrences(of: "&amp;", with: "&")
            }
            if end > start { result.append(Cue(start: start, end: end, text: t)) }
        }
        return result.sorted { $0.start < $1.start }
    }

    static func srt(_ cues: [Cue]) -> String {
        cues.enumerated().map { n, c in
            "\(n + 1)\n\(stamp(c.start, ",")) --> \(stamp(c.end, ","))\n\(clean(c.text))\n"
        }.joined(separator: "\n")
    }

    static func vtt(_ cues: [Cue]) -> String {
        "WEBVTT\n\n" + cues.map { (c: Cue) -> String in
            let t = clean(c.text)
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return "\(stamp(c.start, ".")) --> \(stamp(c.end, "."))\n\(t)\n"
        }.joined(separator: "\n")
    }

    static func chapterName(_ c: Chapter, _ i: Int) -> String {
        c.title.isEmpty ? "チャプター \(i + 1)" : c.title
    }

    static func chapterText(_ chapters: [Chapter]) -> String {
        chapters.enumerated().map { i, c in
            stamp(c.time, ".") + " " + chapterName(c, i).replacingOccurrences(of: "\n", with: " ") + "\n"
        }.joined()
    }

    static func chapterVTT(_ chapters: [Chapter], duration: Double) -> String {
        vtt(chapters.enumerated().map { (i: Int, c: Chapter) -> Cue in
            let next = i + 1 < chapters.count ? chapters[i + 1].time : duration
            return Cue(start: c.time, end: max(next, c.time + 0.1), text: chapterName(c, i))
        })
    }

    // 「時刻 名前」の行、またはWebVTTを読む
    static func chapters(_ text: String) -> [Chapter] {
        var found: [Chapter] = []
        if text.contains("-->") {
            found = cues(text).map {
                Chapter(time: $0.start, title: $0.text.replacingOccurrences(of: "\n", with: " "))
            }
        } else {
            for line in text.components(separatedBy: "\n") {
                let l = line.trimmingCharacters(in: .whitespaces)
                let first = l.prefix { !$0.isWhitespace }
                guard !first.isEmpty, let t = seconds(String(first)) else { continue }
                found.append(Chapter(time: t, title: l.dropFirst(first.count).trimmingCharacters(in: .whitespaces)))
            }
        }
        found.sort { $0.time < $1.time }
        for i in found.indices where found[i].title == "チャプター \(i + 1)" { found[i].title = "" }
        return found
    }
}

/// クリックを素通しする表示用の土台
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 押してもキー操作を奪わない一覧表
final class QuietTable: NSTableView {
    override var acceptsFirstResponder: Bool { false }
}

// MARK: - チャプター一覧の部品

final class FlippedStack: NSStackView {
    override var isFlipped: Bool { true }
}

/// 一覧の上でのスクロールやクリックを、背後の速度操作に渡さない
final class PanelView: NSVisualEffectView {
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

final class ChapterRow: NSView, NSTextFieldDelegate {
    let chapterID: UUID
    let thumb = NSImageView()
    private let titleField: NSTextField
    private let original: String
    private var editing = false
    private var cancelled = false

    var onJump: (() -> Void)?
    var onRename: ((String?) -> Void)?   // nil は取り消し
    var onRepeat: (() -> Void)?
    var onDelete: (() -> Void)?

    var isCurrent = false {
        didSet {
            layer?.backgroundColor = (isCurrent ? NSColor.systemOrange.withAlphaComponent(0.45) : NSColor.clear).cgColor
        }
    }

    init(chapter: Chapter, name: String) {
        chapterID = chapter.id
        original = name
        titleField = NSTextField(string: name)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        toolTip = "クリックで移動、ダブルクリックで名前を変更"

        thumb.imageScaling = .scaleProportionallyUpOrDown
        thumb.wantsLayer = true
        thumb.layer?.backgroundColor = NSColor.black.cgColor
        thumb.layer?.cornerRadius = 3
        thumb.layer?.masksToBounds = true

        titleField.isEditable = false
        titleField.isSelectable = false
        titleField.isBezeled = false
        titleField.isBordered = false
        titleField.drawsBackground = false
        titleField.focusRingType = .none
        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .white
        titleField.usesSingleLineMode = true
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.delegate = self

        let timeLabel = NSTextField(labelWithString: timeText(chapter.time))
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = NSColor.white.withAlphaComponent(0.7)

        for v in [thumb, titleField, timeLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 54),
            thumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            thumb.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumb.widthAnchor.constraint(equalToConstant: 76),
            thumb.heightAnchor.constraint(equalToConstant: 44),
            titleField.leadingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: 8),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            timeLabel.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            timeLabel.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 3),
        ])

        let m = NSMenu()
        for (title, action) in [("名前を変更", #selector(beginRename)),
                                ("このチャプターをリピート", #selector(repeatThis)),
                                ("削除", #selector(deleteThis))] {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            m.addItem(i)
        }
        menu = m
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v != nil && !editing ? self : v
    }

    override func mouseDown(with event: NSEvent) {
        if editing { return }
        if event.clickCount == 2 { beginRename() } else if event.clickCount == 1 { onJump?() }
    }
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    @objc private func repeatThis() { onRepeat?() }
    @objc private func deleteThis() { onDelete?() }

    @objc private func beginRename() {
        guard !editing else { return }
        editing = true
        cancelled = false
        titleField.isEditable = true
        titleField.isSelectable = true
        titleField.drawsBackground = true
        titleField.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        titleField.selectText(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelled = true
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard editing else { return }
        editing = false
        let text = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let result: String? = cancelled || text == original ? nil : text
        // 編集の後始末が終わってから一覧を作り直す
        DispatchQueue.main.async { self.onRename?(result) }
    }
}

// MARK: - 映像

final class VideoView: NSView {
    let playerLayer = AVPlayerLayer()
    var mirrored = false { didSet { place() } }

    init(player: AVPlayer) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        place()
    }

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        playerLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        playerLayer.setAffineTransform(mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity)
        CATransaction.commit()
    }
}

// MARK: - 操作バー（背後の映像にクリックを通さない）

final class BarView: NSVisualEffectView {
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}

// MARK: - タイムライン

final class TimelineView: NSView {
    var duration = 0.0
    var current = 0.0
    var pointA: Double?
    var pointB: Double?
    var marks: [Double] = []
    var spans: [(Double, Double)] = []
    var pending: Double?
    var onSeek: ((Double) -> Void)?

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 20) }

    private func x(_ t: Double) -> CGFloat {
        guard duration > 0 else { return 6 }
        return 6 + (bounds.width - 12) * CGFloat(min(max(t / duration, 0), 1))
    }

    override func draw(_ dirtyRect: NSRect) {
        let mid = bounds.midY
        func bar(_ from: CGFloat, _ to: CGFloat, _ color: NSColor) {
            color.setFill()
            let r = NSRect(x: from, y: mid - 2, width: max(to - from, 0), height: 4)
            NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
        }
        bar(6, bounds.width - 6, NSColor.white.withAlphaComponent(0.25))
        bar(6, x(current), .white)
        NSColor.systemTeal.setFill()
        for (a, b) in spans {
            NSRect(x: x(a), y: mid - 9, width: max(x(b) - x(a) - 1, 1), height: 2).fill()
        }
        if let p = pending {
            NSColor.systemGreen.setFill()
            NSRect(x: x(p) - 1, y: mid - 9, width: 2, height: 18).fill()
        }
        for m in marks {
            NSColor.black.setFill()
            NSRect(x: x(m) - 2, y: mid - 5, width: 4, height: 10).fill()
            NSColor.systemYellow.setFill()
            NSRect(x: x(m) - 1, y: mid - 5, width: 2, height: 10).fill()
        }
        if let a = pointA {
            if let b = pointB { bar(x(a), x(b), .systemOrange) }
            for p in [pointA, pointB].compactMap({ $0 }) {
                NSColor.systemOrange.setFill()
                NSRect(x: x(p) - 1, y: mid - 8, width: 2, height: 16).fill()
            }
        }
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: x(current) - 6, y: mid - 6, width: 12, height: 12)).fill()
    }

    private func seek(_ event: NSEvent) {
        guard duration > 0, bounds.width > 12 else { return }
        let px = convert(event.locationInWindow, from: nil).x
        let f = min(max((px - 6) / (bounds.width - 12), 0), 1)
        onSeek?(Double(f) * duration)
    }
    override func mouseDown(with event: NSEvent) { seek(event) }
    override func mouseDragged(with event: NSEvent) { seek(event) }
    override func mouseUp(with event: NSEvent) {}
}

// MARK: - プレーヤー本体

final class PlayerView: NSView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let player: AVPlayer
    private let duration: Double
    private let video: VideoView

    private let bar = BarView()
    private let timeline = TimelineView()
    private let nowLabel = NSTextField(labelWithString: "0:00")
    private let endLabel = NSTextField(labelWithString: "0:00")
    private let speedLabel = NSTextField(labelWithString: "1×")
    private let presets: [Double] = [0.5, 1, 1.5, 2, 3]
    private var presetControl = NSSegmentedControl()
    private var playButton = NSButton()
    private var mirrorButton = NSButton()

    private let hud = NSVisualEffectView()
    private let hudLabel = NSTextField(labelWithString: "")

    private var speed = 1.0
    private var lastFastSpeed = 2.0
    private var playing = false

    private var spaceDown = false
    private var boosting = false
    private var playingBeforeBoost = false
    private var holdTimer: Timer?

    private var pointA: Double?
    private var pointB: Double?

    private let store: ChapterStore
    private let thumbnails: AVAssetImageGenerator
    private var thumbCache: [UUID: NSImage] = [:]
    private var chapters: [Chapter]
    private var currentChapter: Int?
    private let panel = PanelView()
    private let rowStack = FlippedStack()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "まだありません。\n残したい場面で C を押すと追加できます。")

    // ファイル
    private let videoURL: URL
    private let chapterFile: Sidecar
    private var chapterFileLinked: Bool
    private let cueFile: Sidecar
    private let cueFallback: URL

    // 字幕
    private var cues: [Cue]
    private var showSubtitles = true
    private var pendingStart: Double?
    private var editingCue: Cue?
    private var editingIsNew = false
    private var resumeAfterEdit = false
    private var editLoop: (a: Double, b: Double)?
    private var currentCue: UUID?
    private let cuePanel = PanelView()
    private let cueTable = QuietTable()
    private let cueEmpty = NSTextField(wrappingLabelWithString: "まだありません。\n話し始めで I、終わりで O を押すと、その範囲をくり返しながら文字を入力できます。")
    private let subtitleBox = PassthroughView()
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let editor = BarView()
    private let editorRange = NSTextField(labelWithString: "")
    private let editorField = NSTextField(string: "")
    private var subtitleAboveBar: NSLayoutConstraint?
    private var subtitleAboveEditor: NSLayoutConstraint?

    // 取り消し用の履歴
    private struct State: Equatable {
        var cues: [Cue]
        var chapters: [Chapter]
    }
    private var lastState = State(cues: [], chapters: [])
    private var undoStack: [State] = []
    private var redoStack: [State] = []

    private var seeking = false
    private var seekTarget = 0.0

    private var ticker: Timer?
    private var hudHideAt = Date.distantPast
    private var barHideAt = Date.distantFuture
    private var mouseInBar = false

    private enum Axis { case undecided, speed, seek }
    private var axis = Axis.undecided
    private var scrollX: CGFloat = 0
    private var scrollY: CGFloat = 0
    private var dragged = false

    init(asset: AVURLAsset, duration: Double, chapters: [Chapter], store: ChapterStore, video url: URL, cues: [Cue]) {
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain   // 速度を変えても声の高さを保つ
        let p = AVPlayer(playerItem: item)
        p.actionAtItemEnd = .pause
        player = p
        self.duration = duration
        self.store = store
        self.cues = cues
        videoURL = url
        let chapterSidecar = Sidecar(video: url, suffix: "chapters.txt")
        chapterFile = chapterSidecar
        chapterFileLinked = chapterSidecar.exists
        cueFile = Sidecar(video: url, suffix: "srt")
        cueFallback = PlayerView.fallback(for: store)
        self.chapters = chapters.sorted { $0.time < $1.time }
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 240, height: 240)
        g.requestedTimeToleranceBefore = .zero
        g.requestedTimeToleranceAfter = .zero
        thumbnails = g
        video = VideoView(player: p)
        super.init(frame: NSRect(x: 0, y: 0, width: 960, height: 540))

        let saved = UserDefaults.standard.double(forKey: "speed")
        if saved >= minSpeed && saved <= maxSpeed { speed = saved }
        if speed != 1 { lastFastSpeed = speed }

        buildUI()
        rebuildChapters()
        cuesReloaded()
        lastState = State(cues: self.cues, chapters: self.chapters)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static func fallback(for store: ChapterStore) -> URL {
        store.file.deletingPathExtension().appendingPathExtension("srt")
    }

    func start() {
        let t = Timer(timeInterval: 1.0 / 30.0, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        ticker = t
        playing = true
        applyRate()
        showBar()
        refreshSpeed()
        highlightCurrent()
        if speed != 1 { showHUD(speedText(speed)) }
    }

    func shutdown() {
        commitEditing()
        ticker?.invalidate()
        ticker = nil
        holdTimer?.invalidate()
        holdTimer = nil
        thumbnails.cancelAllCGImageGeneration()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: 画面の組み立て

    private func symbolButton(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: "", target: self, action: action)
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        b.imagePosition = .imageOnly
        b.isBordered = false
        b.contentTintColor = .white
        b.toolTip = tip
        b.refusesFirstResponder = true
        b.widthAnchor.constraint(equalToConstant: 26).isActive = true
        return b
    }

    private func textButton(_ title: String, _ tip: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.toolTip = tip
        b.refusesFirstResponder = true
        return b
    }

    private func dark(_ v: NSVisualEffectView, radius: CGFloat) {
        v.material = .hudWindow
        v.blendingMode = .withinWindow
        v.state = .active
        v.appearance = NSAppearance(named: .vibrantDark)
        v.wantsLayer = true
        v.layer?.cornerRadius = radius
        v.layer?.masksToBounds = true
        v.translatesAutoresizingMaskIntoConstraints = false
    }

    private func buildUI() {
        video.translatesAutoresizingMaskIntoConstraints = false
        addSubview(video)

        // 操作バー
        dark(bar, radius: 12)
        addSubview(bar)

        for l in [nowLabel, endLabel] {
            l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            l.textColor = .white
            l.setContentHuggingPriority(.required, for: .horizontal)
            l.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        endLabel.stringValue = timeText(duration)
        timeline.duration = duration
        timeline.onSeek = { [weak self] t in self?.seek(to: t) }
        timeline.setContentHuggingPriority(.defaultLow, for: .horizontal)

        speedLabel.font = .monospacedDigitSystemFont(ofSize: 22, weight: .bold)
        speedLabel.textColor = .white
        speedLabel.alignment = .center
        speedLabel.widthAnchor.constraint(equalToConstant: 74).isActive = true

        presetControl = NSSegmentedControl(labels: presets.map { String(format: "%g", $0) },
                                           trackingMode: .selectOne,
                                           target: self, action: #selector(presetChosen))
        presetControl.refusesFirstResponder = true
        presetControl.toolTip = "速度を選ぶ"

        playButton = symbolButton("pause.fill", "再生／一時停止（スペース）", #selector(togglePlay))
        mirrorButton = symbolButton("arrow.left.and.right", "左右反転（R）", #selector(toggleMirror))

        let top = NSStackView(views: [
            textButton("−2", "2秒戻る（⌥←）", #selector(back2)),
            textButton("−1", "1秒戻る（⇧←）", #selector(back1)),
            nowLabel, timeline, endLabel,
            textButton("+1", "1秒進む（⇧→）", #selector(forward1)),
            textButton("+2", "2秒進む（⌥→）", #selector(forward2)),
        ])
        top.orientation = .horizontal
        top.spacing = 8

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let bottom = NSStackView(views: [
            playButton,
            symbolButton("minus", "遅く（[）", #selector(slower)),
            speedLabel,
            symbolButton("plus", "速く（]）", #selector(faster)),
            presetControl,
            spacer,
            textButton("A", "リピートの開始点（A）", #selector(markA)),
            textButton("B", "リピートの終了点（B）", #selector(markB)),
            symbolButton("xmark", "リピート解除（X）", #selector(clearAB)),
            mirrorButton,
            symbolButton("captions.bubble", "字幕の一覧（T）", #selector(toggleCuePanel)),
            symbolButton("list.bullet", "チャプター一覧（L）", #selector(toggleChapters)),
            symbolButton("keyboard", "ショートカットキー一覧（?）", #selector(toggleHelp)),
            symbolButton("arrow.up.left.and.arrow.down.right", "全画面（F）", #selector(toggleFull)),
        ])
        bottom.orientation = .horizontal
        bottom.spacing = 6

        for s in [top, bottom] {
            s.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(s)
        }

        // 中央の大きな速度表示
        dark(hud, radius: 18)
        hudLabel.font = .monospacedDigitSystemFont(ofSize: 54, weight: .bold)
        hudLabel.textColor = .white
        hudLabel.alignment = .center
        hudLabel.lineBreakMode = .byTruncatingTail
        hudLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hudLabel.translatesAutoresizingMaskIntoConstraints = false
        hud.addSubview(hudLabel)
        hud.alphaValue = 0
        addSubview(hud)

        // チャプター一覧
        dark(panel, radius: 12)
        panel.isHidden = true
        addSubview(panel)
        let heading = NSTextField(labelWithString: "チャプター")
        heading.font = .systemFont(ofSize: 13, weight: .bold)
        heading.textColor = .white
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [
            heading, gap,
            symbolButton("plus", "いまの位置に追加（C）", #selector(addChapter)),
            symbolButton("square.and.arrow.down", "動画と同じ場所にファイルとして保存", #selector(saveChapterFile)),
            symbolButton("doc.on.doc", "一覧を文字でコピー（YouTubeの概要欄の形式）", #selector(copyChapters)),
            symbolButton("xmark", "閉じる（L）", #selector(toggleChapters)),
        ])
        header.orientation = .horizontal
        header.spacing = 4
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 2
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        emptyLabel.isSelectable = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = rowStack
        for v in [header, scroll, emptyLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            panel.addSubview(v)
        }
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        // 字幕の一覧
        dark(cuePanel, radius: 12)
        cuePanel.isHidden = true
        addSubview(cuePanel)
        let cueHeading = NSTextField(labelWithString: "字幕")
        cueHeading.font = .systemFont(ofSize: 13, weight: .bold)
        cueHeading.textColor = .white
        let cueGap = NSView()
        cueGap.setContentHuggingPriority(.init(1), for: .horizontal)
        let cueHeader = NSStackView(views: [
            cueHeading, cueGap,
            textButton("開始", "字幕の開始位置を決める（I）", #selector(markCueStart)),
            textButton("終了", "終了位置を決めて文字を入力（O）", #selector(markCueEnd)),
            symbolButton("square.and.arrow.up", "別の場所・形式に書き出す", #selector(exportCues)),
            symbolButton("xmark", "閉じる（T）", #selector(toggleCuePanel)),
        ])
        cueHeader.orientation = .horizontal
        cueHeader.spacing = 4
        cueEmpty.font = .systemFont(ofSize: 12)
        cueEmpty.textColor = NSColor.white.withAlphaComponent(0.75)
        cueEmpty.isSelectable = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("cue"))
        column.resizingMask = .autoresizingMask
        cueTable.addTableColumn(column)
        cueTable.headerView = nil
        cueTable.backgroundColor = .clear
        cueTable.rowHeight = 52
        cueTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        cueTable.allowsEmptySelection = true
        cueTable.dataSource = self
        cueTable.delegate = self
        cueTable.target = self
        cueTable.action = #selector(cueClicked)
        cueTable.doubleAction = #selector(cueDoubleClicked)
        let cueMenu = NSMenu()
        for (title, action) in [("文字を編集", #selector(cueMenuEdit)),
                                ("開始をいまの位置に", #selector(cueMenuStart)),
                                ("終了をいまの位置に", #selector(cueMenuEnd)),
                                ("削除", #selector(cueMenuDelete))] {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            cueMenu.addItem(i)
        }
        cueTable.menu = cueMenu
        let cueScroll = NSScrollView()
        cueScroll.drawsBackground = false
        cueScroll.hasVerticalScroller = true
        cueScroll.autohidesScrollers = true
        cueScroll.documentView = cueTable
        for v in [cueHeader, cueScroll, cueEmpty] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cuePanel.addSubview(v)
        }

        // 映像に重ねる字幕
        subtitleBox.wantsLayer = true
        subtitleBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor
        subtitleBox.layer?.cornerRadius = 6
        subtitleBox.isHidden = true
        subtitleBox.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitleBox)
        subtitleLabel.textColor = .white
        subtitleLabel.alignment = .center
        subtitleLabel.isSelectable = false
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleBox.addSubview(subtitleLabel)

        // 字幕の入力欄
        dark(editor, radius: 12)
        editor.isHidden = true
        addSubview(editor)
        editorRange.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        editorRange.textColor = .systemGreen
        let hint = NSTextField(labelWithString: "Return 保存　⌥Return 改行　Tab 停止／再生　Esc 取消")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = NSColor.white.withAlphaComponent(0.75)
        editorField.font = .systemFont(ofSize: 17)
        editorField.placeholderString = "字幕を入力"
        editorField.usesSingleLineMode = false
        editorField.cell?.wraps = true
        editorField.cell?.isScrollable = false
        editorField.delegate = self
        for v in [editorRange, hint, editorField] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            editor.addSubview(v)
        }
        let editorWide = editor.widthAnchor.constraint(equalToConstant: 620)
        editorWide.priority = NSLayoutConstraint.Priority(490)
        let aboveBar = subtitleBox.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -10)
        let aboveEditor = subtitleBox.bottomAnchor.constraint(equalTo: editor.topAnchor, constant: -10)
        subtitleAboveBar = aboveBar
        subtitleAboveEditor = aboveEditor

        NSLayoutConstraint.activate([
            cuePanel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            cuePanel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            cuePanel.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -10),
            cuePanel.widthAnchor.constraint(equalToConstant: 280),
            cueHeader.topAnchor.constraint(equalTo: cuePanel.topAnchor, constant: 8),
            cueHeader.leadingAnchor.constraint(equalTo: cuePanel.leadingAnchor, constant: 12),
            cueHeader.trailingAnchor.constraint(equalTo: cuePanel.trailingAnchor, constant: -6),
            cueScroll.topAnchor.constraint(equalTo: cueHeader.bottomAnchor, constant: 6),
            cueScroll.leadingAnchor.constraint(equalTo: cuePanel.leadingAnchor, constant: 4),
            cueScroll.trailingAnchor.constraint(equalTo: cuePanel.trailingAnchor, constant: -4),
            cueScroll.bottomAnchor.constraint(equalTo: cuePanel.bottomAnchor, constant: -6),
            cueEmpty.topAnchor.constraint(equalTo: cueHeader.bottomAnchor, constant: 12),
            cueEmpty.leadingAnchor.constraint(equalTo: cuePanel.leadingAnchor, constant: 14),
            cueEmpty.trailingAnchor.constraint(equalTo: cuePanel.trailingAnchor, constant: -14),

            subtitleBox.centerXAnchor.constraint(equalTo: centerXAnchor),
            aboveBar,
            subtitleLabel.leadingAnchor.constraint(equalTo: subtitleBox.leadingAnchor, constant: 12),
            subtitleLabel.trailingAnchor.constraint(equalTo: subtitleBox.trailingAnchor, constant: -12),
            subtitleLabel.topAnchor.constraint(equalTo: subtitleBox.topAnchor, constant: 5),
            subtitleLabel.bottomAnchor.constraint(equalTo: subtitleBox.bottomAnchor, constant: -5),

            editor.centerXAnchor.constraint(equalTo: centerXAnchor),
            editor.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -8),
            editor.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10),
            editorWide,
            editorRange.topAnchor.constraint(equalTo: editor.topAnchor, constant: 9),
            editorRange.leadingAnchor.constraint(equalTo: editor.leadingAnchor, constant: 14),
            hint.centerYAnchor.constraint(equalTo: editorRange.centerYAnchor),
            hint.trailingAnchor.constraint(equalTo: editor.trailingAnchor, constant: -14),
            editorField.topAnchor.constraint(equalTo: editorRange.bottomAnchor, constant: 7),
            editorField.leadingAnchor.constraint(equalTo: editor.leadingAnchor, constant: 12),
            editorField.trailingAnchor.constraint(equalTo: editor.trailingAnchor, constant: -12),
            editorField.heightAnchor.constraint(equalToConstant: 52),
            editorField.bottomAnchor.constraint(equalTo: editor.bottomAnchor, constant: -12),
        ])

        let wide = bar.widthAnchor.constraint(equalToConstant: 760)
        wide.priority = NSLayoutConstraint.Priority(490)   // ウインドウの縮小を妨げない

        NSLayoutConstraint.activate([
            video.leadingAnchor.constraint(equalTo: leadingAnchor),
            video.trailingAnchor.constraint(equalTo: trailingAnchor),
            video.topAnchor.constraint(equalTo: topAnchor),
            video.bottomAnchor.constraint(equalTo: bottomAnchor),

            bar.centerXAnchor.constraint(equalTo: centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10),
            wide,

            top.topAnchor.constraint(equalTo: bar.topAnchor, constant: 8),
            top.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            top.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -14),
            bottom.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 4),
            bottom.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            bottom.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            bottom.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),

            panel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            panel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            panel.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -10),
            panel.widthAnchor.constraint(equalToConstant: 270),
            header.topAnchor.constraint(equalTo: panel.topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -6),
            rowStack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            rowStack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            rowStack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            emptyLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            emptyLabel.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 14),
            emptyLabel.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -14),

            hud.centerXAnchor.constraint(equalTo: centerXAnchor),
            hud.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            hud.topAnchor.constraint(equalTo: topAnchor, constant: 28),
            hudLabel.leadingAnchor.constraint(equalTo: hud.leadingAnchor, constant: 24),
            hudLabel.trailingAnchor.constraint(equalTo: hud.trailingAnchor, constant: -24),
            hudLabel.topAnchor.constraint(equalTo: hud.topAnchor, constant: 8),
            hudLabel.bottomAnchor.constraint(equalTo: hud.bottomAnchor, constant: -8),
        ])
    }

    // MARK: 定期更新

    private var now: Double {
        if seeking { return seekTarget }
        let t = player.currentTime().seconds
        return t.isFinite ? t : 0
    }

    // 字幕の入力中は、その字幕の範囲をくり返す
    private var loop: (a: Double, b: Double)? {
        if let l = editLoop { return l }
        if let a = pointA, let b = pointB { return (a: a, b: b) }
        return nil
    }

    override func layout() {
        super.layout()
        let size = min(max(bounds.height * 0.045, 17), 48)
        if subtitleLabel.font?.pointSize != size { subtitleLabel.font = .systemFont(ofSize: size, weight: .semibold) }
        let width = bounds.width * 0.8
        if subtitleLabel.preferredMaxLayoutWidth != width { subtitleLabel.preferredMaxLayoutWidth = width }
    }

    @objc private func tick() {
        let t = now

        if playing && !seeking {
            if let l = loop, t >= l.b {
                seek(to: l.a)
            } else if player.rate == 0 {
                if duration > 0 && t >= duration - 0.1 {
                    if let l = loop {
                        seek(to: l.a)
                    } else {
                        playing = false
                        showBar()
                    }
                } else {
                    playing = false   // メディアキーなど外から止められた
                }
            }
        }

        if timeline.current != t {
            timeline.current = t
            timeline.needsDisplay = true
            let s = timeText(t)
            if nowLabel.stringValue != s { nowLabel.stringValue = s }
        }

        updateCurrentChapter(t)
        updateSubtitle(t)

        let symbol = playing ? "pause.fill" : "play.fill"
        if playButton.identifier?.rawValue != symbol {
            playButton.identifier = NSUserInterfaceItemIdentifier(symbol)
            playButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "再生／一時停止")
        }

        let date = Date()
        if !boosting && date > hudHideAt && hud.alphaValue > 0 {
            hud.alphaValue = max(0, hud.alphaValue - 0.15)
        }
        if playing && !mouseInBar && date > barHideAt && bar.alphaValue > 0 {
            bar.alphaValue = max(0, bar.alphaValue - 0.15)
            if bar.alphaValue == 0 && window?.styleMask.contains(.fullScreen) == true {
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
    }

    private func showHUD(_ text: String, size: CGFloat = 54) {
        hudLabel.font = .monospacedDigitSystemFont(ofSize: size, weight: .bold)
        hudLabel.stringValue = text
        hud.alphaValue = 1
        hudHideAt = Date().addingTimeInterval(0.9)
    }

    private func showBar() {
        bar.alphaValue = 1
        barHideAt = Date().addingTimeInterval(2.5)
    }

    // MARK: 再生と速度

    private func applyRate() {
        guard playing else {
            player.pause()
            return
        }
        player.rate = Float(boosting ? (speed < 2 ? 2 : maxSpeed) : speed)
    }

    private func setSpeed(_ value: Double) {
        speed = min(max((value * 100).rounded() / 100, minSpeed), maxSpeed)
        if speed != 1 { lastFastSpeed = speed }
        UserDefaults.standard.set(speed, forKey: "speed")
        if playing { applyRate() }
        refreshSpeed()
        showHUD(speedText(speed))
    }

    private func refreshSpeed() {
        speedLabel.stringValue = speedText(speed)
        presetControl.selectedSegment = presets.firstIndex(of: speed) ?? -1
    }

    @objc func faster() { setSpeed(((speed * 10 + 0.001).rounded(.down) + 1) / 10) }
    @objc func slower() { setSpeed(((speed * 10 - 0.001).rounded(.up) - 1) / 10) }
    @objc func normalOrLast() { setSpeed(speed == 1 ? lastFastSpeed : 1) }

    @objc private func presetChosen() {
        let i = presetControl.selectedSegment
        if presets.indices.contains(i) { setSpeed(presets[i]) }
    }

    @objc func togglePlay() {
        playing.toggle()
        if playing && duration > 0 && now >= duration - 0.1 {
            seek(to: loop?.a ?? 0)
        }
        applyRate()
        showBar()
    }

    // スペース長押し
    @objc private func beginBoost() {
        guard spaceDown, !boosting else { return }
        boosting = true
        playingBeforeBoost = playing
        playing = true
        applyRate()
        showHUD(speedText(speed < 2 ? 2 : maxSpeed) + " ▶▶")
    }

    func releaseSpace(toggle: Bool) {
        guard spaceDown else { return }
        spaceDown = false
        holdTimer?.invalidate()
        holdTimer = nil
        if boosting {
            boosting = false
            playing = playing && playingBeforeBoost
            applyRate()
            showHUD(speedText(speed))
        } else if toggle {
            togglePlay()
        }
    }

    // MARK: 移動

    private func seek(to t: Double) {
        seekTarget = min(max(t, 0), max(duration, 0))
        if !seeking { chase() }
    }

    // 連続操作では最後の位置だけを追いかける
    private func chase() {
        seeking = true
        let t = seekTarget
        player.seek(to: CMTime(seconds: t, preferredTimescale: 60000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.seekFinished(t) }
        }
    }

    private func seekFinished(_ t: Double) {
        if seekTarget != t {
            chase()
            return
        }
        seeking = false
        if playing && player.rate == 0 && t < duration - 0.1 { applyRate() }
    }

    private func jump(_ seconds: Double) {
        seek(to: now + seconds)
        showBar()
    }

    private func jumpWithHUD(_ seconds: Double) {
        jump(seconds)
        showHUD((seconds < 0 ? "−" : "+") + String(format: "%g秒", abs(seconds)), size: 36)
    }

    @objc func back1() { jumpWithHUD(-1) }
    @objc func back2() { jumpWithHUD(-2) }
    @objc func forward1() { jumpWithHUD(1) }
    @objc func forward2() { jumpWithHUD(2) }

    private func stepFrame(_ count: Int) {
        playing = false
        applyRate()
        player.currentItem?.step(byCount: count)
        showBar()
    }

    // MARK: リピート・反転・音量

    private func refreshAB() {
        timeline.pointA = pointA
        timeline.pointB = pointB
        timeline.needsDisplay = true
        showBar()
    }

    @objc func markA() {
        pointA = now
        if let b = pointB, b <= now + 0.1 { pointB = nil }
        refreshAB()
        showHUD("A " + timeText(now))
    }

    @objc func markB() {
        let a = pointA ?? 0
        let b = now
        guard b > a + 0.1 else {
            showHUD("BはAより後ろに")
            return
        }
        pointA = a
        pointB = b
        refreshAB()
        showHUD("A⇄B")
        seek(to: a)
    }

    @objc func clearAB() {
        pointA = nil
        pointB = nil
        refreshAB()
        showHUD("リピート解除")
    }

    // MARK: チャプター

    private func name(_ i: Int) -> String {
        TextFormat.chapterName(chapters[i], i)
    }

    // コマの区切りで時刻がわずかに手前になるため、少し余裕を見る
    private func chapterIndex(at t: Double) -> Int? {
        chapters.lastIndex { $0.time <= t + 0.05 }
    }

    private func updateCurrentChapter(_ t: Double) {
        let i = chapterIndex(at: t)
        guard i != currentChapter else { return }
        currentChapter = i
        highlightCurrent()
    }

    private func highlightCurrent() {
        for (n, v) in rowStack.arrangedSubviews.enumerated() {
            (v as? ChapterRow)?.isCurrent = n == currentChapter
        }
        window?.subtitle = currentChapter.map { name($0) } ?? ""
    }

    private func chaptersChanged() {
        recordHistory()
        var ok = store.save(chapters)
        if chapterFileLinked { ok = chapterFile.write(TextFormat.chapterText(chapters)) && ok }
        if !ok { showHUD("チャプターを保存できませんでした", size: 28) }
        rebuildChapters()
    }

    private func rebuildChapters() {
        for v in rowStack.arrangedSubviews { v.removeFromSuperview() }
        for (i, c) in chapters.enumerated() {
            let id = c.id
            let row = ChapterRow(chapter: c, name: name(i))
            row.thumb.image = thumbCache[id]
            row.onJump = { [weak self] in self?.jumpToChapter(id) }
            row.onRepeat = { [weak self] in self?.repeatChapter(id) }
            row.onDelete = { [weak self] in
                guard let self = self else { return }
                self.chapters.removeAll { $0.id == id }
                self.chaptersChanged()
            }
            row.onRename = { [weak self] text in
                guard let self = self else { return }
                if let text = text, let n = self.chapters.firstIndex(where: { $0.id == id }) {
                    self.chapters[n].title = text
                    self.chaptersChanged()
                } else {
                    self.rebuildChapters()
                }
                self.window?.makeFirstResponder(self)
            }
            rowStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
        }
        emptyLabel.isHidden = !chapters.isEmpty
        timeline.marks = chapters.map { $0.time }
        timeline.needsDisplay = true
        currentChapter = chapterIndex(at: now)
        highlightCurrent()
        if !panel.isHidden { loadThumbnails() }
    }

    private func loadThumbnails() {
        for c in chapters where thumbCache[c.id] == nil {
            let id = c.id
            let time = CMTime(seconds: c.time, preferredTimescale: 60000)
            thumbnails.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { [weak self] _, image, _, _, _ in
                guard let image = image else { return }
                DispatchQueue.main.async { [weak self] in self?.setThumbnail(image, for: id) }
            }
        }
    }

    private func setThumbnail(_ image: CGImage, for id: UUID) {
        let picture = NSImage(cgImage: image, size: .zero)
        thumbCache[id] = picture
        for v in rowStack.arrangedSubviews {
            if let row = v as? ChapterRow, row.chapterID == id { row.thumb.image = picture }
        }
    }

    @objc func addChapter() {
        let t = now
        guard !chapters.contains(where: { abs($0.time - t) < 0.2 }) else {
            showHUD("ここには追加済みです", size: 28)
            return
        }
        let c = Chapter(time: t, title: "")
        chapters.append(c)
        chapters.sort { $0.time < $1.time }
        showHUD("＋ チャプター " + timeText(t), size: 28)
        chaptersChanged()
        showBar()
    }

    @objc func toggleChapters() {
        focusPlayer()
        panel.isHidden.toggle()
        if !panel.isHidden { loadThumbnails() }
        showBar()
    }

    // リピート範囲の外へ移るときは、引き戻されないように解除する
    private func clearLoop(ifOutside t: Double) {
        if let a = pointA, let b = pointB, t < a - 0.05 || t >= b - 0.05 {
            pointA = nil
            pointB = nil
            refreshAB()
        }
    }

    private func go(_ i: Int) {
        clearLoop(ifOutside: chapters[i].time)
        seek(to: chapters[i].time)
        showHUD(name(i), size: 28)
        showBar()
    }

    private func jumpToChapter(_ id: UUID) {
        focusPlayer()
        if let i = chapters.firstIndex(where: { $0.id == id }) { go(i) }
    }

    @objc func nextChapter() {
        guard !chapters.isEmpty else { return noChapters() }
        let t = now
        if let i = chapters.firstIndex(where: { $0.time > t + 0.05 }) {
            go(i)
        } else {
            showHUD("最後のチャプターです", size: 28)
        }
    }

    // 再生が2秒以上進んでいれば頭へ、頭の近くなら一つ前へ
    @objc func previousChapter() {
        guard !chapters.isEmpty else { return noChapters() }
        let t = now
        guard let i = chapterIndex(at: t) else {
            seek(to: 0)
            return
        }
        if t - chapters[i].time > 2 {
            go(i)
        } else if i > 0 {
            go(i - 1)
        } else {
            seek(to: 0)
            showBar()
        }
    }

    private func noChapters() { showHUD("チャプターなし（Cで追加）", size: 28) }

    @objc func repeatCurrentChapter() {
        guard !chapters.isEmpty else { return noChapters() }
        repeatChapter(chapters[chapterIndex(at: now) ?? 0].id)
    }

    private func repeatChapter(_ id: UUID) {
        guard let i = chapters.firstIndex(where: { $0.id == id }) else { return }
        let end = i + 1 < chapters.count ? chapters[i + 1].time : duration
        guard end > chapters[i].time + 0.1 else { return }
        pointA = chapters[i].time
        pointB = end
        refreshAB()
        showHUD("リピート：" + name(i), size: 28)
        seek(to: chapters[i].time)
        playing = true
        applyRate()
    }

    // 一度保存すると、以後の変更は同じファイルにも自動で反映される
    @objc func saveChapterFile() {
        guard !chapters.isEmpty else { return noChapters() }
        if chapterFile.write(TextFormat.chapterText(chapters)) {
            chapterFileLinked = true
            showHUD("保存：" + chapterFile.url.lastPathComponent, size: 24)
        } else {
            alert("この場所には保存できません", "メニューの「チャプター」→「別の場所に書き出す…」で保存先を選んでください。")
        }
    }

    @objc func exportChapters() {
        guard !chapters.isEmpty else { return noChapters() }
        guard let url = askSave(suffix: "chapters.txt", note: "末尾を .vtt にするとWebVTT形式で書き出します。") else { return }
        let vtt = url.pathExtension.lowercased() == "vtt"
        write(vtt ? TextFormat.chapterVTT(chapters, duration: duration) : TextFormat.chapterText(chapters), to: url)
    }

    @objc func importChapters() {
        if let url = askOpen("チャプターのファイル（.txt / .vtt）を選んでください") { loadChapterFile(from: url) }
    }

    private func loadChapterFile(from url: URL) {
        let found = TextFormat.chapters(TextFormat.read(url) ?? "").filter { duration <= 0 || $0.time <= duration }
        guard !found.isEmpty else {
            alert("チャプターを読み取れませんでした", "1行ごとに「1:23 名前」の形で書かれたテキストか、WebVTTに対応しています。")
            return
        }
        guard chapters.isEmpty || confirmReplace("いまのチャプター\(chapters.count)件") else { return }
        chapters = found
        chaptersChanged()
        showHUD("チャプター \(found.count)件", size: 28)
    }

    // MARK: 取り消し・削除

    // restore のときは先に lastState をそろえるので、ここでは何も積まれない
    private func recordHistory() {
        let state = State(cues: cues, chapters: chapters)
        guard state != lastState else { return }
        undoStack.append(lastState)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        lastState = state
    }

    private func restore(_ state: State) {
        let cuesDiffer = state.cues != cues
        let chaptersDiffer = state.chapters != chapters
        lastState = state
        cues = state.cues
        chapters = state.chapters
        if cuesDiffer { cuesChanged() }
        if chaptersDiffer { chaptersChanged() }
    }

    // 文字の入力中は、入力欄の取り消しとして働く
    @objc func undo(_ sender: Any?) {
        if let text = window?.firstResponder as? NSText {
            text.undoManager?.undo()
            return
        }
        guard let state = undoStack.popLast() else { return showHUD("取り消す操作はありません", size: 28) }
        redoStack.append(lastState)
        restore(state)
        showHUD("取り消しました", size: 28)
    }

    @objc func redo(_ sender: Any?) {
        if let text = window?.firstResponder as? NSText {
            text.undoManager?.redo()
            return
        }
        guard let state = redoStack.popLast() else { return showHUD("やり直す操作はありません", size: 28) }
        undoStack.append(lastState)
        restore(state)
        showHUD("やり直しました", size: 28)
    }

    @objc func deleteCurrentCue() {
        focusPlayer()
        guard let i = cueIndex(at: now) else { return showHUD("ここに字幕はありません", size: 28) }
        cues.remove(at: i)
        showHUD("字幕を削除（⌘Zで戻す）", size: 28)
        cuesChanged()
    }

    @objc func deleteCurrentChapter() {
        focusPlayer()
        guard let i = chapterIndex(at: now) else { return showHUD("ここにチャプターはありません", size: 28) }
        let removed = name(i)
        chapters.remove(at: i)
        showHUD("「\(removed)」を削除（⌘Zで戻す）", size: 24)
        chaptersChanged()
    }

    @objc func deleteAllCues() {
        focusPlayer()
        guard !cues.isEmpty else { return showHUD("字幕がありません", size: 28) }
        let a = NSAlert()
        a.messageText = "字幕\(cues.count)件をすべて削除しますか？"
        a.informativeText = "この動画を閉じるまでは、⌘Zで元に戻せます。"
        a.addButton(withTitle: "すべて削除")
        a.addButton(withTitle: "キャンセル")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        cues.removeAll()
        pendingStart = nil
        cuesChanged()
    }

    // MARK: ファイルの共通処理

    private func alert(_ title: String, _ detail: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = detail
        a.runModal()
    }

    private func confirmReplace(_ what: String) -> Bool {
        let a = NSAlert()
        a.messageText = "\(what)を置き換えますか？"
        a.informativeText = "読み込んだ内容に入れ替わります。"
        a.addButton(withTitle: "置き換える")
        a.addButton(withTitle: "キャンセル")
        return a.runModal() == .alertFirstButtonReturn
    }

    private func askSave(suffix: String, note: String) -> URL? {
        let p = NSSavePanel()
        p.directoryURL = videoURL.deletingLastPathComponent()
        p.nameFieldStringValue = videoURL.deletingPathExtension().lastPathComponent + "." + suffix
        p.message = note
        return p.runModal() == .OK ? p.url : nil
    }

    private func askOpen(_ note: String) -> URL? {
        let p = NSOpenPanel()
        p.directoryURL = videoURL.deletingLastPathComponent()
        p.canChooseDirectories = false
        p.message = note
        return p.runModal() == .OK ? p.url : nil
    }

    private func write(_ text: String, to url: URL) {
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            showHUD("保存：" + url.lastPathComponent, size: 24)
        } catch {
            alert("保存できませんでした", error.localizedDescription)
        }
    }

    // MARK: 字幕

    private func focusPlayer() {
        commitEditing()
        window?.makeFirstResponder(self)
    }

    private func cueIndex(at t: Double) -> Int? {
        cues.lastIndex { $0.start <= t + 0.02 && t < $0.end }
    }

    private func updateSubtitle(_ t: Double) {
        let i = cueIndex(at: t)
        let id = i.map { cues[$0].id }
        if id != currentCue {
            currentCue = id
            selectCurrentCue()
        }
        var text = ""
        if editingCue != nil {
            text = editorField.stringValue
        } else if showSubtitles, let i = i {
            text = cues[i].text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        }
        if subtitleLabel.stringValue != text { subtitleLabel.stringValue = text }
        if subtitleBox.isHidden != text.isEmpty { subtitleBox.isHidden = text.isEmpty }
    }

    private func selectCurrentCue() {
        guard !cuePanel.isHidden else { return }
        if let id = currentCue, let i = cues.firstIndex(where: { $0.id == id }) {
            cueTable.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
            cueTable.scrollRowToVisible(i)
        } else {
            cueTable.deselectAll(nil)
        }
    }

    private func cuesReloaded() {
        cues.sort { $0.start < $1.start }
        cueTable.reloadData()
        cueEmpty.isHidden = !cues.isEmpty
        timeline.spans = cues.map { ($0.start, $0.end) }
        timeline.pending = pendingStart
        timeline.needsDisplay = true
        selectCurrentCue()
    }

    private func cuesChanged() {
        cuesReloaded()
        recordHistory()
        let text = TextFormat.srt(cues)
        if cueFile.write(text) {
            try? FileManager.default.removeItem(at: cueFallback)
            return
        }
        // 動画の横に書けない場所では、アプリの中に控えておく
        do {
            try FileManager.default.createDirectory(at: cueFallback.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: cueFallback, options: .atomic)
            showHUD("動画の横に保存できないためアプリ内に保存", size: 22)
        } catch {
            showHUD("字幕を保存できませんでした", size: 28)
        }
    }

    @objc func markCueStart() {
        focusPlayer()
        pendingStart = now
        timeline.pending = pendingStart
        timeline.needsDisplay = true
        showHUD("字幕の開始 " + timeText(now), size: 28)
        showBar()
    }

    @objc func markCueEnd() {
        focusPlayer()
        guard let start = pendingStart else {
            showHUD("先に I で開始位置を決めてください", size: 24)
            return
        }
        guard now > start + 0.2 else {
            showHUD("開始より後ろで O を押してください", size: 24)
            return
        }
        beginEdit(Cue(start: start, end: now, text: ""), isNew: true)
    }

    @objc func editCurrentCue() {
        if let i = cueIndex(at: now) {
            beginEdit(cues[i], isNew: false)
        } else {
            showHUD("ここに字幕はありません", size: 28)
        }
    }

    private func beginEdit(_ cue: Cue, isNew: Bool) {
        commitEditing()
        editingCue = cue
        editingIsNew = isNew
        resumeAfterEdit = playing
        editLoop = (a: cue.start, b: cue.end)
        editorField.stringValue = cue.text
        editorRange.stringValue = TextFormat.stamp(cue.start, ".") + " → " + TextFormat.stamp(cue.end, ".")
        editor.isHidden = false
        subtitleAboveBar?.isActive = false
        subtitleAboveEditor?.isActive = true
        window?.makeFirstResponder(editorField)
        editorField.currentEditor()?.selectedRange = NSRange(location: (cue.text as NSString).length, length: 0)
        seek(to: cue.start)
        playing = true
        applyRate()
    }

    /// 入力途中の字幕があれば確定する（ウインドウを閉じるときにも呼ばれる）
    func commitEditing() {
        if editingCue != nil { endEdit(save: true) }
    }

    private func endEdit(save: Bool) {
        guard var cue = editingCue else { return }
        window?.makeFirstResponder(self)      // 変換中の文字も確定させてから読む
        let text = TextFormat.clean(editorField.stringValue)
        editingCue = nil
        editLoop = nil
        editor.isHidden = true
        subtitleAboveEditor?.isActive = false
        subtitleAboveBar?.isActive = true
        playing = resumeAfterEdit
        if editingIsNew { seek(to: cue.end) }
        applyRate()

        guard save, !text.isEmpty, text != cue.text else { return }
        cue.text = text
        if let i = cues.firstIndex(where: { $0.id == cue.id }) {
            cues[i] = cue
        } else {
            cues.append(cue)
            pendingStart = cue.end      // 続けて O を押せば、すぐ次の字幕になる
        }
        cuesChanged()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            endEdit(save: true)
        case #selector(NSResponder.insertLineBreak(_:)):
            textView.insertNewlineIgnoringFieldEditor(nil)
        case #selector(NSResponder.insertTab(_:)):
            togglePlay()
        case #selector(NSResponder.insertBacktab(_:)):
            break
        case #selector(NSResponder.cancelOperation(_:)):
            endEdit(save: false)
        default:
            return false
        }
        return true
    }

    private func moveEdge(of i: Int, start: Bool) {
        let t = now
        if start {
            guard t < cues[i].end - 0.1 else { return showHUD("終了より前の位置で", size: 28) }
            cues[i].start = t
        } else {
            guard t > cues[i].start + 0.1 else { return showHUD("開始より後ろの位置で", size: 28) }
            cues[i].end = t
        }
        cuesChanged()
        showHUD((start ? "開始 " : "終了 ") + timeText(t), size: 28)
    }

    // 終了を後ろへ延ばせるよう、字幕が消えた直後は直前の字幕を対象にする
    private func moveCurrentEdge(start: Bool) {
        let t = now
        let target = cueIndex(at: t)
            ?? (start ? cues.firstIndex(where: { $0.start > t }) : cues.lastIndex(where: { $0.end <= t }))
        guard let i = target else { return showHUD("字幕がありません", size: 28) }
        moveEdge(of: i, start: start)
    }

    @objc func toggleCuePanel() {
        focusPlayer()
        cuePanel.isHidden.toggle()
        selectCurrentCue()
        showBar()
    }

    @objc func toggleSubtitles() {
        showSubtitles.toggle()
        showHUD(showSubtitles ? "字幕あり" : "字幕なし", size: 36)
    }

    @objc func exportCues() {
        focusPlayer()
        guard !cues.isEmpty else { return showHUD("字幕がありません", size: 28) }
        guard let url = askSave(suffix: "vtt", note: "末尾を .srt にするとSRT、.vtt にするとWebVTTで書き出します。") else { return }
        write(url.pathExtension.lowercased() == "vtt" ? TextFormat.vtt(cues) : TextFormat.srt(cues), to: url)
    }

    @objc func importCues() {
        focusPlayer()
        if let url = askOpen("字幕ファイル（.srt / .vtt）を選んでください") { loadCueFile(from: url) }
    }

    private func loadCueFile(from url: URL) {
        focusPlayer()
        let found = TextFormat.cues(TextFormat.read(url) ?? "")
        guard !found.isEmpty else {
            alert("字幕を読み取れませんでした", "SRTまたはWebVTT形式のファイルを選んでください。")
            return
        }
        guard cues.isEmpty || confirmReplace("いまの字幕\(cues.count)件") else { return }
        cues = found
        cuesChanged()
        showHUD("字幕 \(found.count)件", size: 28)
    }

    // 一覧表
    func numberOfRows(in tableView: NSTableView) -> Int { cues.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard cues.indices.contains(row) else { return nil }
        let c = cues[row]
        let cell = NSView()
        let time = NSTextField(labelWithString: timeText(c.start) + " – " + timeText(c.end))
        time.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        time.textColor = NSColor.white.withAlphaComponent(0.7)
        let body = NSTextField(wrappingLabelWithString: c.text)
        body.font = .systemFont(ofSize: 12)
        body.textColor = .white
        body.isSelectable = false
        body.maximumNumberOfLines = 2
        body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [time, body] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(v)
            v.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4).isActive = true
            v.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4).isActive = true
        }
        time.topAnchor.constraint(equalTo: cell.topAnchor, constant: 3).isActive = true
        body.topAnchor.constraint(equalTo: time.bottomAnchor, constant: 1).isActive = true
        return cell
    }

    private var clickedCue: Int? {
        cues.indices.contains(cueTable.clickedRow) ? cueTable.clickedRow : nil
    }

    @objc private func cueClicked() {
        guard let i = clickedCue else { return }
        let id = cues[i].id
        focusPlayer()
        guard let n = cues.firstIndex(where: { $0.id == id }) else { return }
        clearLoop(ifOutside: cues[n].start)
        seek(to: cues[n].start)
        showBar()
    }
    @objc private func cueDoubleClicked() { cueMenuEdit() }
    @objc private func cueMenuEdit() {
        guard let i = clickedCue else { return }
        let id = cues[i].id
        commitEditing()
        if let c = cues.first(where: { $0.id == id }) { beginEdit(c, isNew: false) }
    }
    @objc private func cueMenuStart() {
        if let i = clickedCue { moveEdge(of: i, start: true) }
    }
    @objc private func cueMenuEnd() {
        if let i = clickedCue { moveEdge(of: i, start: false) }
    }
    @objc private func cueMenuDelete() {
        guard let i = clickedCue else { return }
        let id = cues[i].id
        if editingCue?.id == id { endEdit(save: false) }
        cues.removeAll { $0.id == id }
        cuesChanged()
    }

    @objc func copyChapters() {
        guard !chapters.isEmpty else { return noChapters() }
        var lines = chapters.indices.map { timeText(chapters[$0].time) + " " + name($0) }
        if chapters[0].time >= 1 { lines.insert("0:00 はじめ", at: 0) }   // YouTubeは0:00始まりが必須
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        showHUD("コピーしました", size: 28)
    }

    @objc func toggleMirror() {
        video.mirrored.toggle()
        mirrorButton.contentTintColor = video.mirrored ? .systemOrange : .white
        showHUD(video.mirrored ? "反転" : "反転なし")
    }

    private func changeVolume(_ d: Float) {
        player.isMuted = false
        player.volume = min(max(((player.volume + d) * 20).rounded() / 20, 0), 1)
        showHUD("音量 \(Int((player.volume * 100).rounded()))")
    }

    private func toggleMute() {
        player.isMuted.toggle()
        showHUD(player.isMuted ? "消音" : "音あり")
    }

    @objc func toggleFull() { window?.toggleFullScreen(nil) }
    @objc func toggleHelp() { AppDelegate.shared.toggleShortcuts() }

    // MARK: キーボード

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .option && (event.keyCode == 123 || event.keyCode == 124) {
            jumpWithHUD(event.keyCode == 123 ? -2 : 2)
            return
        }
        if !modifiers.subtracting(.shift).isEmpty {
            super.keyDown(with: event)
            return
        }
        let shift = event.modifierFlags.contains(.shift)

        switch event.keyCode {
        case 49: // スペース
            if event.isARepeat || spaceDown { return }
            spaceDown = true
            let t = Timer(timeInterval: 0.28, target: self, selector: #selector(beginBoost), userInfo: nil, repeats: false)
            RunLoop.main.add(t, forMode: .common)
            holdTimer = t
            return
        case 123: jumpWithHUD(shift ? -1 : -5); return
        case 124: jumpWithHUD(shift ? 1 : 5); return
        case 125: changeVolume(-0.05); return
        case 126: changeVolume(0.05); return
        case 51, 117: // delete
            if !event.isARepeat { if shift { deleteCurrentChapter() } else { deleteCurrentCue() } }
            return
        case 53: // esc
            if window?.styleMask.contains(.fullScreen) == true {
                toggleFull()
            }
            return
        default: break
        }

        switch (event.charactersIgnoringModifiers ?? "").lowercased() {
        case "1": setSpeed(1)
        case "2": setSpeed(2)
        case "3": setSpeed(3)
        case "4": setSpeed(4)
        case "5": setSpeed(0.5)
        case "[": slower()
        case "]": faster()
        case "z": normalOrLast()
        case ",": stepFrame(-1)
        case ".": stepFrame(1)
        case "a": markA()
        case "b": markB()
        case "x": clearAB()
        case "c": if !event.isARepeat { addChapter() }
        case "n": nextChapter()
        case "p": previousChapter()
        case "l": if !event.isARepeat { toggleChapters() }
        case "k": if !event.isARepeat { repeatCurrentChapter() }
        case "i": if shift { moveCurrentEdge(start: true) } else { markCueStart() }
        case "o": if shift { moveCurrentEdge(start: false) } else { markCueEnd() }
        case "e": if !event.isARepeat { editCurrentCue() }
        case "t": if !event.isARepeat { toggleCuePanel() }
        case "v": if !event.isARepeat { toggleSubtitles() }
        case "r": if !event.isARepeat { toggleMirror() }
        case "m": if !event.isARepeat { toggleMute() }
        case "f": if !event.isARepeat { toggleFull() }
        case "?", "/": if !event.isARepeat { toggleHelp() }
        default: super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { releaseSpace(toggle: true) } else { super.keyUp(with: event) }
    }

    // MARK: トラックパッド

    override func scrollWheel(with event: NSEvent) {
        // 「ナチュラルなスクロール」の設定によらず、指の向きに合わせる
        let inverted = event.isDirectionInvertedFromDevice
        let up = inverted ? -event.scrollingDeltaY : event.scrollingDeltaY
        let right = inverted ? event.scrollingDeltaX : -event.scrollingDeltaX

        guard event.hasPreciseScrollingDeltas else { // 普通のマウスホイール
            if up > 0 { faster() } else if up < 0 { slower() }
            return
        }
        guard event.momentumPhase.isEmpty else { return } // 惰性では動かさない

        if event.phase.contains(.mayBegin) || event.phase.contains(.began) {
            axis = .undecided
            scrollX = 0
            scrollY = 0
        }
        scrollX += right
        scrollY += up

        if axis == .undecided && max(abs(scrollX), abs(scrollY)) > 8 {
            axis = abs(scrollX) > abs(scrollY) ? .seek : .speed
            scrollX = 0
            scrollY = 0
        }
        switch axis {
        case .undecided: break
        case .speed:
            while scrollY >= 22 { scrollY -= 22; faster() }
            while scrollY <= -22 { scrollY += 22; slower() }
        case .seek:
            if right != 0 { jump(Double(right) * 0.05) }
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { axis = .undecided }
    }

    // MARK: マウス

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        mouseInBar = bar.frame.contains(convert(event.locationInWindow, from: nil))
        showBar()
    }
    override func mouseExited(with event: NSEvent) { mouseInBar = false }

    override func mouseDown(with event: NSEvent) {
        if editingCue == nil { window?.makeFirstResponder(self) }
        dragged = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard !dragged else { return }
        dragged = true
        window?.performDrag(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        guard !dragged else { return }
        togglePlay()                                  // クリックで再生／停止
        if event.clickCount == 2 { toggleFull() }     // ダブルクリックで全画面
    }

    // MARK: ドラッグ＆ドロップ

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        for url in urls {
            switch url.pathExtension.lowercased() {
            case "srt", "vtt": DispatchQueue.main.async { self.loadCueFile(from: url) }
            case "txt": DispatchQueue.main.async { self.loadChapterFile(from: url) }
            default: AppDelegate.shared.open(url)
            }
        }
        return !urls.isEmpty
    }
}

// MARK: - ウインドウ

@MainActor
final class PlayerWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let view: PlayerView
    private let onClose: (PlayerWindow) -> Void

    init(url: URL, asset: AVURLAsset, duration: Double, size: CGSize,
         chapters: [Chapter], store: ChapterStore, cues: [Cue], onClose: @escaping (PlayerWindow) -> Void) {
        self.onClose = onClose
        view = PlayerView(asset: asset, duration: duration, chapters: chapters, store: store,
                          video: url, cues: cues)

        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        let scale = min(1, screen.width * 0.85 / size.width, screen.height * 0.85 / size.height)
        let content = NSSize(width: max((size.width * scale).rounded(), 680),
                             height: max((size.height * scale).rounded(), 420))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: content),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()

        window.isReleasedWhenClosed = false
        window.title = url.lastPathComponent
        window.representedURL = url
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentView = view
        window.contentMinSize = NSSize(width: 680, height: 420)
        window.setContentSize(content)
        window.delegate = self
        window.center()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        view.start()
    }

    func commitEditing() { view.commitEditing() }

    func windowDidResignKey(_ notification: Notification) { view.releaseSpace(toggle: false) }

    func windowWillClose(_ notification: Notification) {
        view.shutdown()
        onClose(self)
    }
}

// MARK: - ショートカットキー一覧

/// 動画の操作を続けたまま見られる、小さな別ウインドウ
@MainActor
final class ShortcutWindow {
    static let shared = ShortcutWindow()
    private var panel: NSPanel?

    private typealias Section = (title: String, rows: [(keys: String, action: String)])

    private let left: [Section] = [
        ("再生", [
            ("スペース", "再生／停止"),
            ("スペース長押し", "押している間だけ倍速"),
            ("← →", "5秒戻る／進む"),
            ("⇧ ← →", "1秒戻る／進む"),
            ("⌥ ← →", "2秒戻る／進む"),
            (",  .", "1コマ戻る／進む"),
        ]),
        ("速度", [
            ("1  2  3  4", "等速・2倍・3倍・4倍"),
            ("5", "0.5倍"),
            ("[  ]", "0.1倍ずつ遅く／速く"),
            ("Z", "等速と直前の速度を切り替え"),
        ]),
        ("リピート", [
            ("A  B", "開始点／終了点"),
            ("X", "解除"),
        ]),
        ("画面と音", [
            ("F", "全画面"),
            ("R", "左右反転"),
            ("↑ ↓", "音量"),
            ("M", "消音"),
        ]),
    ]

    private let right: [Section] = [
        ("チャプター", [
            ("C", "いまの位置に追加"),
            ("L", "一覧"),
            ("P  N", "前／次へ"),
            ("K", "いまのチャプターをリピート"),
            ("⇧ Delete", "いまのチャプターを削除"),
            ("⌘ S", "動画の横にファイル保存"),
        ]),
        ("字幕", [
            ("I  O", "開始／終了（続けて入力）"),
            ("E", "いまの字幕を編集"),
            ("⇧ I  ⇧ O", "開始／終了を直す"),
            ("Delete", "いまの字幕を削除"),
            ("⌥ ⌘ Delete", "すべて削除"),
            ("T  V", "一覧／表示の切り替え"),
            ("⌘ E  ⇧ ⌘ O", "書き出し／読み込み"),
        ]),
        ("字幕の入力中", [
            ("Return", "保存"),
            ("⌥ Return", "改行"),
            ("Tab", "停止／再生"),
            ("Esc", "取り消し"),
        ]),
        ("全体", [
            ("⌘ Z  ⇧ ⌘ Z", "字幕・チャプターの取り消し／やり直し"),
            ("⌘ O", "動画を開く"),
            ("?", "この一覧"),
        ]),
    ]

    func toggle() {
        let p = panel ?? make()
        panel = p
        if p.isVisible { p.orderOut(nil) } else { p.orderFront(nil) }
    }

    private func make() -> NSPanel {
        let columns = NSStackView(views: [column(left), column(right)])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.spacing = 36
        let note = NSTextField(labelWithString: "トラックパッド：2本指の上下で速度、左右で早送り・巻き戻し")
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        let all = NSStackView(views: [columns, note])
        all.orientation = .vertical
        all.alignment = .leading
        all.spacing = 18
        all.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)

        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 560),
                        styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.title = "ショートカットキー"
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        p.contentView = all
        p.setContentSize(all.fittingSize)
        p.center()
        return p
    }

    private func column(_ sections: [Section]) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for s in sections {
            let title = NSTextField(labelWithString: s.title)
            title.font = .systemFont(ofSize: 13, weight: .bold)
            title.textColor = .systemOrange
            if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(16, after: last) }
            stack.addArrangedSubview(title)
            for r in s.rows {
                let keys = NSTextField(labelWithString: r.keys)
                keys.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
                keys.widthAnchor.constraint(equalToConstant: 112).isActive = true
                let action = NSTextField(labelWithString: r.action)
                action.font = .systemFont(ofSize: 13)
                let row = NSStackView(views: [keys, action])
                row.orientation = .horizontal
                row.spacing = 10
                stack.addArrangedSubview(row)
            }
        }
        return stack
    }
}

// MARK: - アプリ

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let shared = AppDelegate()
    private var windows: [PlayerWindow] = []
    private var loading = 0

    func applicationWillFinishLaunching(_ notification: Notification) { buildMenu() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.windows.isEmpty && self.loading == 0 { self.openPanel() }
        }
    }

    // Finderのダブルクリックはここに届く
    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach { open($0) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if windows.isEmpty && loading == 0 { openPanel() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        for w in windows { w.commitEditing() }
    }

    @objc func toggleShortcuts() { ShortcutWindow.shared.toggle() }

    @objc func openPanel() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.message = "再生する動画を選んでください"
        if p.runModal() == .OK { p.urls.forEach { open($0) } }
    }

    func open(_ url: URL) {
        loading += 1
        Task { @MainActor in
            await self.load(url)
            self.loading -= 1
            self.quitIfIdle()
        }
    }

    private func load(_ url: URL) async {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        do {
            let playable = try await asset.load(.isPlayable)
            guard playable else {
                fail(url)
                return
            }
            let length = try await asset.load(.duration).seconds
            var size = CGSize(width: 640, height: 360)
            if let track = try await asset.loadTracks(withMediaType: .video).first {
                let natural = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let r = CGRect(origin: .zero, size: natural).applying(transform)
                if r.width > 0 && r.height > 0 { size = r.size }
            }
            let store = ChapterStore(video: url)
            let chapters: [Chapter]
            let chapterFile = Sidecar(video: url, suffix: "chapters.txt")
            let fromFile = TextFormat.chapters(TextFormat.read(chapterFile.url) ?? "")
            if !fromFile.isEmpty {
                chapters = fromFile
            } else if let saved = store.load() {
                chapters = saved
            } else {
                chapters = await embeddedChapters(asset)
            }
            let cueText = TextFormat.read(Sidecar(video: url, suffix: "srt").url)
                ?? TextFormat.read(PlayerView.fallback(for: store))
            let w = PlayerWindow(url: url, asset: asset, duration: length.isFinite ? length : 0, size: size,
                                 chapters: chapters, store: store, cues: TextFormat.cues(cueText ?? "")) { [weak self] closed in
                // 閉じる処理が終わってから手放す
                DispatchQueue.main.async { [weak self] in
                    self?.windows.removeAll { $0 === closed }
                    self?.quitIfIdle()
                }
            }
            if let last = windows.last?.window {
                let f = last.frame
                w.window.setFrameOrigin(NSPoint(x: f.minX + 24, y: f.maxY - w.window.frame.height - 24))
            }
            windows.append(w)
            w.show()
            NSApp.activate(ignoringOtherApps: true)
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        } catch {
            fail(url)
        }
    }

    // 動画に最初から入っているチャプター
    private func embeddedChapters(_ asset: AVURLAsset) async -> [Chapter] {
        guard let groups = try? await asset.loadChapterMetadataGroups(
            bestMatchingPreferredLanguages: Locale.preferredLanguages) else { return [] }
        var result: [Chapter] = []
        for g in groups {
            let t = g.timeRange.start.seconds
            guard t.isFinite else { continue }
            let items = AVMetadataItem.metadataItems(from: g.items, filteredByIdentifier: .commonIdentifierTitle)
            var title = ""
            if let item = items.first, let loaded = try? await item.load(.stringValue) { title = loaded }
            result.append(Chapter(time: t, title: title))
        }
        return result
    }

    private func fail(_ url: URL) {
        let a = NSAlert()
        a.messageText = "「\(url.lastPathComponent)」を再生できません"
        a.informativeText = "Macが標準で対応していない形式か、ファイルが壊れている可能性があります。mp4・mov・m4vなどの動画を選んでください。"
        a.runModal()
    }

    private func quitIfIdle() {
        if windows.isEmpty && loading == 0 { NSApp.terminate(nil) }
    }

    private func buildMenu() {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach { m.addItem($0) }
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = m
            main.addItem(holder)
        }
        func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
            NSMenuItem(title: title, action: action, keyEquivalent: key)
        }
        let openItem = item("開く…", #selector(openPanel), "o")
        openItem.target = self
        let full = item("全画面（F）", #selector(NSWindow.toggleFullScreen(_:)), "f")
        full.keyEquivalentModifierMask = [.command, .control]

        let deleteAll = item("字幕をすべて削除…", #selector(PlayerView.deleteAllCues), "\u{8}")
        deleteAll.keyEquivalentModifierMask = [.command, .option]
        let shortcuts = item("ショートカットキー一覧（?）", #selector(toggleShortcuts), "/")
        shortcuts.target = self

        menu("Hayami", [
            item("Hayamiについて", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Hayamiを隠す", #selector(NSApplication.hide(_:)), "h"),
            .separator(),
            item("Hayamiを終了", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("ファイル", [openItem, item("閉じる", #selector(NSWindow.performClose(_:)), "w")])
        menu("編集", [
            item("取り消す", #selector(PlayerView.undo(_:)), "z"),
            item("やり直す", #selector(PlayerView.redo(_:)), "Z"),
            .separator(),
            item("カット", #selector(NSText.cut(_:)), "x"),
            item("コピー", #selector(NSText.copy(_:)), "c"),
            item("ペースト", #selector(NSText.paste(_:)), "v"),
            item("すべてを選択", #selector(NSText.selectAll(_:)), "a"),
        ])
        menu("再生", [
            item("再生／一時停止（スペース）", #selector(PlayerView.togglePlay)),
            .separator(),
            item("速く（]）", #selector(PlayerView.faster)),
            item("遅く（[）", #selector(PlayerView.slower)),
            item("等速と直前の速度を切り替え（Z）", #selector(PlayerView.normalOrLast)),
            .separator(),
            item("1秒戻る（⇧←）", #selector(PlayerView.back1)),
            item("1秒進む（⇧→）", #selector(PlayerView.forward1)),
            item("2秒戻る（⌥←）", #selector(PlayerView.back2)),
            item("2秒進む（⌥→）", #selector(PlayerView.forward2)),
            .separator(),
            item("リピート開始点（A）", #selector(PlayerView.markA)),
            item("リピート終了点（B）", #selector(PlayerView.markB)),
            item("リピート解除（X）", #selector(PlayerView.clearAB)),
            .separator(),
            item("左右反転（R）", #selector(PlayerView.toggleMirror)),
        ])
        menu("チャプター", [
            item("いまの位置に追加（C）", #selector(PlayerView.addChapter)),
            item("一覧（L）", #selector(PlayerView.toggleChapters)),
            .separator(),
            item("前のチャプター（P）", #selector(PlayerView.previousChapter)),
            item("次のチャプター（N）", #selector(PlayerView.nextChapter)),
            item("いまのチャプターをリピート（K）", #selector(PlayerView.repeatCurrentChapter)),
            .separator(),
            item("いまのチャプターを削除（⇧Delete）", #selector(PlayerView.deleteCurrentChapter)),
            .separator(),
            item("動画と同じ場所にファイルとして保存", #selector(PlayerView.saveChapterFile), "s"),
            item("別の場所に書き出す…", #selector(PlayerView.exportChapters)),
            item("ファイルから読み込む…", #selector(PlayerView.importChapters)),
            item("一覧を文字でコピー", #selector(PlayerView.copyChapters)),
        ])
        menu("字幕", [
            item("開始位置を決める（I）", #selector(PlayerView.markCueStart)),
            item("終了位置を決めて入力（O）", #selector(PlayerView.markCueEnd)),
            item("いまの字幕を編集（E）", #selector(PlayerView.editCurrentCue)),
            item("いまの字幕を削除（Delete）", #selector(PlayerView.deleteCurrentCue)),
            deleteAll,
            .separator(),
            item("一覧（T）", #selector(PlayerView.toggleCuePanel)),
            item("表示／非表示（V）", #selector(PlayerView.toggleSubtitles)),
            .separator(),
            item("別の場所・形式に書き出す…", #selector(PlayerView.exportCues), "e"),
            item("ファイルから読み込む…", #selector(PlayerView.importCues), "O"),
        ])
        menu("ウインドウ", [item("しまう", #selector(NSWindow.performMiniaturize(_:)), "m"), full])
        menu("ヘルプ", [shortcuts])
        NSApp.mainMenu = main
    }
}

@main
@MainActor
enum Main {
    static func main() {
        let app = NSApplication.shared
        app.delegate = AppDelegate.shared
        app.setActivationPolicy(.regular)
        app.run()
    }
}
