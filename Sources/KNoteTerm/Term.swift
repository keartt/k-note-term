import AppKit

/// 드롭된 파일들의 절대경로 텍스트. 파일시스템이 주는 한글은 자모 분해(NFD)라
/// 그대로 셸에 보내면 zsh 입력줄 폭 계산이 틀어져 깨짐 → NFC 로 합친다.
func dropText(_ urls: [URL], shell: Bool) -> String {
    let paths = urls.map { $0.path.precomposedStringWithCanonicalMapping }
    return shell ? paths.map(shellEscape).joined(separator: " ") + " " : paths.joined(separator: "\n")
}

func shellEscape(_ s: String) -> String {
    var out = ""
    for ch in s {
        if " ()'\"&;|<>$`\\!*?[]{}#~".contains(ch) { out.append("\\") }
        out.append(ch)
    }
    return out
}

/// 하단 터미널 영역: 탭 + 탭마다 분할 패널 트리 (GhosttyTerm 또는 중첩 ThinSplit)
final class TerminalArea: NSView {
    var onEmpty: (() -> Void)?
    private let bar = PillTabBar()
    private let content = NSView()
    private var tabs: [NSView] = []
    private var sel = 0
    private var names: [String?] = []   // 탭 별칭 (tabs 와 같은 순서)
    private weak var active: GhosttyTerm?
    /// 왼쪽 폴더 목록
    let list = TermBookmarkList()
    /// [폴더 목록 | 터미널] — 탐색기처럼 분할선으로 너비 조절 (최대 30%), 숨기면 목록을 뺌
    private let split = ThinSplit()
    private var listPending = false, applyingList = false
    var listWidth: CGFloat = 200
    var listVisible: Bool { list.superview != nil }
    var onListToggle: ((Bool) -> Void)?
    var onListResize: ((CGFloat) -> Void)?

    var isEmpty: Bool { tabs.isEmpty }
    var tabCount: Int { tabs.count }
    var paneCount: Int { current.map { terms(in: $0).count } ?? 0 }
    private var current: NSView? { tabs.indices.contains(sel) ? tabs[sel] : nil }
    var activeTerm: GhosttyTerm? {
        if let a = active, let c = current, a.isDescendant(of: c) { return a }
        return current.flatMap { terms(in: $0).first }
    }

