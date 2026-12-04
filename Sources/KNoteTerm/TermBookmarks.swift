import AppKit

/// 터미널 왼쪽 즐겨찾기 항목: 폴더(클릭하면 cd) 또는 명령 alias(클릭하면 그 명령 실행)
struct TermBookmark: Codable, Equatable {
    var id = UUID().uuidString
    var name = ""
    var path = ""
    var cmd: String?                      // 있으면 명령 항목 (예전 state.json 엔 없음 → 옵셔널)
    var newTab = false                    // 클릭 시 새 탭에서 (false = 현재 터미널)

    var isCommand: Bool { cmd != nil }
    var command: String { cmd ?? "cd " + shellEscape(path) }
    var icon: NSImage? { FileIcons.image(for: URL(fileURLWithPath: isCommand ? "x.sh" : path), isDir: !isCommand, open: false) }
}

/// 터미널 왼쪽 즐겨찾기 목록 (터미널 포커스에서 ⌘B 또는 터미널 탭 줄 왼쪽 버튼). 모양은 탐색기와 같게
final class TermBookmarkList: NSView {
    var items: [TermBookmark] = [] { didSet { reload() } }
    var onChange: (([TermBookmark]) -> Void)?
    /// (항목, 새 탭에서)
    var onRun: ((TermBookmark, Bool) -> Void)?
    private let stack = NSStackView()
    private let hint = label("+ 로 자주 가는 폴더나\n명령(alias)을 추가하세요", Theme.ui(11), Theme.fgSubtle)
    private let addBtn = IconButton("plus", "폴더 · 명령 추가", nil, #selector(addMenu), size: 20, point: 10)

    init() {
        super.init(frame: .zero)
        style(bg: Theme.sunken)
        addBtn.target = self
        addBtn.hoverTint = Theme.accent
        let title = label("즐겨찾기", Theme.ui(11), Theme.fgSubtle)
        let header = NSStackView(views: [title, spacer(), addBtn])
        header.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8)
        _ = fixed(header, h: 34)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        hint.maximumNumberOfLines = 0
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.pin(stack, insets: .init(top: 4, left: 6, bottom: 6, right: 6))
        scroll.documentView = doc
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            doc.topAnchor.constraint(equalTo: clip.topAnchor),
        ])
        pin(column([header, hairline(), scroll]))
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func reload() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if items.isEmpty {
            let box = NSView()
            box.pin(hint, insets: .init(top: 6, left: 6, bottom: 0, right: 0))
            stack.addArrangedSubview(box)
            return
        }
        for (i, b) in items.enumerated() {
            let r = BookmarkRow(b)
            r.onClick = { [weak self] in self?.onRun?(b, b.newTab) }
            r.menuFor = { [weak self] in self?.rowMenu(i) }
            stack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func changed(_ new: [TermBookmark]) {
        items = new
        onChange?(new)
    }

    @objc private func addMenu() {
        let m = NSMenu()
        m.addItem(ClosureMenuItem("폴더 추가…") { [weak self] in self?.add(TermBookmark()) })
        m.addItem(ClosureMenuItem("명령(alias) 추가…") { [weak self] in self?.add(TermBookmark(cmd: "")) })
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: addBtn.bounds.maxY + 4), in: addBtn)
    }

    private func add(_ b: TermBookmark) {
        guard let b = Self.edit(b, isNew: true) else { return }
        changed(items + [b])
    }

    private func rowMenu(_ i: Int) -> NSMenu {
        let m = NSMenu()
        let b = items[i]
        m.addItem(ClosureMenuItem(b.isCommand ? "현재 터미널에서 실행" : "현재 터미널에서 열기") { [weak self] in self?.onRun?(b, false) })
        m.addItem(ClosureMenuItem(b.isCommand ? "새 탭에서 실행" : "새 탭에서 열기") { [weak self] in self?.onRun?(b, true) })
        m.addItem(.separator())
        m.addItem(ClosureMenuItem("편집…") { [weak self] in
            guard let self, let e = Self.edit(b, isNew: false), let j = items.firstIndex(where: { $0.id == b.id }) else { return }
            var all = items
            all[j] = e
            changed(all)
        })
        m.addItem(ClosureMenuItem("삭제") { [weak self] in
            guard let self else { return }
            changed(items.filter { $0.id != b.id })
        })
        return m
    }

    /// 추가·편집 창. 확인 = 고친 항목, 취소 = nil
    static func edit(_ b: TermBookmark, isNew: Bool) -> TermBookmark? {
        let isCmd = b.isCommand
        let a = NSAlert()
        a.messageText = (isNew ? "" : "편집: ") + (isCmd ? "명령(alias)" : "폴더")
        a.informativeText = isCmd ? "클릭하면 터미널에 이 명령을 입력하고 실행합니다." : "클릭하면 터미널이 이 폴더로 이동합니다."
        a.addButton(withTitle: isNew ? "추가" : "저장")
        a.addButton(withTitle: "취소")
        func field(_ s: String, _ ph: String = "") -> NSTextField {
            let f = NSTextField(string: s)
            f.placeholderString = ph
            f.widthAnchor.constraint(equalToConstant: 260).isActive = true
            return f
        }
        let name = field(b.name, isCmd ? "비우면 명령 그대로" : "비우면 폴더 이름")
        let cmd = field(b.cmd ?? "", "예: ssh user@host, npm run dev")
        let path = field(b.path, "/Users/…")
        let pick = ClosureButton("선택…") {
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = false
            if p.runModal() == .OK, let u = p.url { path.stringValue = u.path.precomposedStringWithCanonicalMapping }
        }
        let open = NSPopUpButton()
        open.addItems(withTitles: ["현재 터미널", "새 탭"])
        open.selectItem(at: b.newTab ? 1 : 0)
        let rows: [[NSView]] = isCmd
            ? [[label("이름", Theme.ui(12)), name], [label("명령", Theme.ui(12)), cmd], [label("클릭하면", Theme.ui(12)), open]]
            : [[label("이름", Theme.ui(12)), name], [label("경로", Theme.ui(12)), path], [NSView(), pick], [label("클릭하면", Theme.ui(12)), open]]
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.frame.size = grid.fittingSize
        a.accessoryView = grid
        a.window.initialFirstResponder = isNew ? (isCmd ? cmd : path) : name
        while true {
            guard a.runModal() == .alertFirstButtonReturn else { return nil }
            var e = b
            e.newTab = open.indexOfSelectedItem == 1
            let trim = { (f: NSTextField) in f.stringValue.trimmingCharacters(in: .whitespaces) }
            if isCmd {
                guard !trim(cmd).isEmpty else { NSSound.beep(); continue }
                e.cmd = trim(cmd)
                e.name = trim(name).isEmpty ? trim(cmd) : trim(name)
            } else {
                var dir: ObjCBool = false
                e.path = (trim(path) as NSString).expandingTildeInPath
                guard FileManager.default.fileExists(atPath: e.path, isDirectory: &dir), dir.boolValue else { NSSound.beep(); continue }
                e.name = trim(name).isEmpty ? (e.path as NSString).lastPathComponent : trim(name)
            }
            return e
        }
    }
}

