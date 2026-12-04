import AppKit
import PDFKit
import UniformTypeIdentifiers
import WebKit

private let cp949 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue)))
let isSelfTest = CommandLine.arguments.contains("--selftest")

struct AppState: Codable {
    var tabs: [String] = []
    var selected = 0
    var extraFolders: [String] = []
    var syntax: [String: String] = [:]   // 사용자가 직접 고른 문법 (경로 → 이름)
    var sidebar = false
    var terminal = false
    var notesDir: String?
    var notesDirChosen: Bool?             // 사용자가 직접 골랐는지 (이전 버전의 자동 지정은 다시 물음)
    var editorFontSize: Double?
    var sidebarWidth: Double?
    var downloadsAdded: Bool?
    var editorLayout: PaneNode?           // 에디터 분할 트리 (분할 안 했으면 nil)
    var termBookmarks: [TermBookmark]?    // 터미널 폴더 목록
    var termListVisible: Bool?
    var termListWidth: Double?
    var activePane: Int?
    var editorHidden: Bool?

    static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("KNoteTerm/state.json")
    static func load() -> AppState {
        (try? JSONDecoder().decode(AppState.self, from: Data(contentsOf: file))) ?? AppState()
    }
    func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
    }
}

/// 에디터 분할 트리 저장용: 분할(vertical + 자식 2) 또는 칸(탭 목록)
struct PaneNode: Codable {
    var vertical: Bool?
    var children: [PaneNode]?
    var tabs: [String]?
    var selected: Int?
    var firstLeaf: PaneNode { children?.first?.firstLeaf ?? self }
}

final class Doc {
    enum Media { case pdf, image }

    var url: URL   // 탐색기에서 이름 변경 시 갱신
    let storage: NSTextStorage
    let undo = UndoManager()
    let encoding: String.Encoding
    /// nil = 텍스트 메모, 그 외 = 읽기 전용 뷰어 (편집·저장·빈 파일 삭제 대상 아님)
    let media: Media?
    var syntax: Syntax
    var dirty = false
    var saveError: String?
    var sel = NSRange(location: 0, length: 0)
    var preview = false   // 마크다운 미리보기로 보는 중
    var stats: (lines: Int, chars: Int)?   // 상태바 줄 수·글자 수 캐시 (내용이 바뀌면 nil)
    var canPreview: Bool { media == nil && syntax.name == "Markdown" }

    init?(url: URL, syntax: Syntax?) {
        self.url = url
        self.syntax = syntax ?? Syntax.detect(url)
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        if type?.conforms(to: .pdf) == true, PDFDocument(url: url) != nil {
            media = .pdf; encoding = .utf8; storage = NSTextStorage(); return
        }
        if type?.conforms(to: .image) == true, NSImage(contentsOf: url) != nil {
            media = .image; encoding = .utf8; storage = NSTextStorage(); return
        }
        media = nil
        guard let data = try? Data(contentsOf: url), !data.contains(0) else { return nil } // NUL 포함 = 바이너리
        if let s = String(data: data, encoding: .utf8) { encoding = .utf8; storage = NSTextStorage(string: s) }
        else if let s = String(data: data, encoding: cp949) { encoding = cp949; storage = NSTextStorage(string: s) }
        else { return nil }
    }

    func save() {
        guard dirty, media == nil else { return }
        do {
            // 심볼릭 링크(dotfiles 등)는 링크를 파일로 덮지 않도록 실제 대상에 쓴다
            try storage.string.write(to: url.resolvingSymlinksInPath(), atomically: true, encoding: encoding)
            dirty = false
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}

/// 파일 URL 드롭 시 절대경로를 텍스트로 삽입
final class EditorView: NSTextView {
    var onExternalDrop: (([URL]) -> Void)?
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { super.acceptableDragTypes + [.fileURL] }

    /// 현재 줄 사각형 (선택 중이면 nil). 줄 끝 커서가 아니면 문서 전체 배치를 강제하지 않음
    private func currentLineRect() -> NSRect? {
        guard selectedRange().length == 0, let lm = layoutManager, let tc = textContainer else { return nil }
        let loc = selectedRange().location, len = (string as NSString).length
        var line: NSRect
        if loc >= len { lm.ensureLayout(for: tc) }
        if loc >= len, !lm.extraLineFragmentRect.isEmpty {
            line = lm.extraLineFragmentRect
        } else {
            line = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: min(loc, max(0, len - 1))), effectiveRange: nil)
        }
        line.origin.y += textContainerOrigin.y
        line.origin.x = 0
        line.size.width = bounds.width
        return line
    }

    /// 선택이 바뀌면 이전 줄·새 줄만 다시 그림 (화면 전체를 다시 그리면 드래그가 버벅임)
    private var litLine: NSRect?
    func refreshLineHighlight() {
        // 편집 처리 도중(다른 칸 선택 보정)엔 배치를 건드리면 안 됨 → 화면 전체로 대체
        guard textStorage?.editedMask.isEmpty ?? true else { setNeedsDisplay(visibleRect); litLine = nil; return }
        let new = currentLineRect()
        guard new != litLine else { return }
        if let o = litLine { setNeedsDisplay(o) }
        if let n = new { setNeedsDisplay(n) }
        litLine = new
    }

    /// 현재 줄 강조 (CotEditor Anura lineHighlight)
    private func drawLineHighlight(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let line = currentLineRect(), line.intersects(rect) else { return }
        Theme.lineHighlight.setFill()
        line.fill()
    }

    /// 첫 줄 위 여백의 작은 글씨 (마크다운 마지막 수정 일시). 본문 글자와 겹치지 않게 위쪽 여백에 그림
    var dateText: String?
    override func drawBackground(in rect: NSRect) {
        drawLineHighlight(in: rect)
        guard let t = dateText else { return }
        let a: [NSAttributedString.Key: Any] = [.font: Theme.ui(10), .foregroundColor: Theme.fgSubtle]
        let size = (t as NSString).size(withAttributes: a)
        (t as NSString).draw(at: NSPoint(x: bounds.width - size.width - 14, y: max(1, (textContainerOrigin.y - size.height) / 2)), withAttributes: a)
    }

    /// 마크다운: 엔터 = 들여쓰기 유지 + 목록 기호 이어 쓰기 (빈 항목에서 엔터 = 기호 지움). 그 외 문서도 들여쓰기는 유지
    var markdown = false
    override func insertNewline(_ sender: Any?) {
        let s = string as NSString, r = selectedRange()
        guard !hasMarkedText(), r.location <= s.length else { return super.insertNewline(sender) }
        let start = s.lineRange(for: NSRange(location: r.location, length: 0)).location
        let head = s.substring(with: NSRange(location: start, length: r.location - start))
        var prefix = String(head.prefix { $0 == " " || $0 == "\t" })
        if markdown, let m = head.wholeMatch(of: /([ \t]*)([-*+]|(\d+)([.)]))([ \t]+)(\[[ xX]\][ \t]+)?(.*)/) {
            if m.7.isEmpty {
                insertText("", replacementRange: NSRange(location: start, length: r.location - start))
                return
            }
            let marker = m.3.flatMap { Int($0) }.map { "\($0 + 1)\(m.4 ?? ".")" } ?? String(m.2)
            prefix = String(m.1) + marker + String(m.5) + (m.6 == nil ? "" : "[ ] ")
        }
        insertText("\n" + prefix, replacementRange: r)
    }

    /// 마크다운 목록 줄에서 ⇥ / ⇧⇥ = 항목 들여쓰기 / 내어쓰기 (공백 4칸)
    private var listLineStart: Int? {
        let s = string as NSString, r = selectedRange()
        guard markdown, !hasMarkedText(), r.location <= s.length else { return nil }
        let lr = s.lineRange(for: r)
        return s.substring(with: lr).firstMatch(of: /^[ \t]*([-*+]|\d+[.)])[ \t]/) == nil ? nil : lr.location
    }
    override func insertTab(_ sender: Any?) {
        guard let start = listLineStart else { return super.insertTab(sender) }
        let r = selectedRange()
        insertText("    ", replacementRange: NSRange(location: start, length: 0))
        setSelectedRange(NSRange(location: r.location + 4, length: r.length))
    }
    override func insertBacktab(_ sender: Any?) {
        guard let start = listLineStart else { return super.insertBacktab(sender) }
        let s = string as NSString, r = selectedRange()
        var n = 0
        while n < 4, start + n < s.length, s.character(at: start + n) == 32 { n += 1 }
        if n == 0, start < s.length, s.character(at: start) == 9 { n = 1 }
        guard n > 0 else { return }
        insertText("", replacementRange: NSRange(location: start, length: n))
        setSelectedRange(NSRange(location: max(start, r.location - n), length: r.length))
    }

    /// ⌘⌫: 줄 앞부분 삭제. 이미 줄 맨 앞(지울 게 없음)이면 그 줄 자체를 지움 (앞 줄바꿈 삭제)
    override func deleteToBeginningOfLine(_ sender: Any?) {
        let r = selectedRange(), s = string as NSString
        if r.length == 0, r.location > 0, s.lineRange(for: NSRange(location: r.location, length: 0)).location == r.location {
            deleteBackward(sender)
        } else {
            super.deleteToBeginningOfLine(sender)
        }
    }

    private func urls(_ s: NSDraggingInfo) -> [URL] {
        s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation {
        let op = super.draggingUpdated(s)
        return urls(s).isEmpty ? op : .copy
    }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        let list = urls(s)
        guard !list.isEmpty else { return super.performDragOperation(s) }
        // 앱 밖(Finder 등)에서 온 파일은 열기, 탐색기에서 끌어온 건 경로 삽입
        if s.draggingSource == nil, let onExternalDrop { onExternalDrop(list); return true }
        let text = dropText(list, shell: false)
        let at = NSRange(location: characterIndexForInsertion(at: convert(s.draggingLocation, from: nil)), length: 0)
        if shouldChangeText(in: at, replacementString: text) {
            textStorage?.replaceCharacters(in: at, with: text)
            didChangeText()
            setSelectedRange(NSRange(location: at.location + (text as NSString).length, length: 0))
        }
        window?.makeFirstResponder(self)
        return true
    }
}

/// 에디터 왼쪽 줄번호 (줄바꿈된 긴 줄은 첫 줄에만 번호, 현재 줄은 밝게)
final class LineNumberRuler: NSRulerView {
    var fontSize: CGFloat = 14 { didSet { updateWidth() } }
    private var font: NSFont { Theme.mono(max(9, fontSize - 3)) }

    init(_ scroll: NSScrollView, _ tv: NSTextView) {
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = tv
        clipsToBounds = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        updateWidth()
    }
    required init(coder: NSCoder) { fatalError() }

    @objc func redraw() { needsDisplay = true }