    init() {
        super.init(frame: .zero)
        bar.onSelect = { [weak self] in self?.select($0) }
        bar.onClose = { [weak self] in self?.closeTab($0) }
        // 탭 별칭: 더블클릭 또는 우클릭 > 이름 지정. 비우면 자동 이름(현재 폴더)으로
        bar.editText = { [weak self] i in self?.tabTitle(i) ?? "" }
        bar.onRename = { [weak self] i, name in self?.setName(i, name) }
        bar.menuFor = { [weak self] i in self?.tabMenu(i) }
        // ssh 중인 탭은 민트 네트워크 아이콘 (별칭을 붙여도 표시)
        bar.iconFor = { [weak self] i in
            guard let self, let v = self.tabs[safe: i] else { return nil }
            let raw = self.terms(in: v).first?.title ?? ""
            return Self.shortTitle(raw).remote ? Self.sshIcon : nil
        }
        header = NSStackView(views: [
            IconButton("sidebar.left", "즐겨찾기 (터미널에서 ⌘B)", self, #selector(toggleList)),
            bar,
            IconButton("plus", "새 터미널 탭 (⌘T)", self, #selector(newTabAction)),
            IconButton("rectangle.split.2x1", "세로 분할 (⌘D)", self, #selector(splitVertical)),
            IconButton("rectangle.split.1x2", "가로 분할 (⌘⇧D)", self, #selector(splitHorizontal)),
            IconButton("chevron.down", "터미널 숨기기 (⌘⇧T)", nil, #selector(MainController.toggleTerminal)),
        ])
        header.spacing = 2
        header.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        header.style(bg: Theme.sunken)
        content.style(bg: Theme.bg)
        content.setContentHuggingPriority(.init(1), for: .vertical)
        content.setContentCompressionResistancePriority(.init(1), for: .vertical)
        let body = split
        split.isVertical = true
        split.maxFirstFraction = Self.maxListFraction
        split.addSubview(content)
        split.onResize = { [weak self] in
            guard let self, listVisible, !applyingList, !listPending, list.frame.width > 0 else { return }
            // 창을 줄여도 30% 를 넘지 않음
            let limit = (split.bounds.width * Self.maxListFraction).rounded(.down)
            if list.frame.width > limit + 1 { split.setPosition(limit, ofDividerAt: 0); return }
            listWidth = list.frame.width
            onListResize?(listWidth)
        }
        list.onRun = { [weak self] in self?.run($0, newTab: $1) }
        body.setContentHuggingPriority(.init(1), for: .vertical)
        body.setContentCompressionResistancePriority(.init(1), for: .vertical)
        // [헤더 / 선 / 본문] — 헤더는 창 맨 위 헤더로 빌려줄 수 있음 (그땐 본문이 맨 위부터)
        headerBox.pin(header)
        _ = fixed(headerBox, h: 36)
        // 헤더를 본문보다 위에 쌓음: 집중 모드에서 본문 위로 겹쳐 나올 수 있게
        for v in [body, headerBox, headerLine] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        bodyUnderHeader = body.topAnchor.constraint(equalTo: headerLine.bottomAnchor)
        bodyAtTop = body.topAnchor.constraint(equalTo: topAnchor)
        NSLayoutConstraint.activate([
            headerBox.topAnchor.constraint(equalTo: topAnchor),
            headerLine.topAnchor.constraint(equalTo: headerBox.bottomAnchor),
            bodyUnderHeader,
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
        ] + [headerBox, headerLine, body].flatMap { [
            $0.leadingAnchor.constraint(equalTo: leadingAnchor),
            $0.trailingAnchor.constraint(equalTo: trailingAnchor),
        ] })
    }

    private var header: NSStackView!
    private let headerBox = NSView(), headerLine = hairline()
    private var bodyUnderHeader: NSLayoutConstraint!, bodyAtTop: NSLayoutConstraint!
    var headerLent: Bool { header.superview !== headerBox }

    /// 헤더를 host(창 맨 위 헤더 칸)로 옮김, nil 이면 제자리로. 에디터를 숨기면 헤더가 두 줄이 되지 않게
    func lendHeader(to host: NSView?) {
        guard (host != nil) != headerLent else { return }
        header.removeFromSuperview()
        if let host {
            host.pin(header)
            header.layer?.backgroundColor = nil   // 창 헤더 배경을 그대로
        } else {
            headerBox.pin(header)
            header.layer?.backgroundColor = Theme.sunken.cgColor
        }
        placeHeader()
    }

    /// 집중 모드: 헤더 없이 터미널만. peekHeader 로 헤더를 본문 위에 잠깐 겹쳐 보여 줌
    var bare = false { didSet { peeking = false; placeHeader() } }
    private(set) var peeking = false

    func peekHeader(_ on: Bool) {
        guard bare, !headerLent, on != peeking else { return }
        peeking = on
        if on { headerBox.alphaValue = 0; headerBox.isHidden = false }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; headerBox.animator().alphaValue = on ? 1 : 0 }) { [weak self] in
            MainActor.assumeIsolated { if let self, !self.peeking { self.headerBox.isHidden = true } }
        }
    }

    private func placeHeader() {
        let away = headerLent || bare
        headerBox.alphaValue = 1
        headerBox.isHidden = away
        headerLine.isHidden = away
        NSLayoutConstraint.deactivate([away ? bodyUnderHeader : bodyAtTop])
        NSLayoutConstraint.activate([away ? bodyAtTop : bodyUnderHeader])
    }

    static let maxListFraction: CGFloat = 0.30

    @objc func toggleList() { setList(!listVisible) }
    func setList(_ show: Bool) {
        guard show != listVisible else { return }
        if show {
            split.addSubview(list, positioned: .below, relativeTo: nil)
            split.setHoldingPriority(.init(260), forSubviewAt: 0) // 창 크기가 바뀌어도 목록 너비 고정
            split.setHoldingPriority(.init(250), forSubviewAt: 1)
            listPending = true
            window?.contentView?.layoutSubtreeIfNeeded()
            applyListWidth()
        } else {
            list.removeFromSuperview()
            listPending = false
        }
        onListToggle?(show)
    }

    /// 저장된 너비 적용. 아직 레이아웃 전(폭 0)이면 layout() 에서
    private func applyListWidth() {
        guard listPending, split.bounds.width > 0 else { return }
        listPending = false
        applyingList = true
        split.adjustSubviews()
        split.setPosition(min(listWidth, (split.bounds.width * Self.maxListFraction).rounded(.down)), ofDividerAt: 0)
        applyingList = false
    }

    override func layout() {
        super.layout()
        applyListWidth()
    }

    /// 즐겨찾기 열기: 폴더 = cd (새 탭이면 그 폴더에서 새 탭), 명령 = 입력하고 실행 (새 탭이면 새 탭에서)
    func run(_ b: TermBookmark, newTab: Bool) {
        if newTab, !b.isCommand { self.newTab(cwd: b.path); return }
        let fresh = newTab || activeTerm == nil
        if fresh { self.newTab(cwd: nil) }
        guard let t = activeTerm else { return }
        focus(t)
        // 새 탭은 셸 프롬프트가 뜬 뒤에 입력 (먼저 치면 명령이 두 번 찍힘)
        let start = Date()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak t] tm in
            guard let t else { tm.invalidate(); return }
            if fresh, t.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, Date().timeIntervalSince(start) < 3 { return }
            tm.invalidate()
            t.typeLine(b.command)
        }.fire()
    }
    required init?(coder: NSCoder) { fatalError() }

    func terms(in v: NSView) -> [GhosttyTerm] {
        if let t = v as? GhosttyTerm { return [t] }
        return v.subviews.flatMap(terms)
    }

    func noteFocus(_ r: NSResponder?) {
        if let t = r as? GhosttyTerm, t.isDescendant(of: self) { active = t }
    }

    func focus(_ t: GhosttyTerm?) {
        guard let t else { return }
        active = t
        window?.makeFirstResponder(t)
    }

    @objc func newTabAction() { newTab(cwd: nil) }
    func newTab() { newTab(cwd: nil) }

    /// cwd 없으면 현재 패널의 작업 폴더를 이어받음
    func newTab(cwd: String?) {
        let t = makeTerm(inherit: cwd == nil ? activeTerm : nil, split: false, cwd: cwd)
        tabs.append(t)
        names.append(nil)
        show(tabs.count - 1)
        focus(t)
    }

    func select(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        show(i)
        focus(activeTerm)
    }

    func step(_ d: Int) { if !tabs.isEmpty { select((sel + d + tabs.count) % tabs.count) } }

    func stepPane(_ d: Int) {
        guard let c = current, let a = activeTerm else { return }
        let all = terms(in: c), i = all.firstIndex { $0 === a } ?? 0
        focus(all[(i + d + all.count) % all.count])
    }

    @objc func splitVertical() { split(vertical: true) }
    @objc func splitHorizontal() { split(vertical: false) }

    /// 활성 패널을 [기존 | 새 패널] 분할 뷰로 교체 (분할은 항상 2개짜리로 중첩)
    func split(vertical: Bool) {
        guard let a = activeTerm, let parent = a.superview else { newTab(); return }
        let t = makeTerm(inherit: a, split: true, cwd: nil), sp = ThinSplit()
        sp.isVertical = vertical
        sp.frame = a.frame
        sp.autoresizingMask = a.autoresizingMask
        if let i = tabs.firstIndex(where: { $0 === a }) { tabs[i] = sp }
        parent.replaceSubview(a, with: sp)
        sp.addSubview(a)
        sp.addSubview(t)
        sp.adjustSubviews()
        sp.setPosition((vertical ? sp.bounds.width : sp.bounds.height) / 2, ofDividerAt: 0)
        focus(t)
    }

    func closePane() {
        guard let t = activeTerm else { return }
        t.kill()
        remove(t)
    }

    func closeTab(_ i: Int) {
        terms(in: tabs[i]).forEach { $0.kill() }
        dropTab(i)
    }

    func clear() { activeTerm?.clear() }

    func changeFont(_ d: CGFloat?) {
        let a = d == nil ? "reset_font_size" : d! > 0 ? "increase_font_size:1" : "decrease_font_size:1"
        tabs.flatMap(terms).forEach { $0.action(a) }
    }

    // MARK: 내부

    private func makeTerm(inherit: GhosttyTerm?, split: Bool, cwd: String?) -> GhosttyTerm {
        let t = GhosttyTerm(inherit: inherit, split: split, cwd: cwd)
        t.onExit = { [weak self, weak t] in if let t { self?.remove(t) } }
        t.onTitle = { [weak self] in self?.reloadBar() }
        return t
    }

    private func show(_ i: Int) {
        sel = i
        content.subviews.forEach { $0.removeFromSuperview() }
        let v = tabs[i]
        v.frame = content.bounds // 여백은 ghostty window-padding
        v.autoresizingMask = [.width, .height]
        content.addSubview(v)
        reloadBar()
    }

    private func dropTab(_ i: Int) {
        let shown = current
        tabs.remove(at: i)
        names.remove(at: i)
        if tabs.isEmpty {
            content.subviews.forEach { $0.removeFromSuperview() }
            onEmpty?()
        } else if let shown, let j = tabs.firstIndex(where: { $0 === shown }) {
            sel = j
            reloadBar()
        } else {
            select(min(i, tabs.count - 1))
        }
    }

    private func remove(_ t: GhosttyTerm) {
        if let i = tabs.firstIndex(where: { $0 === t }) { dropTab(i); return }
        guard let sp = t.superview as? NSSplitView else { return }
        t.removeFromSuperview()
        // 남은 하나로 분할 뷰를 대체
        guard let other = sp.subviews.first else { return }
        other.removeFromSuperview()
        other.frame = sp.frame
        other.autoresizingMask = sp.autoresizingMask
        if let i = tabs.firstIndex(where: { $0 === sp }) { tabs[i] = other }
        sp.superview?.replaceSubview(sp, with: other)
        if let c = current, other.isDescendant(of: c) { focus(terms(in: other).first) }
        reloadBar()
    }

    /// 사용자가 붙인 별칭이 있으면 그것, 없으면 셸이 알려준 제목(현재 폴더)
    func tabTitle(_ i: Int) -> String {
        if let n = names[safe: i] ?? nil { return n }
        let t = Self.shortTitle(tabs[safe: i].flatMap { terms(in: $0).first?.title } ?? "").text
        return t.isEmpty ? "터미널 \(i + 1)" : t
    }

    /// 이 Mac 의 호스트 이름 (zsh %m 처럼 첫 . 앞까지)
    static let localHost: String = {
        var b = [CChar](repeating: 0, count: 256)
        gethostname(&b, 255)
        return String(cString: b).split(separator: ".").first.map { $0.lowercased() } ?? ""
    }()

    /// 셸 제목 "user@host:경로" → 이 Mac 이면 경로만, 다른 호스트면 "host:경로" + ssh 표시.
    /// 원격 셸이 제목을 안 바꾸면 로컬 zsh 가 넣은 "ssh …" 가 그대로 남으므로 그것도 ssh 로 봄
    static func shortTitle(_ raw: String) -> (text: String, remote: Bool) {
        if raw.hasPrefix("ssh ") { return (raw, true) }
        guard let at = raw.firstIndex(of: "@"), !raw[..<at].contains(" "),
              let colon = raw[at...].firstIndex(of: ":") else { return (raw, false) }
        let host = raw[raw.index(after: at)..<colon], path = String(raw[raw.index(after: colon)...])
        if host.lowercased() == localHost { return (path, false) }
        return ("\(host):\(path)", true)
    }
    private static let sshIcon = NSImage(systemSymbolName: "network", accessibilityDescription: "SSH")?
        .withSymbolConfiguration(.init(paletteColors: [Theme.accent]))

    var tabTitles: [String] { tabs.indices.map(tabTitle) }
    func beginRename(_ i: Int) { bar.beginEdit(i) }

    func setName(_ i: Int, _ name: String) {
        guard names.indices.contains(i) else { return }
        names[i] = name.isEmpty ? nil : name
        reloadBar()
        focus(activeTerm)
    }

    private func tabMenu(_ i: Int) -> NSMenu {
        let m = NSMenu()
        m.addItem(ClosureMenuItem("이름 지정") { [weak self] in self?.select(i); self?.bar.beginEdit(i) })
        if names[safe: i] ?? nil != nil { m.addItem(ClosureMenuItem("이름 지우기") { [weak self] in self?.setName(i, "") }) }
        m.addItem(.separator())
        m.addItem(ClosureMenuItem("탭 닫기") { [weak self] in self?.closeTab(i) })
        return m
    }

    private func reloadBar() {
        bar.set(tabs.enumerated().map { i, v in
            let n = terms(in: v).count, name = tabTitle(i)
            return (n > 1 ? "\(name) (\(n))" : name, terms(in: v).first?.pwd ?? name)
        }, selected: sel)
    }
}