/// 목록 한 줄: 탐색기 트리와 같은 모양 (26pt, 컬러 아이콘 16, 13pt 글자, 호버 = 둥근 강조)
private final class BookmarkRow: NSView {
    var onClick: (() -> Void)?
    var menuFor: (() -> NSMenu?)?
    init(_ b: TermBookmark) {
        super.init(frame: .zero)
        toolTip = b.isCommand ? b.cmd : b.path
        let icon = NSImageView(image: b.icon ?? NSImage())
        _ = fixed(icon, w: 16, h: 16)
        let name = label(b.name, Theme.ui(13), Theme.fg)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [icon, name])
        row.spacing = 6
        pin(row, insets: .init(top: 0, left: 8, bottom: 0, right: 8))
        _ = fixed(self, h: 26)
        style(radius: Theme.rControl)
    }
    required init?(coder: NSCoder) { fatalError() }
    // 더블클릭의 두 번째 누름은 무시 (명령이 두 번 입력되지 않게)
    override func mouseDown(with e: NSEvent) { if e.clickCount == 1 { onClick?() } }
    override func menu(for event: NSEvent) -> NSMenu? { menuFor?() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { layer?.backgroundColor = Theme.hover.cgColor }
    override func mouseExited(with e: NSEvent) { layer?.backgroundColor = nil }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

final class ClosureButton: NSButton {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}