    func updateWidth() {
        let n = ((clientView as? NSTextView)?.string.utf16.lazy.filter { $0 == 10 }.count ?? 0) + 1
        let w = ceil(CGFloat(max(3, String(n).count)) * ("0" as NSString).size(withAttributes: [.font: font]).width) + 22
        if ruleThickness != w { ruleThickness = w }
        needsDisplay = true
    }

    override func draw(_ dirty: NSRect) {
        // macOS 14+ 는 clipsToBounds 기본 false → dirty 가 본문까지 넘어와 글자를 덮었음. 자기 영역만 칠함
        Theme.bg.setFill()
        dirty.intersection(bounds).fill()
        drawHashMarksAndLabels(in: dirty)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = clientView as? NSTextView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let s = tv.string as NSString, f = font
        let caret = s.lineRange(for: NSRange(location: min(tv.selectedRange().location, s.length), length: 0)).location
        func draw(_ n: Int, fragment: NSRect, baseline: CGFloat, current: Bool) {
            let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: current ? Theme.fg : Theme.fgSubtle]
            let str = "\(n)" as NSString, size = str.size(withAttributes: attrs)
            let y = convert(NSPoint(x: 0, y: fragment.minY + tv.textContainerOrigin.y + baseline), from: tv).y - f.ascender
            str.draw(at: NSPoint(x: ruleThickness - size.width - 10, y: y), withAttributes: attrs)
        }
        let glyphs = lm.glyphRange(forBoundingRect: tv.visibleRect, in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var line = s.substring(to: chars.location).utf16.lazy.filter { $0 == 10 }.count + 1
        var i = s.lineRange(for: NSRange(location: chars.location, length: 0)).location
        var lastBaseline: CGFloat?
        while i < s.length, i <= NSMaxRange(chars) {
            let g = lm.glyphIndexForCharacter(at: i)
            lastBaseline = lm.location(forGlyphAt: g).y
            draw(line, fragment: lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil), baseline: lm.location(forGlyphAt: g).y, current: i == caret)
            line += 1
            i = NSMaxRange(s.lineRange(for: NSRange(location: i, length: 0)))
        }
        // 마지막 빈 줄 (파일이 줄바꿈으로 끝나거나 비어 있을 때)
        let extra = lm.extraLineFragmentRect
        if !extra.isEmpty, i >= s.length {
            draw(line, fragment: extra, baseline: lastBaseline ?? extra.height * 0.72, current: caret == s.length)
        }
    }
}

/// 이미지 칸도 클릭/영역 이동으로 포커스를 받을 수 있게 (어느 분할 칸이 활성인지 판단용)
final class FocusableScrollView: NSScrollView {
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); super.mouseDown(with: e) }
}

/// 에디터 분할의 한 칸. 텍스트 / PDF / 이미지 / 마크다운 미리보기 뷰를 겹쳐 두고 문서 종류에 따라 하나만 보임
final class EditorPane: NSView {
    let textView = EditorView(usingTextLayoutManager: false)
    let textScroll = NSScrollView()
    let pdfView = PDFView()
    let imageScroll = FocusableScrollView()
    let imageView = NSImageView()
    let previewView = WKWebView()
    let ring = FocusRing()
    var ruler: LineNumberRuler!
    /// 이 칸의 탭들 (칸마다 따로)
    var docs: [Doc] = []
    /// 이 칸에 보이는 문서 (docs 가 소유)
    weak var doc: Doc?
    /// 분할했을 때만 보이는 칸 위 탭 바 (분할 전엔 헤더의 탭 바를 씀)
    let tabs = PillTabBar()
    private var tabStrip: NSView!
    private var bareTop: NSLayoutConstraint!, tabTop: NSLayoutConstraint!
    var showsTabs = false {
        didSet {
            tabStrip.isHidden = !showsTabs
            NSLayoutConstraint.deactivate([showsTabs ? bareTop : tabTop])
            NSLayoutConstraint.activate([showsTabs ? tabTop : bareTop])
        }
    }

    init() {
        super.init(frame: .zero)
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.backgroundColor = Theme.bg
        imageView.imageScaling = .scaleProportionallyDown
        imageView.frame = imageScroll.contentView.bounds
        imageView.autoresizingMask = [.width, .height]
        imageScroll.documentView = imageView
        imageScroll.allowsMagnification = true   // 트랙패드 핀치 확대
        imageScroll.maxMagnification = 8
        imageScroll.backgroundColor = Theme.bg
        imageScroll.automaticallyAdjustsContentInsets = false
        previewView.setValue(false, forKey: "drawsBackground") // 로딩 중 흰 화면 깜빡임 방지
        let content = NSView()
        for v in [textScroll, pdfView, imageScroll, previewView] as [NSView] { v.isHidden = v !== textScroll; content.pin(v) }
        let holder = NSView()
        holder.pin(tabs, insets: .init(top: 4, left: 8, bottom: 4, right: 8))
        tabStrip = column([holder, hairline()])
        tabStrip.isHidden = true
        for v in [tabStrip!, content] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            tabStrip.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ] + [tabStrip!, content].flatMap { [$0.leadingAnchor.constraint(equalTo: leadingAnchor), $0.trailingAnchor.constraint(equalTo: trailingAnchor)] })
        bareTop = content.topAnchor.constraint(equalTo: topAnchor)
        tabTop = content.topAnchor.constraint(equalTo: tabStrip.bottomAnchor)
        bareTop.isActive = true
        ring.attach(to: self)
    }
    required init?(coder: NSCoder) { fatalError() }

    private static let dateFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f }()

    /// 마크다운 메모 첫 줄 오른쪽: 마지막 수정 일시
    func updateDates() {
        var t: String?
        if let d = doc, d.media == nil, !d.preview, d.syntax.name == "Markdown",
           let m = try? d.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            t = "수정 \(Self.dateFmt.string(from: m))"
        }
        if t != textView.dateText { textView.dateText = t; textView.setNeedsDisplay(textView.visibleRect) }
    }

    /// 이 칸의 텍스트 뷰만 다른 문서로 옮김.
    /// replaceTextStorage 는 같은 문서를 보던 다른 칸까지 통째로 옮겨 버려서(같은 파일 분할 후 한쪽만 바꾸면 둘 다 바뀜) 직접 떼고 붙임
    func attach(_ storage: NSTextStorage) {
        guard let lm = textView.layoutManager, lm.textStorage !== storage else { return }
        lm.textStorage?.removeLayoutManager(lm)
        storage.addLayoutManager(lm)
    }
    var shownText: String { textView.string }

    /// 이 칸에서 키 입력을 받을 뷰
    var focusTarget: NSView {
        if doc?.preview == true { return previewView }
        switch doc?.media {
        case .pdf?: return pdfView
        case .image?: return imageScroll
        case nil: return textView
        }
    }
}

