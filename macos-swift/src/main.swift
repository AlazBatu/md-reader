import Cocoa
import WebKit
import UniformTypeIdentifiers

// MARK: - Preferences

@MainActor
final class Prefs {
    static let shared = Prefs()
    private let defaults = UserDefaults.standard

    var theme: String {
        get { defaults.string(forKey: "theme") ?? "auto" }
        set { defaults.set(newValue, forKey: "theme") }
    }

    var font: String {
        get { defaults.string(forKey: "font") ?? "sans" }
        set { defaults.set(newValue, forKey: "font") }
    }

    var fontSize: Int {
        get {
            let v = defaults.integer(forKey: "fontSize")
            return v == 0 ? 17 : max(13, min(26, v))
        }
        set { defaults.set(max(13, min(26, newValue)), forKey: "fontSize") }
    }

    var recentPaths: [String] {
        get {
            let saved = defaults.stringArray(forKey: "recentPaths") ?? []
            return saved.filter { FileManager.default.fileExists(atPath: $0) }
        }
        set {
            defaults.set(Array(newValue.prefix(8)), forKey: "recentPaths")
        }
    }

    func addRecent(_ url: URL) {
        let path = url.standardizedFileURL.path
        var list = recentPaths.filter { $0 != path }
        list.insert(path, at: 0)
        recentPaths = list
    }

    func asDict() -> [String: Any] {
        ["theme": theme, "font": font, "fontSize": fontSize]
    }
}

// MARK: - File Watcher (supports atomic editor saves)

final class FileWatcher {
    private let url: URL
    private let onChange: @Sendable () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var debounceWork: DispatchWorkItem?
    private let queue = DispatchQueue(label: "com.batuhan.mdreader.filewatcher")

    init(url: URL, onChange: @escaping @Sendable () -> Void) {
        self.url = url
        self.onChange = onChange
        start()
    }

    deinit {
        stop()
    }

    private func start() {
        queue.async { [weak self] in
            self?.attach()
        }
    }

    private func attach() {
        teardownSource()
        let path = url.path
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        fd = descriptor

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: queue
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = src.data
            let needsReattach = flags.contains(.rename) || flags.contains(.delete)
            self.scheduleReload(reattach: needsReattach)
        }
        src.setCancelHandler { [weak self] in
            if let fd = self?.fd, fd >= 0 {
                close(fd)
                self?.fd = -1
            }
        }
        source = src
        src.resume()
    }

    private func scheduleReload(reattach: Bool) {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if reattach {
                self.attach()
            }
            self.onChange()
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func teardownSource() {
        if let src = source {
            source = nil
            src.cancel()
        } else if fd >= 0 {
            close(fd)
            fd = -1
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.debounceWork?.cancel()
            self?.teardownSource()
        }
    }
}

// MARK: - Droppable WebView

final class DroppableWebView: WKWebView {
    var onDropFiles: (([URL]) -> Void)?
    var onDraggingChanged: ((Bool) -> Void)?

    private static let acceptedExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext", "txt"
    ]

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func extractMarkdownURLs(from sender: NSDraggingInfo) -> [URL] {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL] else { return [] }
        return urls.filter { url in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                return false
            }
            let ext = url.pathExtension.lowercased()
            return Self.acceptedExtensions.contains(ext) || ext.isEmpty
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractMarkdownURLs(from: sender)
        if !urls.isEmpty {
            onDraggingChanged?(true)
            return .copy
        }
        return []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDraggingChanged?(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onDraggingChanged?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDraggingChanged?(false)
        let urls = extractMarkdownURLs(from: sender)
        guard !urls.isEmpty else { return false }
        onDropFiles?(urls)
        return true
    }
}

// MARK: - Reader Window Controller