final class MainController: NSObject, NSTextViewDelegate, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    let window = AppWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
    let sidebar: Sidebar
    let terminal = TerminalArea()
    let editorTabs = PillTabBar()
    // 에디터 분할: 탭을 끌어 칸의 가장자리에 놓거나 탭 우클릭 메뉴로. 칸(최대 4)마다 탭 따로.
    // editorSplit(루트) 안에 칸 또는 2개짜리 ThinSplit 이 중첩 (터미널 분할과 같은 구조). panes = 화면 순서
    private var panes: [EditorPane] = []
    private var active = 0
    private let editorSplit = ThinSplit()
    private let editorBody = NSView(), dropOverlay = NSView()
    private var pane: EditorPane { panes[active] }
    var isSplit: Bool { panes.count > 1 }
    private let maxPanes = 4
    private var textView: EditorView { pane.textView }
    private var textScroll: NSScrollView { pane.textScroll }
    private var pdfView: PDFView { pane.pdfView }
    private var imageScroll: NSScrollView { pane.imageScroll }
    private var imageView: NSImageView { pane.imageView }
    private var previewView: WKWebView { pane.previewView }
    private var rulers: [LineNumberRuler] { panes.map(\.ruler) }
    private var editing: EditorView { textView }
    var editorText: EditorView { textView }
    var lineRulerWidth: CGFloat { rulers.first?.ruleThickness ?? 0 }
    var paneDocNames: [String] { panes.map { $0.doc?.url.lastPathComponent ?? "-" } }
    var paneTabNames: [[String]] { panes.map { $0.docs.map(\.url.lastPathComponent) } }
    var paneTexts: [String] { panes.map(\.shownText) }
    var dateText: String? { pane.textView.dateText }
    var activePane: Int { active }
    var editorSplitVertical: Bool { (editorSplit.subviews.first as? NSSplitView)?.isVertical ?? true }
    func debugActivate(_ i: Int) { activate(panes[i]) }
    /// 재실행 시 복원할 분할 상태 (창이 뜬 뒤 restoreLayout 에서 적용)
    private var pendingLayout: (node: PaneNode, active: Int)?
    private let syntaxPopup = NSPopUpButton()
    private let zoomLabel = NSButton(title: "100%", target: nil, action: nil)
    private var zoomBox: NSStackView!
    private let emptyView = NSView()
    private let previewBtn = IconButton("eye", "마크다운 미리보기 (⌘⇧P)", nil, #selector(togglePreview))
    let newBtn = IconButton("plus", "새 메모 (⌘T)", nil, #selector(newNote))
    private let statusLeft = label("", Theme.ui(11.5)), statusRight = label("", Theme.ui(11.5))
    private let mainSplit = ThinSplit(), rightSplit = ThinSplit()
    private var editorPane: NSView!
    private var headerRight: NSView!
    /// 에디터를 숨기면 같이 숨기는 상단 항목 (메모 탭, +, 미리보기, 분할, 문법)
    private var editorOnlyHeader: [NSView] = []
    private let termHeaderSlot: NSView = { let v = NSView(); v.isHidden = true; return v }()
    /// 헤더는 늘 한 줄: 에디터가 숨겨져 있고 창 헤더가 보이면 터미널 헤더를 창 헤더로 올림
    private func placeTerminalHeader() {
        let up = !editorVisible && headerVisible
        termHeaderSlot.isHidden = !up   // 비어 있을 때 에디터 탭 클릭을 가로채지 않게
        terminal.lendHeader(to: up ? termHeaderSlot : nil)
    }
    var editorHeaderVisible: Bool { editorOnlyHeader.contains { !$0.isHidden } }
    /// 활성 칸의 탭들
    private(set) var docs: [Doc] { get { pane.docs } set { pane.docs = newValue } }
    /// 활성 칸에 보이는 탭 번호 (-1 = 없음)
    private var cur: Int { pane.doc.flatMap { d in docs.firstIndex { $0 === d } } ?? -1 }
    private var state = AppState.load()
    private var notesDir: URL
    private var saveTimer: Timer?, hlTimer: Timer?
    private var tabsLeading: NSLayoutConstraint!
    private let maxSidebarFraction: CGFloat = 0.30
    private let minTabsX: CGFloat = 116          // 신호등 + 사이드바 버튼 오른쪽
    private var applyingSidebar = false
    private let rings = (sidebar: FocusRing(), editor: FocusRing(), terminal: FocusRing())

    private var doc: Doc? { docs.indices.contains(cur) ? docs[cur] : nil }
    private var editorSize: CGFloat { CGFloat(state.editorFontSize ?? 14) }
    private var baseAttrs: [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.lineHeightMultiple = 1.3
        return [.font: Theme.mono(editorSize), .foregroundColor: Theme.fg, .paragraphStyle: p]
    }
    var terminalFocused: Bool { (window.firstResponder as? NSView)?.isDescendant(of: terminal) ?? false }
    var sidebarVisible: Bool { sidebar.superview != nil }
    var sidebarFocused: Bool { (window.firstResponder as? NSView)?.isDescendant(of: sidebar) ?? false }
    var terminalVisible: Bool { terminal.superview != nil }
    var editorHeight: CGFloat { rightSplit.arrangedSubviews.first?.frame.height ?? 0 }
    var splitHeight: CGFloat { rightSplit.bounds.height }
    var sidebarWidth: CGFloat { sidebar.frame.width }
    var currentURL: URL? { doc?.url }
    var currentViewer: String {
        !emptyView.isHidden ? "empty" : !pdfView.isHidden ? "pdf" : !imageScroll.isHidden ? "image" : !previewView.isHidden ? "preview" : !emptyView.isHidden ? "empty" : "text"
    }
    var visibleRing: String {
        [("sidebar", rings.sidebar), ("editor", rings.editor), ("terminal", rings.terminal)]
            .filter { $0.1.isFocused }.map(\.0).joined(separator: ",")
    }
    var tabsX: CGFloat { editorTabs.convert(NSPoint.zero, to: nil).x }
    func debugSetSyntax(_ name: String) { syntaxPopup.selectItem(withTitle: name); syntaxChanged() }
    func debugSetSidebarWidth(_ w: CGFloat) { mainSplit.setPosition(w, ofDividerAt: 0) }
    func debugRelayout() { updateStatus(); reloadTabs(); sidebar.refresh(); window.contentView?.layoutSubtreeIfNeeded() }

    override init() {
        let fm = FileManager.default
        if let p = state.notesDir, state.notesDirChosen == true, fm.fileExists(atPath: p) {
            notesDir = URL(fileURLWithPath: p)
        } else if isSelfTest {
            notesDir = URL(fileURLWithPath: state.notesDir ?? NSTemporaryDirectory())
        } else {
            // 최초 실행: 폴더를 고르고 쓰기 권한이 확인돼야 시작 (취소 시 다시 묻거나 종료)
            notesDir = MainController.chooseNotesDirUntilValid(current: state.notesDir)
            state.notesDir = notesDir.path
            state.notesDirChosen = true
            state.save()
        }
        // 처음 한 번: 다운로드 폴더를 탐색기 추가 탭으로 (닫으면 다시 안 생김)
        if state.downloadsAdded != true, !isSelfTest {
            let dl = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
            if !state.extraFolders.contains(dl) { state.extraFolders.insert(dl, at: 0) }
            state.downloadsAdded = true
            state.save()
        }
        sidebar = Sidebar(folders: [notesDir] + state.extraFolders.map { URL(fileURLWithPath: $0) })
        super.init()
        buildUI()
        sidebar.onOpen = { [weak self] in self?.open($0) }
        sidebar.onWillTrash = { [weak self] urls in self?.closeTabs(under: urls) }
        sidebar.onRenamed = { [weak self] in self?.renamed($0, $1) }
        sidebar.onChangeRoot = { [weak self] in self?.changeNotesDir() }
        sidebar.onOpenTerminal = { [weak self] in self?.setTerminal(true, newTabAt: $0.path) }
        configureTabs(editorTabs) { [weak self] in self?.panes.first }
        sidebar.onFoldersChanged = { [weak self] in
            guard let self else { return }
            state.extraFolders = sidebar.folders.dropFirst().map(\.path)
            state.save()
        }
        terminal.onEmpty = { [weak self] in self?.setTerminal(false) }
        terminal.list.items = (state.termBookmarks ?? []).filter { $0.isCommand || !$0.path.isEmpty }   // 예전 SSH 항목은 경로가 비어 있음
        terminal.list.onChange = { [weak self] in self?.state.termBookmarks = $0; self?.state.save() }
        if let w = state.termListWidth { terminal.listWidth = CGFloat(w) }
        terminal.onListResize = { [weak self] in self?.state.termListWidth = Double($0) } // 탐색기 너비처럼 종료 때 저장
        terminal.setList(state.termListVisible == true)
        terminal.onListToggle = { [weak self] in self?.state.termListVisible = $0; self?.state.save() }
        window.onResponderChange = { [weak self] r in
            guard let self else { return }
            terminal.noteFocus(r)
            // 다른 분할 칸을 클릭/포커스하면 그 칸이 활성 (탭 표시·상태바가 따라감)
            if let v = r as? NSView, let i = panes.firstIndex(where: { v.isDescendant(of: $0) }), i != active {
                active = i
                refreshActive()
            }
            updateFocusRing()
        }
        window.onMouseDown = { [weak self] in self?.focusArea(clicked: $0) }
        window.onCtrlTab = { [weak self] in $0 > 0 ? self?.nextTab() : self?.prevTab() } // ⌘⇧] / ⌘⇧[ 와 같은 라우팅
        if let l = state.editorLayout, l.children != nil { pendingLayout = (l, state.activePane ?? 0) }

        for p in state.tabs where fm.fileExists(atPath: p) { open(URL(fileURLWithPath: p), select: false) }
        if docs.isEmpty { showEmpty() } else { select(min(max(state.selected, 0), docs.count - 1)) }
    }

    private static func askNotesDir(first: Bool, current: String?) -> URL? {
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "이 폴더 사용"
        p.message = first ? "KNoteTerm 시작: 메모가 자동저장될 기본 폴더를 선택하세요" : "새 기본 폴더를 선택하세요"
        p.directoryURL = current.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")
        return p.runModal() == .OK ? p.url : nil
    }

    /// 실제로 파일을 써 보고 지워서 권한 확인 (문서 폴더 등은 여기서 macOS 권한 창이 뜸)
    private static func canWrite(_ dir: URL) -> Bool {
        let probe = dir.appendingPathComponent(".knoteterm-write-test")
        guard (try? Data().write(to: probe)) != nil else { return false }
        try? FileManager.default.removeItem(at: probe)
        return true
    }

    private static func alert(_ title: String, _ info: String, _ buttons: [String]) -> NSApplication.ModalResponse {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        buttons.forEach { a.addButton(withTitle: $0) }
        return a.runModal()
    }

    private static func chooseNotesDirUntilValid(current: String?) -> URL {
        while true {
            guard let u = askNotesDir(first: true, current: current) else {
                if alert("기본 폴더가 필요합니다", "메모를 자동저장할 폴더를 정해야 시작할 수 있습니다.", ["다시 선택", "종료"]) != .alertFirstButtonReturn { exit(0) }
                continue
            }
            if canWrite(u) { return u }
            _ = alert("이 폴더에 쓸 수 없습니다", "\(u.path)\n\n권한을 허용하지 않았거나 쓰기 금지된 폴더입니다. 시스템 설정 > 개인정보 보호 및 보안 > 파일 및 폴더 에서 KNoteTerm 을 허용하거나 다른 폴더를 고르세요.", ["다시 선택"])
        }
    }

    /// 창이 화면에 뜬 뒤 (분할 크기 계산이 가능할 때) 사이드바/터미널 상태 복원
    func restoreLayout() {
        window.contentView?.layoutSubtreeIfNeeded()
        if state.sidebar { setSidebar(true) }
        if state.terminal { setTerminal(true) }
        if state.editorHidden == true { setEditor(false) }
        if let l = pendingLayout {
            if !docs.isEmpty {
                build(l.node, in: panes[0])
                if let p = panes[safe: l.active] { activate(p) }
            }
            pendingLayout = nil
            persist()
        }
    }

    func persist() {
        panes.forEach { $0.docs.forEach { $0.save() } }
        // 집중 모드 중 종료해도 다음 실행은 켜기 전 레이아웃으로
        if let f = focusMode { state.sidebar = f.sidebar; state.editorHidden = !f.editor }
        func sel(_ p: EditorPane) -> Int { p.doc.flatMap { d in p.docs.firstIndex { $0 === d } } ?? 0 }
        state.tabs = panes[0].docs.map(\.url.path)
        state.selected = sel(panes[0])
        func node(_ v: NSView) -> PaneNode {
            if let p = v as? EditorPane { return PaneNode(tabs: p.docs.map(\.url.path), selected: sel(p)) }
            return PaneNode(vertical: (v as? NSSplitView)?.isVertical, children: v.subviews.map(node))
        }
        if pendingLayout == nil {
            state.editorLayout = isSplit ? editorSplit.subviews.first.map(node) : nil
            state.activePane = active
        }
        state.save()
    }

    // MARK: UI

    private func buildUI() {
        window.delegate = self // 윈도우 delegate 여야 메뉴 단축키(nil-target 액션)가 이 객체까지 도달함
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unifiedCompact
        window.backgroundColor = Theme.bg
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 720, height: 460)
        window.center()
        window.setFrameAutosaveName("main")

        // 에디터 칸 (분할하면 하나 더)
        panes = [makePane()]
        editorSplit.isVertical = true
        editorSplit.addSubview(panes[0])
        // 모든 탭을 닫으면: 가운데 + 버튼만
        newBtn.target = self
        previewBtn.target = self
        let bigPlus = IconButton("plus", "새 메모 (⌘T)", self, #selector(newNote), size: 56, point: 22)
        bigPlus.style(bg: Theme.surface, border: Theme.border, radius: 14)
        let hint = label("새 메모", Theme.ui(12), Theme.fgSubtle)
        let emptyCol = NSStackView(views: [bigPlus, hint])
        emptyCol.orientation = .vertical
        emptyCol.spacing = 10
        emptyCol.translatesAutoresizingMaskIntoConstraints = false
        emptyView.addSubview(emptyCol)
        emptyCol.centerXAnchor.constraint(equalTo: emptyView.centerXAnchor).isActive = true
        emptyCol.centerYAnchor.constraint(equalTo: emptyView.centerYAnchor).isActive = true
        emptyView.isHidden = true
        let body = editorBody
        for v in [editorSplit, emptyView] as [NSView] { body.pin(v) }
        dropOverlay.wantsLayer = true
        dropOverlay.layer?.backgroundColor = Theme.accent.withAlphaComponent(0.12).cgColor
        dropOverlay.layer?.borderColor = Theme.accent.withAlphaComponent(0.6).cgColor
        dropOverlay.layer?.borderWidth = 1
        dropOverlay.isHidden = true
        body.addSubview(dropOverlay) // 맨 위
        body.setContentHuggingPriority(.init(1), for: .vertical)
        body.setContentCompressionResistancePriority(.init(1), for: .vertical)

        // PDF·이미지 확대 축소: [−] 100% [+]  (배율 클릭 = 화면에 맞춤)
        zoomLabel.isBordered = false
        zoomLabel.font = Theme.ui(11.5, 6)
        zoomLabel.contentTintColor = Theme.fg
        zoomLabel.target = self
        zoomLabel.action = #selector(zoomFit)
        zoomLabel.toolTip = "클릭하면 화면에 맞춤 (⌘0)"
        _ = fixed(zoomLabel, w: 48)
        zoomBox = NSStackView(views: [IconButton("minus", "축소 (⌘-)", self, #selector(zoomOut), size: 20, point: 10), zoomLabel,
                                      IconButton("plus", "확대 (⌘+)", self, #selector(zoomIn), size: 20, point: 10)])
        zoomBox.spacing = 0
        zoomBox.isHidden = true
        let status = NSStackView(views: [statusLeft, spacer(), zoomBox, statusRight])
        status.setCustomSpacing(14, after: zoomBox)
        status.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        _ = fixed(status, h: 28)

        editorPane = column([editorTopSlot, body, hairline(), status])

        // 헤더: [신호등 자리][사이드바][에디터 탭들][문법 선택][터미널]
        syntaxPopup.addItems(withTitles: Syntax.all.map(\.name))
        syntaxPopup.isBordered = false
        syntaxPopup.font = Theme.ui(12, 6)
        syntaxPopup.contentTintColor = Theme.fg
        syntaxPopup.target = self
        syntaxPopup.action = #selector(syntaxChanged)
        let syntaxBox = NSView()
        syntaxBox.style(bg: Theme.surface, border: Theme.border, radius: Theme.rControl)
        syntaxBox.pin(syntaxPopup, insets: .init(top: 2, left: 6, bottom: 2, right: 4))
        syntaxBox.setContentHuggingPriority(.required, for: .horizontal)
        syntaxBox.toolTip = "텍스트 유형 (하이라이트)"

        // 메모 탭은 에디터 왼쪽 끝(사이드바 오른쪽)에 맞춰 시작 → alignTabs()
        let header = HeaderView()
        let sidebarBtn = IconButton("sidebar.left", "사이드바 (⌘B)", self, #selector(toggleExplorer))
        let right = NSStackView(views: [previewBtn, syntaxBox,
                                        IconButton("doc.text", "에디터 (⌘⇧E)", self, #selector(toggleEditor)),
                                        IconButton("terminal", "터미널 (⌘⇧T)", self, #selector(toggleTerminal))])
        editorOnlyHeader = [sidebarBtn, editorTabs, newBtn, previewBtn, syntaxBox] // 에디터를 숨기면 같이 숨김
        right.spacing = 4
        right.setCustomSpacing(8, after: syntaxBox)
        headerRight = right
        editorTabs.setContentHuggingPriority(.init(750), for: .horizontal) // 탭 너비만큼, 넘치면 줄어듦
        for v in [sidebarBtn, editorTabs, newBtn, right, termHeaderSlot] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; header.addSubview(v) }
        tabsLeading = editorTabs.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: minTabsX)
        sidebarBtnLeading = sidebarBtn.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 78)
        termSlotLeading = termHeaderSlot.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 70)
        NSLayoutConstraint.activate([
            sidebarBtnLeading,
            right.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            // "이하" 만 걸면 너비가 정해지지 않아 가끔 0 이 되어 탭이 사라졌음 → 오른쪽 버튼까지 꽉 채움
            editorTabs.trailingAnchor.constraint(equalTo: newBtn.leadingAnchor, constant: -4),
            newBtn.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -12),
            newBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            tabsLeading,
            sidebarBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            editorTabs.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            right.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            // 에디터를 숨기면 터미널 헤더가 여기로 (신호등 오른쪽 ~ 오른쪽 버튼 앞)
            termSlotLeading,
            termHeaderSlot.trailingAnchor.constraint(equalTo: right.leadingAnchor, constant: -4),
            termHeaderSlot.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            termHeaderSlot.heightAnchor.constraint(equalToConstant: 36),
        ])
        let titlebarH = window.frame.height - window.contentLayoutRect.height
        _ = fixed(header, h: max(40, titlebarH))

        // 상단: [탐색기 | 에디터] (mainSplit), 하단: 터미널 → 전체를 rightSplit 이 위/아래로 나눔
        rightSplit.isVertical = false
        mainSplit.addSubview(editorPane)
        rightSplit.addSubview(mainSplit)
        rings.sidebar.attach(to: sidebar)
        rings.editor.attach(to: editorPane)
        rings.terminal.attach(to: terminal)
        mainSplit.isVertical = true
        mainSplit.maxFirstFraction = maxSidebarFraction
        mainSplit.onResize = { [weak self] in
            guard let self else { return }
            // 창을 줄여도 탐색기는 30% 를 넘지 않음
            let limit = (mainSplit.bounds.width * maxSidebarFraction).rounded(.down)
            if sidebarVisible, !applyingSidebar, mainSplit.bounds.width > 0, sidebar.frame.width > limit + 1 {
                mainSplit.setPosition(limit, ofDividerAt: 0); return
            }
            if sidebarVisible, sidebar.frame.width > 0, !applyingSidebar { state.sidebarWidth = Double(sidebar.frame.width) }
            alignTabs()
        }

        // 스택뷰 대신 직접 제약: 분할 뷰가 남은 영역을 꽉 채우도록
        // 헤더(+선)는 창 맨 위 칸(topSlot)에, 전체 화면에서 에디터가 보이면 에디터 칸 위(editorTopSlot)로 → placeHeader()
        let content = DropView()
        content.onDrop = { [weak self] in self?.importExternal($0) }
        chromeBox = column([header, hairline()])
        for s in [topSlot, editorTopSlot] {
            let h = s.heightAnchor.constraint(equalToConstant: 0) // 비어 있으면 높이 0
            h.priority = .defaultLow
            h.isActive = true
        }
        for v in [topSlot, rightSplit] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            topSlot.topAnchor.constraint(equalTo: content.topAnchor),
            rightSplit.topAnchor.constraint(equalTo: topSlot.bottomAnchor),
            rightSplit.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ] + [topSlot, rightSplit].flatMap { [
            $0.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            $0.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ] })
        topSlot.pin(chromeBox)
        window.contentView = content
    }

    private func makePane() -> EditorPane {
        let p = EditorPane()
        configureTabs(p.tabs) { [weak p] in p }
        p.ruler = setupEditor(p.textView, p.textScroll)
        p.textView.onExternalDrop = { [weak self] in self?.importExternal($0) }
        p.previewView.navigationDelegate = self
        p.previewView.configuration.userContentController.add(self, name: "knt")
        NotificationCenter.default.addObserver(self, selector: #selector(updateZoomLabel), name: .PDFViewScaleChanged, object: p.pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(updateZoomLabel), name: NSScrollView.didEndLiveMagnifyNotification, object: p.imageScroll)
        return p
    }

    private func setupEditor(_ tv: EditorView, _ sc: NSScrollView) -> LineNumberRuler {
        tv.delegate = self
        tv.isRichText = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.backgroundColor = Theme.bg
        tv.insertionPointColor = Theme.accent
        tv.selectedTextAttributes = [.backgroundColor: Theme.selection]
        tv.textContainerInset = NSSize(width: 20, height: 16)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = .width
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        sc.hasVerticalScroller = true
        sc.verticalScroller?.controlSize = .small   // 스크롤바 항상 보이기 설정에서도 얇게
        sc.drawsBackground = false
        sc.automaticallyAdjustsContentInsets = false
        sc.documentView = tv
        tv.textContainerInset = NSSize(width: 10, height: 16)
        let ruler = LineNumberRuler(sc, tv)
        ruler.fontSize = editorSize
        sc.verticalRulerView = ruler
        sc.hasVerticalRuler = true
        sc.rulersVisible = true
        return ruler
    }

    /// 메모 탭 바 공통 설정. owner = 이 바가 보여주는 칸 (탭을 누르면 그 칸이 활성)
    private func configureTabs(_ bar: PillTabBar, _ owner: @escaping () -> EditorPane?) {
        func on(_ f: @escaping (MainController, Int) -> Void) -> (Int) -> Void {
            { [weak self] i in
                guard let self, let p = owner() else { return }
                activate(p)
                f(self, i)
            }
        }
        bar.onSelect = on { $0.select($1) }
        bar.onClose = on { $0.close($1) }
        bar.menuFor = { [weak self] i in
            guard let self, let p = owner() else { return nil }
            activate(p)
            return tabMenu(i)
        }
        // 탭 더블클릭 = 파일 이름 변경 (확장자는 그대로, 이름 부분만 편집)
        bar.editText = { i in owner()?.docs[safe: i]?.url.deletingPathExtension().lastPathComponent ?? "" }
        bar.onRename = { [weak self] i, name in
            guard let self, let p = owner() else { return }
            activate(p)
            renameDoc(i, to: name)
        }
        bar.onDragTab = { [weak self] i, pt, done in
            guard let self, let p = owner() else { return }
            tabDragged(from: p, i, pt, done)
        }
    }

    /// 칸 p 를 활성으로 (포커스도 그 칸으로)
    private func activate(_ p: EditorPane) {
        guard let a = panes.firstIndex(of: p), a != active else { return }
        active = a
        if p.doc != nil { window.makeFirstResponder(p.focusTarget) }
        refreshActive()
    }

    /// 지금 활성 칸의 탭 바 (분할 전 = 헤더, 분할 중 = 칸 위)
    private var activeTabBar: PillTabBar { isSplit ? pane.tabs : editorTabs }

    private func reloadTabs() {
        func items(_ p: EditorPane) -> [(title: String, tip: String)] { p.docs.map { ($0.url.lastPathComponent, $0.url.path) } }
        func sel(_ p: EditorPane) -> Int { p.doc.flatMap { d in p.docs.firstIndex { $0 === d } } ?? -1 }
        if isSplit {
            editorTabs.set([], selected: -1)
            for p in panes { p.tabs.set(items(p), selected: sel(p)) }
        } else {
            editorTabs.set(items(panes[0]), selected: sel(panes[0]))
        }
    }

    /// dates: 수정 일시(파일 조회)까지 갱신. 선택 변경·타이핑 중엔 생략 (저장 후에 갱신)
    private func updateStatus(dates: Bool = true) {
        if dates { panes.forEach { $0.updateDates() } }
        zoomBox.isHidden = doc?.media == nil
        updateZoomLabel()
        guard let d = doc else { statusLeft.stringValue = ""; statusRight.stringValue = ""; return }
        if d.preview {
            statusLeft.textColor = Theme.fgMuted
            statusLeft.stringValue = "미리보기   ·   ⌘⇧P 또는 눈 아이콘으로 편집"
            statusRight.stringValue = "Markdown   ·   읽기 전용 보기"
            return
        }
        if let m = d.media {
            statusLeft.textColor = Theme.fgMuted
            switch m {
            case .pdf: statusLeft.stringValue = "PDF   ·   \(pdfView.document?.pageCount ?? 0)쪽"
            case .image:
                let rep = imageView.image?.representations.first
                statusLeft.stringValue = "이미지   ·   \(rep?.pixelsWide ?? 0) × \(rep?.pixelsHigh ?? 0) px   ·   핀치로 확대"
            }
            statusRight.stringValue = "읽기 전용   ·   \(d.url.pathExtension.uppercased())"
            return
        }
        // 편집 도중(다른 뷰 선택 보정 알림 등)엔 선택 범위가 잠깐 문자열보다 클 수 있음 → 잘라서 사용
        let tv = editing, s = tv.string as NSString, sr = tv.selectedRange()
        let r = NSRange(location: min(sr.location, s.length), length: min(sr.length, s.length - min(sr.location, s.length)))
        let line = s.substring(to: r.location).utf16.lazy.filter { $0 == 10 }.count + 1
        let col = r.location - s.lineRange(for: NSRange(location: r.location, length: 0)).location + 1
        if d.stats == nil { d.stats = (tv.string.utf16.lazy.filter { $0 == 10 }.count + 1, tv.string.count) }
        let (lines, chars) = d.stats!
        var left = "줄 \(line), 열 \(col)   ·   \(lines)줄   ·   \(chars)자"
        if r.length > 0 { left += "   ·   선택 \(s.substring(with: r).count)자" }
        if let e = d.saveError { left += "   ·   ⚠︎ 저장 실패: \(e)" }
        statusLeft.stringValue = left
        statusLeft.textColor = d.saveError == nil ? Theme.fgMuted : .systemRed
        statusRight.stringValue = "\(d.syntax.name)   ·   \(String.localizedName(of: d.encoding))   ·   \(d.dirty ? "저장 중…" : "저장됨")"
    }

    // MARK: 메모 탭

    /// 기본은 항상 편집기. preview 는 미리보기 안의 링크로 연 문서만 (미리보기 상태는 저장하지 않음)
    func open(_ url: URL, select sel: Bool = true, preview: Bool = false) {
        let same = { (d: Doc) in d.url.standardizedFileURL == url.standardizedFileURL }
        if let i = docs.firstIndex(where: same) {
            if sel { select(i) }
            return
        }
        // 다른 칸에 열려 있으면 같은 문서를 공유 (한쪽에서 고치면 다른 쪽도 반영)
        if let d = panes.lazy.flatMap(\.docs).first(where: same) {
            docs.append(d)
            if sel { select(docs.count - 1) }
            return
        }
        // 텍스트·PDF·이미지가 아니면 (pptx 등) Finder 처럼 기본 앱으로
        guard let d = Doc(url: url, syntax: Syntax.named(state.syntax[url.path])) else {
            if sel, !isSelfTest { NSWorkspace.shared.open(url) }
            return
        }
        d.preview = preview && d.canPreview
        docs.append(d)
        if sel { select(docs.count - 1) }
    }

    /// 탭 클릭 = 활성 칸에 표시
    private func select(_ i: Int) {
        guard docs.indices.contains(i) else { return }
        setEditor(true)  // 숨겨 둔 상태에서 파일을 열면 다시 보임
        emptyView.isHidden = true
        editorSplit.isHidden = false
        show(docs[i], in: pane)
        refreshActive()
        if !terminalFocused { window.makeFirstResponder(editorFocusTarget) }
    }

    /// 칸 하나에 문서 표시 (텍스트·PDF·이미지·미리보기 중 하나만 보임)
    private func show(_ d: Doc, in p: EditorPane) {
        if let old = p.doc, old.media == nil, !old.preview { old.sel = p.textView.selectedRange() }
        p.doc = d
        if !d.canPreview { d.preview = false }
        p.textScroll.isHidden = d.media != nil || d.preview
        p.pdfView.isHidden = d.media != .pdf
        p.imageScroll.isHidden = d.media != .image
        p.previewView.isHidden = !d.preview
        if d.preview { renderPreview(d, in: p) }
        switch d.media {
        case .pdf?:
            if p.pdfView.document?.documentURL != d.url { p.pdfView.document = PDFDocument(url: d.url) }
        case .image?:
            p.imageView.image = NSImage(contentsOf: d.url)
            p.imageScroll.magnification = 1
        case nil:
            p.attach(d.storage)
            p.textView.typingAttributes = baseAttrs
            p.textView.markdown = d.syntax.name == "Markdown"
            p.ruler.updateWidth()
            d.syntax.apply(to: d.storage, base: baseAttrs)
            let r = NSRange(location: min(d.sel.location, d.storage.length), length: 0)
            p.textView.setSelectedRange(r)
            // 맨 앞이면 위 여백(수정 일시 자리)까지 보이게 맨 위로. scrollRangeToVisible 은 여백 일부를 가림
            // (새로 만든 분할 칸은 크기가 잡힌 뒤에 밀리므로 한 번 더)
            if r.location == 0 {
                p.textView.scroll(.zero)
                DispatchQueue.main.async { [weak p] in if p?.textView.selectedRange().location == 0 { p?.textView.scroll(.zero) } }
            } else { p.textView.scrollRangeToVisible(r) }
        }
    }

    /// 활성 칸 기준으로 헤더(문법·미리보기)·제목·탭·상태바 갱신
    private func refreshActive() {
        guard let d = doc else { reloadTabs(); updateStatus(); return }
        syntaxPopup.isEnabled = d.media == nil
        if d.media == nil { syntaxPopup.selectItem(withTitle: d.syntax.name) }
        previewBtn.isHidden = !d.canPreview
        previewBtn.contentTintColor = d.preview ? Theme.accent : Theme.fgMuted
        window.title = d.url.lastPathComponent
        window.representedURL = d.url
        if sidebarVisible { sidebar.reveal(d.url) } // 탐색기에서 현재 파일 표시
        reloadTabs()
        updateStatus()
        updateFocusRing()
        persist()
    }

    // MARK: 에디터 분할 — 탭 드래그 / 탭 우클릭 (칸 최대 4, 칸마다 탭 따로)

    private enum Side { case left, right, top, bottom }

    private func leaves(_ v: NSView) -> [EditorPane] { (v as? EditorPane).map { [$0] } ?? v.subviews.flatMap(leaves) }

    /// 분할 구조가 바뀐 뒤: 화면 순서로 칸 목록 갱신, keep 을 활성 칸으로
    private func relist(_ keep: EditorPane) {
        panes = leaves(editorSplit)
        active = panes.firstIndex(of: keep) ?? 0
        panes.forEach { $0.showsTabs = panes.count > 1 }
    }

    /// 칸 p 를 [p | 새 칸] 2개짜리 분할로 바꿈. 새 칸(빈 칸)을 돌려줌
    private func splitPane(_ p: EditorPane, _ side: Side) -> EditorPane {
        let keep = pane, n = makePane(), sp = ThinSplit()
        let vertical = side == .left || side == .right
        sp.isVertical = vertical
        sp.frame = p.frame
        p.superview?.replaceSubview(p, with: sp)
        for v in side == .left || side == .top ? [n, p] : [p, n] { sp.addSubview(v) }
        sp.adjustSubviews()
        sp.setPosition((vertical ? sp.bounds.width : sp.bounds.height) / 2, ofDividerAt: 0)
        relist(keep)
        return n
    }

    /// 탭이 다 빠진 칸 닫기: 그 분할은 남은 쪽으로 대체
    private func removePane(_ p: EditorPane) {
        guard isSplit, let sp = p.superview as? NSSplitView, sp !== editorSplit else { return }
        let wasActive = p === pane, keep = pane
        p.attach(NSTextStorage()) // 안 보이는 뷰가 계속 레이아웃하지 않도록
        p.removeFromSuperview()
        guard let other = sp.subviews.first else { return }
        other.removeFromSuperview()
        other.frame = sp.frame
        sp.superview?.replaceSubview(sp, with: other)
        editorSplit.adjustSubviews()
        relist(wasActive ? leaves(other)[0] : keep)
    }

    /// 탭 d 를 src 칸에서 dst 칸으로 옮김. copy = 원래 칸에도 남김. src 가 비면 그 칸은 닫힘
    private func moveTab(_ d: Doc, from src: EditorPane, to dst: EditorPane, copy: Bool) {
        if !copy, let i = src.docs.firstIndex(where: { $0 === d }) {
            src.docs.remove(at: i)
            if src.docs.isEmpty { removePane(src) }
            else if src.doc === d { show(src.docs[min(i, src.docs.count - 1)], in: src) }
        }
        guard let a = panes.firstIndex(of: dst) else { return }
        active = a
        if !dst.docs.contains(where: { $0 === d }) { dst.docs.append(d) }
        select(dst.docs.firstIndex { $0 === d }!)
    }
    func debugMoveTab(_ i: Int, from: Int, to: Int) { moveTab(panes[from].docs[i], from: panes[from], to: panes[to], copy: false) }

    /// 탭 우클릭 > 오른쪽에서 보기 / 아래에서 보기: 지금 칸을 나눠 그 탭을 새 칸으로. 탭이 하나뿐이면 양쪽에 같은 파일
    func openSplit(_ i: Int, vertical: Bool) {
        guard let d = docs[safe: i], panes.count < maxPanes else { NSSound.beep(); return }
        let src = pane
        moveTab(d, from: src, to: splitPane(src, vertical ? .right : .bottom), copy: src.docs.count == 1)
    }

    /// 탭 드래그. 칸의 가장자리(30%) = 그 쪽으로 분할, 다른 칸 가운데·탭 줄 = 그 칸으로 이동.
    /// 칸의 마지막 탭을 옮기면 그 칸은 닫힘. 놓일 자리는 민트로 표시
    private func tabDragged(from src: EditorPane, _ i: Int, _ pt: NSPoint, _ done: Bool) {
        var zone: NSRect?, act: (() -> Void)?
        if !editorSplit.isHidden, let d = src.docs[safe: i],
           let dst = panes.first(where: { $0.bounds.contains($0.convert(pt, from: nil)) }) {
            let b = dst.bounds, q = dst.convert(pt, from: nil)
            let rx = q.x / b.width, ry = q.y / b.height  // ry: 아래 0 → 위 1
            let inTabs = dst.showsTabs && q.y > b.height - 37
            let side = [(Side.left, rx), (.right, 1 - rx), (.bottom, ry), (.top, 1 - ry)].min { $0.1 < $1.1 }!
            if !inTabs, side.1 < 0.3, panes.count < maxPanes {
                switch side.0 {
                case .left: zone = NSRect(x: 0, y: 0, width: b.width / 2, height: b.height)
                case .right: zone = NSRect(x: b.midX, y: 0, width: b.width / 2, height: b.height)
                case .bottom: zone = NSRect(x: 0, y: 0, width: b.width, height: b.height / 2)
                case .top: zone = NSRect(x: 0, y: b.midY, width: b.width, height: b.height / 2)
                }
                act = { [unowned self] in moveTab(d, from: src, to: splitPane(dst, side.0), copy: dst === src && src.docs.count == 1) }
            } else if dst !== src {
                zone = b
                act = { [unowned self] in moveTab(d, from: src, to: dst, copy: false) }
            }
            zone = zone.map { editorBody.convert($0, from: dst) }
        }
        dropOverlay.isHidden = done || zone == nil
        if let zone { dropOverlay.frame = zone }
        if done { act?() }
    }

    /// 저장된 분할 트리 복원. p 에는 이미 n 의 첫 칸 탭이 열려 있음
    private func build(_ n: PaneNode, in p: EditorPane) {
        guard let kids = n.children, kids.count == 2, panes.count < maxPanes else { return }
        let q = splitPane(p, n.vertical == false ? .bottom : .right)
        active = panes.firstIndex(of: q)!
        let leaf = kids[1].firstLeaf
        for path in leaf.tabs ?? [] where FileManager.default.fileExists(atPath: path) { open(URL(fileURLWithPath: path), select: false) }
        if q.docs.isEmpty { removePane(q) } else { select(min(max(leaf.selected ?? 0, 0), q.docs.count - 1)) }
        build(kids[0], in: p)
        if panes.contains(q) { build(kids[1], in: q) }
    }

    /// 앱 밖에서 가져온 파일/폴더: 폴더는 탐색기 새 탭, 파일은 그 폴더를 탭으로 추가하고 메모 탭에서 열기
    func importExternal(_ urls: [URL]) {
        setSidebar(true)
        for u in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue { sidebar.addRoot(u); continue }
            sidebar.addRoot(u.deletingLastPathComponent())
            sidebar.reveal(u)
            open(u)
        }
    }

    /// 탐색기에서 이름이 바뀐 파일/폴더 → 열린 탭 경로 갱신
    private func renamed(_ old: URL, _ new: URL) {
        let o = old.standardizedFileURL.path
        for d in panes.flatMap(\.docs) {
            let p = d.url.standardizedFileURL.path
            if p == o { d.url = new }
            else if p.hasPrefix(o + "/") { d.url = URL(fileURLWithPath: new.path + p.dropFirst(o.count)) }
        }
        reloadTabs()
        doc.map { window.title = $0.url.lastPathComponent; window.representedURL = $0.url }
        persist()
    }

    /// 메모 탭 이름 변경 = 실제 파일 이름 변경 (확장자 유지)
    /// 확장자만 바꿈 (같은 이름 파일이 있으면 그대로 둠)
    private func changeExtension(_ i: Int, to ext: String) {
        guard let d = docs[safe: i] else { return }
        let dest = d.url.deletingPathExtension().appendingPathExtension(ext)
        guard dest != d.url, !FileManager.default.fileExists(atPath: dest.path) else { return }
        d.save()
        let old = d.url
        guard (try? FileManager.default.moveItem(at: old, to: dest)) != nil else { NSSound.beep(); return }
        if let s = state.syntax.removeValue(forKey: old.path) { state.syntax[dest.path] = s }
        renamed(old, dest)
        sidebar.refresh()
        if sidebarVisible { sidebar.reveal(dest) }
    }

    func renameDoc(_ i: Int, to stem: String) {
        guard let d = docs[safe: i] else { return }
        let ext = d.url.pathExtension
        let dest = d.url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? stem : stem + "." + ext)
        defer { window.makeFirstResponder(editorFocusTarget) }
        guard !stem.isEmpty, !stem.contains("/"), !stem.hasPrefix("."), dest != d.url else { reloadTabs(); return }
        guard !FileManager.default.fileExists(atPath: dest.path) else {
            _ = MainController.alert("같은 이름의 파일이 이미 있습니다", dest.lastPathComponent, ["확인"])
            reloadTabs()
            return
        }
        d.save()
        let old = d.url
        do { try FileManager.default.moveItem(at: old, to: dest) } catch {
            _ = MainController.alert("이름을 바꿀 수 없습니다", error.localizedDescription, ["확인"])
            reloadTabs()
            return
        }
        if let s = state.syntax.removeValue(forKey: old.path) { state.syntax[dest.path] = s }
        renamed(old, dest)
        sidebar.refresh()
        if sidebarVisible { sidebar.reveal(dest) }
    }

    // MARK: 메모 탭 우클릭 메뉴

    private func tabMenu(_ i: Int) -> NSMenu {
        let m = NSMenu()
        m.addItem(ClosureMenuItem("이름 변경") { [weak self] in
            guard let self, docs.indices.contains(i) else { return }
            if i != cur { select(i) }
            activeTabBar.beginEdit(i)
        })
        if panes.count < maxPanes {
            m.addItem(ClosureMenuItem("오른쪽에서 보기") { [weak self] in self?.openSplit(i, vertical: true) })
            m.addItem(ClosureMenuItem("아래에서 보기") { [weak self] in self?.openSplit(i, vertical: false) })
        }
        m.addItem(.separator())
        for (t, s) in [("닫기", #selector(menuCloseTab(_:))), ("다른 탭 모두 닫기", #selector(menuCloseOthers(_:))),
                       ("", nil), ("경로 복사", #selector(menuCopyTabPath(_:))), ("Finder 에서 보기", #selector(menuTabFinder(_:))),
                       ("탐색기에서 보기", #selector(menuTabSidebar(_:)))] as [(String, Selector?)] {
            guard let s else { m.addItem(.separator()); continue }
            let it = m.addItem(withTitle: t, action: s, keyEquivalent: "")
            it.target = self
            it.tag = i
        }
        return m
    }
    @objc private func menuCloseTab(_ s: NSMenuItem) { if docs.indices.contains(s.tag) { close(s.tag) } }
    @objc private func menuCloseOthers(_ s: NSMenuItem) {
        guard docs.indices.contains(s.tag) else { return }
        let keep = docs[s.tag]
        for i in docs.indices.reversed() where docs[i] !== keep { close(i) }
    }
    @objc private func menuCopyTabPath(_ s: NSMenuItem) {
        guard docs.indices.contains(s.tag) else { return }
        NSPasteboard.general.declareTypes([.string], owner: nil)
        NSPasteboard.general.setString(docs[s.tag].url.path.precomposedStringWithCanonicalMapping, forType: .string)
    }
    @objc private func menuTabFinder(_ s: NSMenuItem) {
        if docs.indices.contains(s.tag) { NSWorkspace.shared.activateFileViewerSelecting([docs[s.tag].url]) }
    }
    @objc private func menuTabSidebar(_ s: NSMenuItem) {
        guard docs.indices.contains(s.tag) else { return }
        importExternal([docs[s.tag].url]) // 폴더 탭이 없으면 추가하고 선택
    }

    /// 휴지통으로 가는 파일(또는 그 폴더 안 파일)의 탭을 닫음
    private func closeTabs(under urls: [URL]) {
        let paths = urls.map(\.standardizedFileURL.path)
        let hit = { (d: Doc) in
            let p = d.url.standardizedFileURL.path
            return paths.contains { p == $0 || p.hasPrefix($0 + "/") }
        }
        for p in panes {
            while let i = p.docs.lastIndex(where: hit), let a = panes.firstIndex(of: p) {
                active = a
                close(i, deleteEmpty: false)
            }
        }
    }

    private func close(_ i: Int, deleteEmpty: Bool = true) {
        let d = docs[i]
        d.save()
        let elsewhere = panes.contains { $0 !== pane && $0.docs.contains { $0 === d } }
        // 기본 폴더의 빈 메모는 흔적 남기지 않고 삭제
        if deleteEmpty, !elsewhere, d.media == nil, d.storage.length == 0, d.url.deletingLastPathComponent().standardizedFileURL == notesDir.standardizedFileURL {
            try? FileManager.default.removeItem(at: d.url)
        }
        let wasCurrent = pane.doc === d
        docs.remove(at: i)
        if docs.isEmpty, !isSplit { showEmpty(); sidebar.refresh(); return }
        if docs.isEmpty { removePane(pane) }   // 분할 칸의 마지막 탭 → 칸 닫기
        else if wasCurrent { show(docs[min(i, docs.count - 1)], in: pane) } // 옆 탭으로
        refreshActive()
        if wasCurrent, !terminalFocused, !sidebarFocused { window.makeFirstResponder(editorFocusTarget) }
        sidebar.refresh()
    }

    /// 탭이 하나도 없을 때: 가운데 + 버튼만 (누르거나 ⌘T 로 새 메모)
    private func showEmpty() {
        pane.doc = nil
        pane.attach(NSTextStorage())
        editorSplit.isHidden = true
        emptyView.isHidden = false
        previewBtn.isHidden = true
        syntaxPopup.isEnabled = false
        window.title = "KNoteTerm"
        window.representedURL = nil
        reloadTabs()
        updateStatus()
        if !terminalFocused, !sidebarFocused { window.makeFirstResponder(nil) }
        updateFocusRing()
        persist()
    }

    // MARK: 마크다운 미리보기

    @objc func togglePreview() {
        guard let d = doc, d.canPreview else { NSSound.beep(); return }
        if !d.preview { d.sel = editing.selectedRange(); d.save() }
        d.preview.toggle()
        for p in panes where p.doc === d { show(d, in: p) }
        refreshActive()
        window.makeFirstResponder(editorFocusTarget)
    }

    /// WebKit 은 파일로 띄워야 문서 옆 상대경로 이미지까지 읽을 수 있음
    private func renderPreview(_ d: Doc, in p: EditorPane) {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("knoteterm-preview-\(ObjectIdentifier(p).hashValue).html")
        try? Markdown.page(d.storage.string, base: d.url.deletingLastPathComponent()).write(to: out, atomically: true, encoding: .utf8)
        p.previewView.loadFileURL(out, allowingReadAccessTo: URL(fileURLWithPath: "/"))
    }

    /// 미리보기 안 링크: 웹 링크는 브라우저, 로컬 파일은 앱 탭으로
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard a.navigationType == .linkActivated, let u = a.request.url else { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        if u.isFileURL { open(u, preview: true) } else { NSWorkspace.shared.open(u) }
    }

    /// 미리보기 → 앱: 코드 복사, 체크박스 클릭 시 원문의 [ ] ↔ [x]
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let b = m.body as? [String: Any] else { return }
        if let code = b["copy"] as? String {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }
        if let line = b["task"] as? Int, let d = panes.first(where: { $0.previewView === m.webView })?.doc { toggleTask(d, line: line) }
    }

    /// line 번째 줄(0부터)의 첫 체크박스를 뒤집고 바로 저장. 미리보기는 이미 바뀌어 있어 다시 그리지 않음
    func toggleTask(_ d: Doc, line: Int) {
        let s = d.storage.string as NSString
        var loc = 0
        for _ in 0..<line {
            guard loc < s.length else { return }
            loc = NSMaxRange(s.lineRange(for: NSRange(location: loc, length: 0)))
        }
        let r = s.range(of: #"\[[ xX]\]"#, options: .regularExpression, range: s.lineRange(for: NSRange(location: min(loc, s.length), length: 0)))
        guard r.location != NSNotFound else { return }
        d.storage.replaceCharacters(in: r, with: s.substring(with: r) == "[ ]" ? "[x]" : "[ ]")
        d.dirty = true
        d.save()
        updateStatus()
    }

    var previewText: String { docs[safe: cur]?.preview == true ? Markdown.html(docs[cur].storage.string) : "" }

    func closeTabAt(_ i: Int) { if docs.indices.contains(i) { close(i) } }
    @objc func closeCurrent() { if cur >= 0 { close(cur) } }

    /// 기본 폴더에 메모1, 메모2 … (기존 최대 번호 + 1)
    @objc func newNote() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: notesDir.path)) ?? []
        let maxN = files.compactMap { f -> Int? in
            let name = (f as NSString).deletingPathExtension
            return name.hasPrefix("메모") ? Int(name.dropFirst(2)) : nil
        }.max() ?? 0
        let url = notesDir.appendingPathComponent("메모\(maxN + 1).md")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        open(url)
        sidebar.refresh()
        window.makeFirstResponder(textView)
    }

    @objc func openPanel() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        guard p.runModal() == .OK else { return }
        p.urls.forEach { open($0) }
    }

    @objc func addFolder() {
        setSidebar(true)
        sidebar.addFolder()
    }

    @objc func changeNotesDir() {
        guard let u = MainController.askNotesDir(first: false, current: notesDir.path) else { return }
        guard MainController.canWrite(u) else {
            _ = MainController.alert("이 폴더에 쓸 수 없습니다", u.path, ["확인"])
            return
        }
        notesDir = u
        state.notesDirChosen = true
        state.notesDir = u.path
        state.save()
        sidebar.setRoot(u)
        setSidebar(true)
    }

    @objc func saveNow() { doc?.save(); updateStatus() }

    @objc private func syntaxChanged() {
        guard let d = doc, d.media == nil, let s = Syntax.named(syntaxPopup.titleOfSelectedItem) else { return }
        d.syntax = s
        state.syntax[d.url.path] = s.name
        // 앱에서 만든 메모(기본 폴더)는 확장자도 같이 바꿈: 메모1.md → 메모1.json
        let ext = s.name == "Plain Text" ? "txt" : s.files.first ?? ""
        if !ext.isEmpty, !s.files.contains(d.url.pathExtension.lowercased()), !(ext == "txt" && d.url.pathExtension.lowercased() == "txt"),
           d.url.deletingLastPathComponent().standardizedFileURL == notesDir.standardizedFileURL {
            changeExtension(cur, to: ext)
        }
        s.apply(to: d.storage, base: baseAttrs)
        for p in panes where p.doc === d { p.textView.markdown = s.name == "Markdown" }
        previewBtn.isHidden = !d.canPreview
        updateStatus()
        persist()
    }

    // MARK: 단축키 라우팅 — 터미널에 포커스가 있으면 터미널, 아니면 메모

    // 탐색기 포커스: ⌘W 추가 폴더 제거, ⌘⇧]/[·⌘1~9 폴더 탭 전환
    // ⌘T: 터미널이면 터미널 새 탭, 그 외(탐색기·에디터 = 상단 영역)는 항상 새 메모
    @objc func newTab() { terminalFocused ? terminal.newTab() : newNote() }
    @objc func closeTab() { sidebarFocused ? sidebar.removeCurrent() : terminalFocused ? terminal.closePane() : closeCurrent() }
    @objc func nextTab() { sidebarFocused ? sidebar.step(1) : terminalFocused ? terminal.step(1) : stepDoc(1) }
    @objc func prevTab() { sidebarFocused ? sidebar.step(-1) : terminalFocused ? terminal.step(-1) : stepDoc(-1) }
    @objc func selectTabN(_ sender: NSMenuItem) {
        if sidebarFocused { sidebar.selectRoot(sender.tag - 1) }
        else if terminalFocused { terminal.select(sender.tag - 1) }
        else if docs.indices.contains(sender.tag - 1) { select(sender.tag - 1) }
    }
    @objc func fontBigger() { changeFont(1) }
    @objc func fontSmaller() { changeFont(-1) }
    @objc func fontReset() { changeFont(nil) }

    @objc func splitVertical() { terminalVisible ? terminal.split(vertical: true) : setTerminal(true) }
    @objc func splitHorizontal() { terminalVisible ? terminal.split(vertical: false) : setTerminal(true) }
    @objc func nextPane() { terminal.stepPane(1) }
    @objc func prevPane() { terminal.stepPane(-1) }
    @objc func clearTerminal() { terminal.clear() }

    private func stepDoc(_ d: Int) { if !docs.isEmpty { select((cur + d + docs.count) % docs.count) } }

    private func changeFont(_ d: CGFloat?) {
        if terminalFocused { terminal.changeFont(d); return }
        if doc?.media != nil { zoom(d); return }    // PDF·이미지 탭은 ⌘+/⌘-/⌘0 = 확대/축소/맞춤
        state.editorFontSize = d.map { Double(max(9, editorSize + $0)) }
        for p in panes {
            p.textView.typingAttributes = baseAttrs
            p.ruler.fontSize = editorSize
            if let d = p.doc, d.media == nil { d.syntax.apply(to: d.storage, base: baseAttrs) }
        }
        state.save()
    }

    // MARK: PDF·이미지 확대 축소

    @objc func zoomIn() { zoom(1) }
    @objc func zoomOut() { zoom(-1) }
    @objc func zoomFit() { zoom(nil) }

    /// d: +1 확대, -1 축소, nil = 화면에 맞춤. 한 번에 1.25배
    private func zoom(_ d: CGFloat?) {
        let f: CGFloat = d.map { $0 > 0 ? 1.25 : 0.8 } ?? 1
        switch doc?.media {
        case .pdf?:
            if d == nil { pdfView.autoScales = true }
            else { pdfView.autoScales = false; pdfView.scaleFactor = min(max(pdfView.scaleFactor * f, 0.1), 10) }
        case .image?:
            let m = d == nil ? 1 : min(max(imageScroll.magnification * f, imageScroll.minMagnification), imageScroll.maxMagnification)
            let c = imageScroll.contentView.bounds
            imageScroll.setMagnification(m, centeredAt: NSPoint(x: c.midX, y: c.midY))
        case nil: return
        }
        updateZoomLabel()
    }

    /// 배율 표시. PDF = 실제 크기 대비, 이미지 = 창에 맞춘 크기 대비
    @objc private func updateZoomLabel() {
        let z: CGFloat
        switch doc?.media {
        case .pdf?: z = pdfView.scaleFactor
        case .image?: z = imageScroll.magnification
        case nil: return
        }
        zoomLabel.title = "\(Int((z * 100).rounded()))%"
    }
    var zoomText: String { zoomLabel.title }

    // MARK: 사이드바 / 터미널

    // MARK: 영역 포커스 (탐색기 → 메모 → 터미널, ⌘⌥← / ⌘⌥→)

    private enum Area: CaseIterable { case sidebar, editor, terminal }

    private var focusedArea: Area { sidebarFocused ? .sidebar : terminalFocused ? .terminal : .editor }

    private func updateFocusRing() {
        let a = focusedArea
        let dimOthers = sidebarVisible || terminalVisible
        rings.sidebar.set(focused: a == .sidebar, dimOthers: dimOthers)
        rings.editor.set(focused: a == .editor, dimOthers: dimOthers, showLine: !isSplit)
        // 분할 중 에디터에 포커스: 활성 칸 위에 민트 선, 다른 칸은 살짝 어둡게
        for (i, p) in panes.enumerated() { p.ring.set(focused: isSplit && a == .editor && i == active, dimOthers: isSplit && a == .editor) }
        rings.terminal.set(focused: a == .terminal, dimOthers: dimOthers)
    }

    /// 영역 안 아무 곳(탭 줄, 빈 곳, 이미지 등)을 클릭해도 그 영역으로 포커스
    func focusArea(clicked v: NSView) {
        if v is NSSplitView { return }  // 분할선 드래그
        if sidebarVisible, v.isDescendant(of: sidebar) {
            if !sidebarFocused { sidebar.focus() }
        } else if terminalVisible, v.isDescendant(of: terminal) {
            if !terminalFocused { terminal.focus(terminal.activeTerm) }
        } else if v.isDescendant(of: editorPane) || v.isDescendant(of: editorTabs) || v.isDescendant(of: headerRight) {
            let p = panes.first { v.isDescendant(of: $0) } ?? pane
            // 이미 에디터(같은 칸)면 그대로 — 탭 이름 변경 입력칸 등에서 포커스를 뺏지 않게
            if focusedArea == .editor, p === pane { return }
            if p.doc == nil { window.makeFirstResponder(nil); updateFocusRing() } else { window.makeFirstResponder(p.focusTarget) }
        }
    }

    @objc func focusNextArea() { moveFocus(1) }
    @objc func focusPrevArea() { moveFocus(-1) }

    /// 보이는 영역만 순환
    /// 탐색기 → 에디터 칸(분할 시 2개) → 터미널
    private func moveFocus(_ d: Int) {
        var targets: [() -> Void] = [], at = 0
        if sidebarVisible {
            if sidebarFocused { at = targets.count }
            targets.append { [unowned self] in sidebar.focus() }
        }
        for (i, p) in panes.enumerated() where editorVisible {
            if focusedArea == .editor, i == active { at = targets.count }
            targets.append { [unowned self] in
                if p.doc == nil { window.makeFirstResponder(nil); return }
                window.makeFirstResponder(p.focusTarget)
            }
        }
        if terminalVisible {
            if terminalFocused { at = targets.count }
            targets.append { [unowned self] in terminal.focus(terminal.activeTerm) }
        }
        targets[(at + d + targets.count) % targets.count]()
    }

    /// 메모 영역에서 실제로 보이는 뷰 (텍스트 / PDF / 이미지)
    private var editorFocusTarget: NSView { doc == nil ? emptyView : pane.focusTarget }

    // MARK: 헤더 위치 · 집중 모드 (⌘⇧F)

    private var chromeBox: NSView!
    private let topSlot = NSView(), editorTopSlot = NSView()
    private var sidebarBtnLeading: NSLayoutConstraint!, termSlotLeading: NSLayoutConstraint!
    /// 전체 화면 레이아웃 (신호등 자리 없음). 전환 애니메이션 전에 바꾸려고 styleMask 대신 알림에서 설정
    private var fullLayout = false
    /// 켜기 전 상태 (끌 때 복원)
    private var focusMode: (sidebar: Bool, editor: Bool)?
    private var peekMonitor: Any?
    var focusModeOn: Bool { focusMode != nil }
    var headerVisible: Bool { chromeBox.superview != nil }
    var headerInEditor: Bool { chromeBox.superview === editorTopSlot }
    private var isFullScreen: Bool { window.styleMask.contains(.fullScreen) }

    /// 창 모드: 헤더는 창 맨 위. 전체 화면 + 에디터 보임: 헤더를 에디터 칸 위로 → 탐색기가 맨 위까지 붙음.
    /// 집중 모드: 헤더 없음
    private func placeHeader() {
        let host: NSView? = focusMode != nil ? nil : fullLayout && editorVisible ? editorTopSlot : topSlot
        if chromeBox.superview !== host {
            chromeBox.removeFromSuperview()
            host?.pin(chromeBox)
        }
        sidebarBtnLeading.constant = fullLayout ? 8 : 78   // 전체 화면엔 신호등이 없음
        termSlotLeading.constant = fullLayout ? 0 : 70
        alignTabs()
        placeTerminalHeader()
    }

    /// ⌘⇧F: 전체 화면 + 터미널이 보일 때만. 탭·헤더를 모두 숨기고 터미널만 (마우스를 맨 위로 올리면 터미널 헤더가 잠깐 나옴).
    /// 에디터만 있을 때는 전체 화면 레이아웃(탐색기가 맨 위까지)으로 충분하므로 동작 안 함
    @objc func toggleFocusMode() {
        if let f = focusMode {
            focusMode = nil
            if let m = peekMonitor { NSEvent.removeMonitor(m); peekMonitor = nil }
            terminal.bare = false
            placeHeader()
            if f.editor { setEditor(true) }
            if f.sidebar { setSidebar(true) }
            terminal.focus(terminal.activeTerm)
        } else {
            // 창 모드에서 헤더를 숨기면 신호등이 본문을 덮음 → 전체 화면에서만 (자가 점검은 화면을 뺏지 않으려고 창 모드로 확인)
            guard (isFullScreen || isSelfTest), terminalVisible else { NSSound.beep(); return }
            focusMode = (sidebarVisible, editorVisible)
            setSidebar(false)
            setEditor(false)
            placeHeader()
            terminal.bare = true
            terminal.focus(terminal.activeTerm)
            window.acceptsMouseMovedEvents = true
            peekMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseExited]) { [weak self] e in
                if let self, e.window === window {
                    let p = terminal.convert(e.locationInWindow, from: nil)
                    let top = terminal.isFlipped ? p.y : terminal.bounds.height - p.y
                    // 맨 위 가장자리는 메뉴 막대가 덮으니 조금 아래(12px)까지 반응, 헤더 아래로 내려가면 다시 숨김
                    terminal.peekHeader(top < (terminal.peeking ? 44 : 12))
                }
                return e
            }
        }
    }

    func windowWillEnterFullScreen(_ n: Notification) {
        window.toolbar?.isVisible = false  // 빈 툴바(신호등 자리용)가 맨 위에 남아 헤더 탭을 가림
        fullLayout = true
        placeHeader()
    }
    func windowWillExitFullScreen(_ n: Notification) {
        fullLayout = false
        placeHeader()
    }
    /// 전체 화면을 빠져나오면 툴바 복원 + 집중 모드도 끔 (헤더 없이 창 모드가 되지 않게)
    func windowDidExitFullScreen(_ n: Notification) {
        window.toolbar?.isVisible = true
        if focusMode != nil { toggleFocusMode() }
    }

    /// ⌘B: 터미널 포커스면 터미널 폴더 목록, 아니면 탐색기
    @objc func toggleSidebar() { terminalFocused ? terminal.toggleList() : setSidebar(!sidebarVisible) }
    /// 헤더의 사이드바 버튼: 포커스와 상관없이 항상 탐색기 (터미널 포커스에서 눌러도 터미널 즐겨찾기가 접히지 않게)
    @objc func toggleExplorer() { setSidebar(!sidebarVisible) }
    @objc func toggleTerminal() { setTerminal(!terminalVisible) }
    @objc func toggleEditor() { setEditor(!editorVisible) }
    var editorVisible: Bool { editorPane.superview != nil }

    /// 에디터 숨기기: 터미널이 에디터 자리(탐색기 오른쪽)로 올라가 위아래를 다 씀.
    /// 둘 다 숨길 수는 없음 → 에디터를 숨기면 터미널은 켜고, 터미널을 숨기면 에디터가 다시 나옴
    /// 에디터를 숨기면 탐색기도 같이 숨기고, 다시 보이면 숨기기 전 상태로
    private var sidebarBeforeEditorHide = false
    private func setEditor(_ show: Bool) {
        guard show != editorVisible else { return }
        if !show, !terminalVisible { setTerminal(true) }
        if !show { sidebarBeforeEditorHide = sidebarVisible; setSidebar(false) }
        let side = sidebarVisible ? sidebar.frame.width : 0
        terminal.removeFromSuperview()
        if show {
            mainSplit.addSubview(editorPane)
            rightSplit.addSubview(terminal)
        } else {
            editorPane.removeFromSuperview()
            mainSplit.addSubview(terminal)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        mainSplit.adjustSubviews()
        if sidebarVisible { mainSplit.setPosition(side, ofDividerAt: 0) }
        if show {
            rightSplit.adjustSubviews()
            rightSplit.setPosition(rightSplit.bounds.height / 2, ofDividerAt: 0)
        }
        editorOnlyHeader.forEach { $0.isHidden = !show }
        placeHeader()
        if show { if !sidebarFocused { window.makeFirstResponder(editorFocusTarget) } }
        else { terminal.focus(terminal.activeTerm) }
        if show, sidebarBeforeEditorHide { sidebarBeforeEditorHide = false; setSidebar(true) }
        updateFocusRing()
        state.editorHidden = !show
        if !show { state.sidebar = sidebarBeforeEditorHide } // 다음 실행에서 에디터를 다시 열면 탐색기도 돌아오게
        state.save()
    }

    private func setSidebar(_ show: Bool) {
        if show, !sidebarVisible {
            let w = min(CGFloat(state.sidebarWidth ?? 250), (mainSplit.bounds.width * maxSidebarFraction).rounded(.down)) // 사용자가 조절한 너비 유지
            applyingSidebar = true
            mainSplit.addSubview(sidebar, positioned: .below, relativeTo: nil)
            window.contentView?.layoutSubtreeIfNeeded()
            mainSplit.adjustSubviews()
            mainSplit.setPosition(w, ofDividerAt: 0)
            mainSplit.setHoldingPriority(.init(260), forSubviewAt: 0) // 창 크기 바뀌어도 사이드바 너비 고정
            mainSplit.setHoldingPriority(.init(250), forSubviewAt: 1)
            applyingSidebar = false
            sidebar.refresh()
        } else if !show {
            sidebar.removeFromSuperview()
            mainSplit.setHoldingPriority(.init(250), forSubviewAt: 0)
        }
        alignTabs()
        updateFocusRing()
        state.sidebar = show
        state.save()
    }

    /// 첫 메모 탭의 글자가 에디터 본문 글자와 같은 x 에서 시작하도록
    private func alignTabs() {
        // 헤더가 에디터 칸 위에 있으면 사이드바 버튼 바로 오른쪽
        if headerInEditor { tabsLeading.constant = 46; return }
        let editorX = sidebarVisible ? sidebar.frame.maxX + 1 : 0
        tabsLeading.constant = max(minTabsX, editorX + 12)
    }

    /// newTabAt: 탐색기 "터미널에서 열기" — 그 폴더에서 새 터미널 탭
    private func setTerminal(_ show: Bool, newTabAt dir: String? = nil) {
        if show, !terminalVisible {
            rightSplit.addSubview(terminal)
            // 실행 직후 복원 시 레이아웃 전이면 높이가 0 → 터미널이 전체를 덮던 문제. 먼저 레이아웃 확정.
            window.contentView?.layoutSubtreeIfNeeded()
            rightSplit.adjustSubviews()
            rightSplit.setPosition(rightSplit.bounds.height / 2, ofDividerAt: 0)
            if let dir { terminal.newTab(cwd: dir) }
            else if terminal.isEmpty { terminal.newTab() } else { terminal.focus(terminal.activeTerm) }
        } else if show, let dir {
            terminal.newTab(cwd: dir)
        } else if !show {
            setEditor(true)
            terminal.removeFromSuperview()
            window.makeFirstResponder(editorFocusTarget)
        }
        updateFocusRing()
        state.terminal = show
        state.save()
    }

    // MARK: NSTextViewDelegate

    func undoManager(for view: NSTextView) -> UndoManager? { (panes.first { $0.textView === view }?.doc ?? doc)?.undo }

    func textDidChange(_ n: Notification) {
        doc?.dirty = true
        doc?.stats = nil
        updateStatus(dates: false)
        rulers.forEach { $0.updateWidth() }
        saveTimer?.invalidate()
        saveTimer = .scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.docs.forEach { $0.save() }; self?.updateStatus() }
        }
        highlightSoon()
    }

    func textViewDidChangeSelection(_ n: Notification) {
        updateStatus(dates: false)
        (n.object as? EditorView)?.refreshLineHighlight() // 현재 줄 강조 다시 그림
        rulers.forEach { $0.redraw() }
    }

    private func highlightSoon() {
        hlTimer?.invalidate()
        hlTimer = .scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let d = self.doc, d.media == nil else { return }
                // 한글 조합 중에 속성을 건드리면 조합이 깨지므로 끝날 때까지 미룬다
                if self.editing.hasMarkedText() { self.highlightSoon(); return }
                d.syntax.apply(to: d.storage, base: self.baseAttrs)
            }
        }
    }
}