@MainActor
final class ReaderWindowController: NSWindowController, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private(set) var fileURL: URL?
    private var webView: DroppableWebView!
    private var watcher: FileWatcher?
    private var isWebReady = false
    private var pendingRender = false
    private var lastContent: String?
    private weak var appDelegate: AppDelegate?

    init(fileURL: URL?, appDelegate: AppDelegate) {
        self.fileURL = fileURL?.standardizedFileURL
        self.appDelegate = appDelegate

        let initialRect = NSRect(x: 0, y: 0, width: 900, height: 740)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let win = NSWindow(contentRect: initialRect, styleMask: style, backing: .buffered, defer: false)
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.minSize = NSSize(width: 480, height: 420)
        win.isReleasedWhenClosed = false
        win.tabbingMode = .preferred

        super.init(window: win)
        win.delegate = self

        setupWebView()
        applyWindowTheme()

        if let url = self.fileURL {
            win.title = url.lastPathComponent
            win.representedURL = url
            startWatching(url)
        } else {
            win.title = "MDReader"
        }

        win.center()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        watcher?.stop()
    }

    private func setupWebView() {
        guard let win = window else { return }
        let config = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(self, name: "mdreader")
        config.userContentController = ucc
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

        let wv = DroppableWebView(frame: win.contentView?.bounds ?? .zero, configuration: config)
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")

        wv.onDraggingChanged = { [weak self] dragging in
            self?.evalJS("window.MDReader && window.MDReader.setDragging(\(dragging ? "true" : "false"))")
        }
        wv.onDropFiles = { [weak self] urls in
            guard let self, let app = self.appDelegate else { return }
            if let first = urls.first {
                self.loadFile(first)
                app.recordRecent(first)
            }
            for extra in urls.dropFirst() {
                app.openFile(extra)
            }
        }

        win.contentView = wv
        self.webView = wv

        if let htmlURL = Bundle.main.url(forResource: "reader", withExtension: "html") {
            wv.loadFileURL(htmlURL, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        }
    }

    func applyWindowTheme() {
        guard let win = window else { return }
        switch Prefs.shared.theme {
        case "dark":
            win.appearance = NSAppearance(named: .darkAqua)
            win.backgroundColor = NSColor(red: 0.090, green: 0.090, blue: 0.098, alpha: 1.0)
        case "sepia":
            win.appearance = NSAppearance(named: .aqua)
            win.backgroundColor = NSColor(red: 0.965, green: 0.945, blue: 0.902, alpha: 1.0)
        case "light":
            win.appearance = NSAppearance(named: .aqua)
            win.backgroundColor = NSColor(red: 0.988, green: 0.988, blue: 0.980, alpha: 1.0)
        default:
            win.appearance = nil
            win.backgroundColor = .windowBackgroundColor
        }
        pushPrefsToWeb()
    }

    func pushPrefsToWeb() {
        guard isWebReady else { return }
        if let json = encodeJSON(Prefs.shared.asDict()) {
            evalJS("window.MDReader && window.MDReader.applyPrefs(\(json))")
        }
    }

    func pushRecentsToWeb() {
        guard isWebReady, fileURL == nil else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let items: [[String: String]] = Prefs.shared.recentPaths.map { p in
            let url = URL(fileURLWithPath: p)
            let display = p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
            return ["name": url.lastPathComponent, "path": p, "displayPath": display]
        }
        if let json = encodeJSON(items) {
            evalJS("window.MDReader && window.MDReader.renderRecents(\(json))")
        }
    }

    func loadFile(_ url: URL, preserveScroll: Bool = false) {
        let stdURL = url.standardizedFileURL
        let changedFile = (self.fileURL != stdURL)
        self.fileURL = stdURL
        self.lastContent = nil

        window?.title = stdURL.lastPathComponent
        window?.representedURL = stdURL

        if changedFile {
            startWatching(stdURL)
        }

        if isWebReady {
            renderCurrentFile(preserveScroll: preserveScroll)
        } else {
            pendingRender = true
        }
    }

    func reloadFromDisk(preserveScroll: Bool = true) {
        renderCurrentFile(preserveScroll: preserveScroll)
    }

    private func startWatching(_ url: URL) {
        watcher?.stop()
        watcher = FileWatcher(url: url) { [weak self] in
            Task { @MainActor in
                self?.renderCurrentFile(preserveScroll: true, onlyIfChanged: true)
            }
        }
    }

    private func renderCurrentFile(preserveScroll: Bool, onlyIfChanged: Bool = false) {
        guard let url = fileURL else {
            pushRecentsToWeb()
            return
        }
        guard let content = (try? String(contentsOf: url, encoding: .utf8))
                ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else {
            return
        }
        if onlyIfChanged, content == lastContent {
            return
        }
        lastContent = content

        let meta: [String: String] = [
            "fileName": url.lastPathComponent,
            "baseDir": url.deletingLastPathComponent().path
        ]
        guard let mdJSON = encodeJSON(content),
              let metaJSON = encodeJSON(meta) else { return }

        evalJS("window.MDReader && window.MDReader.render(\(mdJSON), \(metaJSON), \(preserveScroll ? "true" : "false"))")
    }

    // MARK: - Actions invoked from menu

    func toggleTOC() { evalJS("window.MDReader && window.MDReader.toggleTOC()") }
    func toggleFont() { evalJS("window.MDReader && window.MDReader.toggleFont()") }
    func adjustFontSize(_ delta: Int) { evalJS("window.MDReader && window.MDReader.adjustFontSize(\(delta))") }
    func openFind() { evalJS("window.MDReader && window.MDReader.openFind()") }

    func printDocument() {
        guard let win = window else { return }
        let printInfo = NSPrintInfo.shared.copy() as! NSPrintInfo
        printInfo.horizontalPagination = .fit
        printInfo.verticalPagination = .automatic
        printInfo.topMargin = 36
        printInfo.bottomMargin = 36
        printInfo.leftMargin = 36
        printInfo.rightMargin = 36
        let op = webView.printOperation(with: printInfo)
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        op.runModal(for: win, delegate: nil, didRun: nil, contextInfo: nil)
    }

    func revealInFinder() {
        guard let url = fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        let payload = body["payload"]

        switch action {
        case "ready":
            isWebReady = true
            pushPrefsToWeb()
            if pendingRender || fileURL != nil {
                pendingRender = false
                renderCurrentFile(preserveScroll: false)
            } else {
                pushRecentsToWeb()
            }
        case "setTheme":
            if let t = payload as? String {
                Prefs.shared.theme = t
                appDelegate?.syncAllWindowThemes()
            }
        case "setFont":
            if let f = payload as? String {
                Prefs.shared.font = f
                appDelegate?.syncAllWindowPrefs()
            }
        case "setFontSize":
            if let sz = payload as? Int {
                Prefs.shared.fontSize = sz
                appDelegate?.syncAllWindowPrefs()
            }
        case "openDialog":
            appDelegate?.showOpenPanel(in: self)
        case "openPath":
            if let p = payload as? String {
                let url = URL(fileURLWithPath: p)
                if FileManager.default.fileExists(atPath: url.path) {
                    loadFile(url)
                    appDelegate?.recordRecent(url)
                }
            }
        case "openExternal":
            if let href = payload as? String, let url = URL(string: href) {
                NSWorkspace.shared.open(url)
            }
        case "openRelative":
            if let dict = payload as? [String: String],
               let href = dict["href"],
               let baseDir = dict["baseDir"] {
                let cleanHref = href.components(separatedBy: "#").first ?? href
                let target = URL(fileURLWithPath: cleanHref, relativeTo: URL(fileURLWithPath: baseDir, isDirectory: true)).standardizedFileURL
                if FileManager.default.fileExists(atPath: target.path) {
                    let ext = target.pathExtension.lowercased()
                    if ["md", "markdown", "mdown", "mkd", "txt"].contains(ext) {
                        loadFile(target)
                        appDelegate?.recordRecent(target)
                    } else {
                        NSWorkspace.shared.open(target)
                    }
                }
            }
        case "copyText":
            if let text = payload as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        case "startDrag":
            if let event = NSApp.currentEvent {
                window?.performDrag(with: event)
            }
        case "zoomWindow":
            window?.performZoom(nil)
        default:
            break
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
            if url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        watcher?.stop()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "mdreader")
        appDelegate?.windowClosed(self)
    }

    // MARK: - Helpers

    private func evalJS(_ script: String) {
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    private func encodeJSON(_ value: Any) -> String? {
        if let str = value as? String {
            guard let data = try? JSONEncoder().encode(str) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [ReaderWindowController] = []
    private var didOpenFilesAtLaunch = false
    private var recentMenu: NSMenu?
    private var cascadePoint: NSPoint = .zero

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        // Support CLI file arguments (e.g. MDReader /path/to/file.md)
        let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
        for arg in args {
            let url = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath).standardizedFileURL
            if FileManager.default.fileExists(atPath: url.path) {
                didOpenFilesAtLaunch = true
                openFile(url)
            }
        }

        if !didOpenFilesAtLaunch && controllers.isEmpty {
            openEmptyWindow()
        }

        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        didOpenFilesAtLaunch = true
        for url in urls where url.isFileURL {
            openFile(url)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openEmptyWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Window Management

    @discardableResult
    func openEmptyWindow() -> ReaderWindowController {
        let ctrl = ReaderWindowController(fileURL: nil, appDelegate: self)
        registerAndShow(ctrl)
        return ctrl
    }

    func openFile(_ url: URL) {
        let stdURL = url.standardizedFileURL
        // Focus existing window if same file is already open
        if let existing = controllers.first(where: { $0.fileURL == stdURL }) {
            existing.reloadFromDisk(preserveScroll: true)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        // Reuse an empty welcome window if available
        if let empty = controllers.first(where: { $0.fileURL == nil }) {
            empty.loadFile(stdURL)
            empty.window?.makeKeyAndOrderFront(nil)
            recordRecent(stdURL)
            return
        }
        let ctrl = ReaderWindowController(fileURL: stdURL, appDelegate: self)
        registerAndShow(ctrl)
        recordRecent(stdURL)
    }

    private func registerAndShow(_ ctrl: ReaderWindowController) {
        controllers.append(ctrl)
        if let win = ctrl.window {
            if controllers.count > 1 {
                cascadePoint = win.cascadeTopLeft(from: cascadePoint)
            } else {
                cascadePoint = win.cascadeTopLeft(from: .zero)
            }
            win.makeKeyAndOrderFront(nil)
        }
    }

    func windowClosed(_ ctrl: ReaderWindowController) {
        controllers.removeAll { $0 === ctrl }
    }

    func recordRecent(_ url: URL) {
        Prefs.shared.addRecent(url)
        rebuildRecentMenu()
        for c in controllers where c.fileURL == nil {
            c.pushRecentsToWeb()
        }
    }

    func syncAllWindowThemes() {
        for c in controllers {
            c.applyWindowTheme()
        }
    }

    func syncAllWindowPrefs() {
        for c in controllers {
            c.pushPrefsToWeb()
        }
    }

    private var activeController: ReaderWindowController? {
        guard let key = NSApp.keyWindow else { return controllers.first }
        return controllers.first { $0.window === key }
    }

    func showOpenPanel(in target: ReaderWindowController? = nil) {
        let panel = NSOpenPanel()
        panel.title = "Markdown Dosyası Aç"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.plainText]
        if let md = UTType(filenameExtension: "md") { types.insert(md, at: 0) }
        if let markdown = UTType(filenameExtension: "markdown") { types.insert(markdown, at: 0) }
        panel.allowedContentTypes = types

        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        if let target, target.fileURL == nil, let first = urls.first {
            target.loadFile(first)
            recordRecent(first)
            for extra in urls.dropFirst() {
                openFile(extra)
            }
        } else {
            for url in urls {
                openFile(url)
            }
        }
    }

    // MARK: - Menu Bar

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "MDReader Hakkında", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "MDReader'ı Gizle", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Diğerlerini Gizle", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Tümünü Göster", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "MDReader'dan Çık", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "Dosya")
        fileMenu.addItem(withTitle: "Yeni Pencere", action: #selector(menuNewWindow), keyEquivalent: "n")
        fileMenu.addItem(withTitle: "Aç…", action: #selector(menuOpen), keyEquivalent: "o")

        let recentsItem = NSMenuItem(title: "Son Açılanlar", action: nil, keyEquivalent: "")
        let recentsSub = NSMenu(title: "Son Açılanlar")
        recentsItem.submenu = recentsSub
        recentMenu = recentsSub
        fileMenu.addItem(recentsItem)
        rebuildRecentMenu()

        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Yenile", action: #selector(menuReload), keyEquivalent: "r")
        let revealItem = fileMenu.addItem(withTitle: "Finder'da Göster", action: #selector(menuRevealInFinder), keyEquivalent: "r")
        revealItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Yazdır / PDF…", action: #selector(menuPrint), keyEquivalent: "p")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Pencereyi Kapat", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Düzen")
        editMenu.addItem(withTitle: "Kopyala", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Tümünü Seç", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Belgede Ara…", action: #selector(menuFind), keyEquivalent: "f")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "Görünüm")
        viewMenu.addItem(withTitle: "İçindekiler", action: #selector(menuToggleTOC), keyEquivalent: "t")
        let fontItem = viewMenu.addItem(withTitle: "Yazı Tipi (Sans / Serif)", action: #selector(menuToggleFont), keyEquivalent: "f")
        fontItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Yazıyı Büyüt", action: #selector(menuZoomIn), keyEquivalent: "+")
        viewMenu.addItem(withTitle: "Yazıyı Küçült", action: #selector(menuZoomOut), keyEquivalent: "-")
        viewMenu.addItem(withTitle: "Varsayılan Boyut", action: #selector(menuZoomReset), keyEquivalent: "0")
        viewMenu.addItem(.separator())

        let themeItem = NSMenuItem(title: "Tema", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu(title: "Tema")
        for (title, key) in [("Sistem (Otomatik)", "auto"), ("Açık", "light"), ("Sepya (Kağıt)", "sepia"), ("Koyu", "dark")] {
            let mi = NSMenuItem(title: title, action: #selector(menuSelectTheme(_:)), keyEquivalent: "")
            mi.representedObject = key
            themeMenu.addItem(mi)
        }
        themeItem.submenu = themeMenu
        viewMenu.addItem(themeItem)

        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Window menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "Pencere")
        winMenu.addItem(withTitle: "Simge Durumuna Küçült", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "Büyüt", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = winMenu
    }

    private func rebuildRecentMenu() {
        guard let menu = recentMenu else { return }
        menu.removeAllItems()
        let recents = Prefs.shared.recentPaths
        if recents.isEmpty {
            let empty = NSMenuItem(title: "Boş", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for path in recents {
            let url = URL(fileURLWithPath: path)
            let mi = NSMenuItem(title: url.lastPathComponent, action: #selector(menuOpenRecent(_:)), keyEquivalent: "")
            mi.representedObject = path
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Listeyi Temizle", action: #selector(menuClearRecents), keyEquivalent: "")
    }

    // MARK: - Menu Selectors

    @objc private func menuNewWindow() { openEmptyWindow() }
    @objc private func menuOpen() { showOpenPanel(in: activeController) }
    @objc private func menuReload() { activeController?.reloadFromDisk(preserveScroll: true) }
    @objc private func menuRevealInFinder() { activeController?.revealInFinder() }
    @objc private func menuPrint() { activeController?.printDocument() }
    @objc private func menuFind() { activeController?.openFind() }
    @objc private func menuToggleTOC() { activeController?.toggleTOC() }
    @objc private func menuToggleFont() { activeController?.toggleFont() }
    @objc private func menuZoomIn() { activeController?.adjustFontSize(1) }
    @objc private func menuZoomOut() { activeController?.adjustFontSize(-1) }
    @objc private func menuZoomReset() { activeController?.adjustFontSize(0) }

    @objc private func menuSelectTheme(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        Prefs.shared.theme = key
        syncAllWindowThemes()
    }

    @objc private func menuOpenRecent(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        openFile(URL(fileURLWithPath: path))
    }

    @objc private func menuClearRecents() {
        Prefs.shared.recentPaths = []
        rebuildRecentMenu()
        for c in controllers where c.fileURL == nil {
            c.pushRecentsToWeb()
        }
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let appDelegate = AppDelegate()
    app.delegate = appDelegate
    app.run()
}
