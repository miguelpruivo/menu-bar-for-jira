import AppKit

let tokenURL = URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")!
let keychainService = "mbfj"
let bundleID = Bundle.main.bundleIdentifier ?? "mbfj"
let home = FileManager.default.homeDirectoryForCurrentUser
let stateDir = home.appendingPathComponent("Library/Application Support/mbfj")
let stateURL = stateDir.appendingPathComponent("state.json")
let configURL = stateDir.appendingPathComponent("config.json")
let logURL = home.appendingPathComponent("Library/Logs/mbfj.log")
let scriptPath = Bundle.main.path(forResource: "mbfj", ofType: "py") ?? ""
let pollerLabel = "\(bundleID).poller"
let loginLabel = "\(bundleID).login"
/// The app's language as macOS picked it from the user's preferred languages; also handed to the script.
let language = Bundle.main.preferredLocalizations.first ?? "en"

func L(_ key: String, _ args: CVarArg...) -> String {
    let format = NSLocalizedString(key, comment: "")
    return args.isEmpty ? format : String(format: format, arguments: args)
}

/// SF Symbols offered for the menu bar, with the key of their localized name.
let menuBarIcons: [(symbol: String, name: String)] = [
    ("ladybug", "icon.ladybug"),
    ("ant", "icon.ant"),
    ("ticket", "icon.ticket"),
    ("bell", "icon.bell"),
    ("flag", "icon.flag"),
    ("tray", "icon.tray"),
    ("checklist", "icon.checklist"),
    ("bolt", "icon.bolt"),
    ("exclamationmark.bubble", "icon.alert"),
].filter { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) != nil }

struct Event: Decodable {
    let at: String
    let kind: String?
    let icon: String
    let key: String
    let title: String
    let text: String
    let category: String?
}

struct LastComment: Decodable {
    let author: String
    let at: String
    let text: String
    let mine: Bool
}

struct Issue: Decodable {
    let type: String?
    let status: String
    let category: String?
    let summary: String?
    let updated: String?
    let last_comment: LastComment?
}

struct State: Decodable {
    var last_run: String?
    var read_at: String?
    var unread: Int?
    var error: String?
    var events: [Event]?
    var issues: [String: Issue]?
}

struct Person: Codable, Hashable {
    let accountId: String
    let name: String
}

struct StatusOption: Decodable {
    let name: String
    let category: String
}

struct Config: Codable {
    var site = ""
    var email = ""
    var board = 0
    var types: [String] = []
    var statuses: [String] = []
    var people: [Person] = []
    var unassigned = false
    var sound = "Submarine"
    var interval = 2
    var icon = "ladybug"

    var isSetUp: Bool { !site.isEmpty && !email.isEmpty && board > 0 }

    var boardURL: URL? {
        isSetUp ? URL(string: "\(site)/secure/RapidBoard.jspa?rapidView=\(board)") : nil
    }

    func browse(_ key: String) -> URL? {
        site.isEmpty ? nil : URL(string: "\(site)/browse/\(key)")
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        site = try c.decodeIfPresent(String.self, forKey: .site) ?? site
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? email
        board = try c.decodeIfPresent(Int.self, forKey: .board) ?? board
        types = try c.decodeIfPresent([String].self, forKey: .types) ?? types
        statuses = try c.decodeIfPresent([String].self, forKey: .statuses) ?? statuses
        people = try c.decodeIfPresent([Person].self, forKey: .people) ?? people
        unassigned = try c.decodeIfPresent(Bool.self, forKey: .unassigned) ?? unassigned
        sound = try c.decodeIfPresent(String.self, forKey: .sound) ?? sound
        interval = try c.decodeIfPresent(Int.self, forKey: .interval) ?? interval
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? icon
    }

    static func load() -> Config {
        (try? JSONDecoder().decode(Config.self, from: Data(contentsOf: configURL))) ?? Config()
    }

    func save() throws {
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: configURL, options: .atomic)
    }

    /// `acme`, `acme.atlassian.net` or any link on the site → `https://acme.atlassian.net`.
    static func normalizeSite(_ text: String) -> String? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            trimmed = "https://" + trimmed
        }
        guard let parts = URLComponents(string: trimmed), var host = parts.host, !host.isEmpty else { return nil }
        if !host.contains(".") {
            host += ".atlassian.net"
        }
        return "https://\(host.lowercased())" + (parts.port.map { ":\($0)" } ?? "")
    }

    /// Accepts a bare id or any board link (`…/boards/42…`, `…rapidView=42`).
    static func parseBoard(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = Int(trimmed) { return id }
        for pattern in ["/boards/(\\d+)", "rapidView=(\\d+)"] {
            if let match = trimmed.range(of: pattern, options: .regularExpression) {
                return Int(trimmed[match].filter(\.isNumber))
            }
        }
        return nil
    }
}

struct Meta: Decodable {
    let me: Person
    let board: String
    let types: [String]
    let statuses: [StatusOption]
    let people: [Person]
}

let jiraDate: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
    return f
}()

let relativeFormatter: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.locale = Locale(identifier: language)
    f.unitsStyle = .short
    return f
}()

func relative(_ date: Date) -> String {
    Date().timeIntervalSince(date) < 60 ? L("time.now") : relativeFormatter.localizedString(for: date, relativeTo: Date())
}

func truncated(_ text: String, _ limit: Int = 90) -> String {
    text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
}

/// The script reports failures as codes (`auth`, `http:500`, …); this is what the user reads.
func errorText(_ code: String) -> String {
    if code.hasPrefix("http:") {
        return L("error.http", String(code.dropFirst(5)))
    }
    let key = "error.\(code)"
    let text = L(key)
    return text == key ? L("error.unknown") : text
}

/// Colour from Jira's status category (to do / in progress / done), with a few names that deserve their own.
func statusColor(_ name: String, category: String?) -> NSColor {
    let lower = name.lowercased()
    if lower.contains("reopen") { return .systemRed }
    if lower.contains("block") || lower.contains("hold") { return .systemBrown }
    if lower.contains("cancel") || lower.contains("reject") { return .systemGray }
    switch category {
    case "new": return .systemBlue
    case "indeterminate": return .systemOrange
    case "done": return .systemGreen
    default: return .secondaryLabelColor
    }
}

/// Runs a command off the main thread; `input` goes to stdin so secrets never reach argv.
func shell(_ path: String, _ arguments: [String], input: String? = nil, done: @escaping @MainActor (Int32, String, String) -> Void) {
    DispatchQueue.global().async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["MBFJ_LANG": language]) { $1 }
        let out = Pipe(), err = Pipe(), stdin = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin
        var status: Int32 = -1
        if (try? process.run()) != nil {
            if let input {
                stdin.fileHandleForWriting.write(Data(input.utf8))
            }
            try? stdin.fileHandleForWriting.close()
            let output = out.fileHandleForReading.readDataToEndOfFile()
            let error = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            status = process.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    done(status, String(decoding: output, as: UTF8.self), String(decoding: error, as: UTF8.self))
                }
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { done(status, "", "could not run \(path)") }
            }
        }
    }
}

func runScript(_ arguments: [String], done: @escaping @MainActor (Int32, String, String) -> Void = { _, _, _ in }) {
    shell("/usr/bin/python3", [scriptPath] + arguments) { status, out, err in
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        if !err.isEmpty, let log = try? FileHandle(forWritingTo: logURL) {
            log.seekToEndOfFile()
            log.write(Data(err.utf8))
            try? log.close()
        }
        done(status, out, err)
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class SettingsController: NSWindowController {
    let siteField = NSTextField()
    let emailField = NSTextField()
    let boardField = NSTextField()
    let tokenField = NSSecureTextField()
    let statusLabel = NSTextField(labelWithString: "")
    let typesStack = NSStackView()
    let statusesStack = NSStackView()
    let soundPopup = NSPopUpButton()
    let intervalPopup = NSPopUpButton()
    let iconPopup = NSPopUpButton()
    let intervals = [1, 2, 5, 10, 15, 30, 60]
    let peopleStack = NSStackView()
    let root = NSStackView()
    let saveButton = NSButton(title: L("settings.save"), target: nil, action: nil)
    var config = Config.load()
    var meta: Meta?
    var people: [Person] = []
    var onSaved: () -> Void = {}

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L("settings.title")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        build()
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        config = Config.load()
        siteField.stringValue = config.site
        emailField.stringValue = config.email
        boardField.stringValue = config.board > 0 ? String(config.board) : ""
        tokenField.stringValue = ""
        statusLabel.stringValue = ""
        renderOptions()
        refreshTokenStatus(thenLoad: true)
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func build() {
        guard let window else { return }

        siteField.placeholderString = L("settings.site_placeholder")
        emailField.placeholderString = L("settings.email_placeholder")
        tokenField.placeholderString = L("settings.token_placeholder")
        boardField.placeholderString = L("settings.board_placeholder")
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        let createToken = NSButton(title: L("settings.create_token"), target: self, action: #selector(openTokenPage))
        createToken.bezelStyle = .inline
        let connect = NSButton(title: L("settings.connect"), target: self, action: #selector(connect))

        let form = NSGridView(views: [
            [NSTextField(labelWithString: L("settings.site")), siteField],
            [NSTextField(labelWithString: L("settings.email")), emailField],
            [NSTextField(labelWithString: L("settings.token")), tokenField],
            [NSTextField(labelWithString: L("settings.board")), boardField],
            [NSGridCell.emptyContentView, statusLabel],
            [NSGridCell.emptyContentView, hstack([connect, createToken])],
        ])
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline
        siteField.widthAnchor.constraint(equalToConstant: 320).isActive = true

        let sounds = ((try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Sounds")) ?? [])
            .map { ($0 as NSString).deletingPathExtension }
            .sorted()
        soundPopup.addItems(withTitles: [L("settings.no_sound")] + sounds)
        soundPopup.target = self
        soundPopup.action = #selector(previewSound)
        intervalPopup.addItems(withTitles: intervals.map { $0 == 1 ? L("settings.minute") : $0 == 60 ? L("settings.hour") : L("settings.minutes", String($0)) })
        for icon in menuBarIcons {
            let item = NSMenuItem(title: L(icon.name), action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: nil)
            iconPopup.menu?.addItem(item)
        }
        let notifications = NSGridView(views: [
            [NSTextField(labelWithString: L("settings.sound")), soundPopup],
            [NSTextField(labelWithString: L("settings.interval")), intervalPopup],
            [NSTextField(labelWithString: L("settings.icon")), iconPopup],
        ])
        notifications.column(at: 0).xPlacement = .trailing
        notifications.rowAlignment = .firstBaseline

        for stack in [typesStack, statusesStack, peopleStack] {
            stack.orientation = .vertical
            stack.alignment = .leading
        }
        peopleStack.spacing = 6

        root.setViews([
            form,
            separator(),
            section(L("settings.notifications")),
            notifications,
            section(L("settings.types")),
            hint(L("settings.types_hint")),
            typesStack,
            section(L("settings.status")),
            hint(L("settings.status_hint")),
            statusesStack,
            section(L("settings.assignee")),
            hint(L("settings.assignee_hint")),
            peopleStack,
        ], in: .leading)
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false

        // Long lists of types, statuses and people scroll; the buttons stay put.
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(root)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false

        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        let cancel = NSButton(title: L("settings.cancel"), target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let buttons = hstack([NSView(), cancel, saveButton])
        buttons.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 16, right: 20)
        buttons.translatesAutoresizingMaskIntoConstraints = false
        let line = separator()
        line.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(scroll)
        content.addSubview(line)
        content.addSubview(buttons)
        window.contentView = content
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: document.topAnchor),
            root.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: line.bottomAnchor),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    /// Grows the window to fit its content, up to the screen, keeping its top edge where it was.
    func fitWindow() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let chrome = content.bounds.height - (root.enclosingScrollView?.frame.height ?? 0)
        let wanted = NSSize(width: max(480, root.fittingSize.width), height: root.fittingSize.height + chrome)
        let available = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let size = NSSize(width: wanted.width, height: min(wanted.height, available - 60))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame, display: true)
    }

    func renderOptions() {
        soundPopup.selectItem(withTitle: config.sound.isEmpty ? L("settings.no_sound") : config.sound)
        intervalPopup.selectItem(at: intervals.firstIndex(of: config.interval) ?? 1)
        iconPopup.selectItem(at: menuBarIcons.firstIndex { $0.symbol == config.icon } ?? 0)

        var types = meta?.types ?? []
        types += config.types.filter { !types.contains($0) }
        typesStack.setViews(
            types.isEmpty ? [hint(L("settings.types_connect"))] : [grid(types.map { checkbox($0, on: config.types.contains($0), id: "type:\($0)") })],
            in: .leading
        )

        var statuses = meta?.statuses.map(\.name) ?? []
        statuses += config.statuses.filter { !statuses.contains($0) }
        statusesStack.setViews(
            statuses.isEmpty ? [hint(L("settings.status_connect"))] : [grid(statuses.map { checkbox($0, on: config.statuses.contains($0), id: "status:\($0)") })],
            in: .leading
        )

        let me = meta?.me
        var people = Array(Set((meta?.people ?? []) + config.people)).sorted { $0.name.lowercased() < $1.name.lowercased() }
        if let me, let index = people.firstIndex(of: me) {
            people.insert(people.remove(at: index), at: 0)
        }
        let selected = Set(config.people.map(\.accountId))
        var rows: [NSView] = [checkbox(L("settings.unassigned"), on: config.unassigned, id: "unassigned")]
        rows += people.map { checkbox($0.accountId == me?.accountId ? L("person.me", $0.name) : $0.name, on: selected.contains($0.accountId), id: "person:\($0.accountId)") }
        if meta == nil && people.isEmpty {
            rows.append(hint(L("settings.people_connect")))
        }
        peopleStack.setViews(rows, in: .leading)
        self.people = people
        fitWindow()
    }

    func refreshTokenStatus(thenLoad: Bool) {
        let email = emailField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return }
        shell("/usr/bin/security", ["find-generic-password", "-s", keychainService, "-a", email]) { status, _, _ in
            if status == 0 {
                self.statusLabel.stringValue = L("settings.token_saved")
                if thenLoad && self.meta == nil && self.config.isSetUp {
                    self.loadMeta()
                }
            } else {
                self.statusLabel.stringValue = L("settings.no_token")
            }
        }
    }

    func storeToken(_ done: @escaping @MainActor (Bool) -> Void) {
        let token = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = emailField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return done(true) }
        // The command goes to `security -i` on stdin: no quote, backslash, space or control character may break out of it.
        let safe: (Character) -> Bool = { !$0.isWhitespace && $0 != "\"" && $0 != "\\" && !($0.asciiValue.map { $0 < 0x20 || $0 == 0x7f } ?? false) }
        guard token.allSatisfy(safe), email.allSatisfy(safe) else {
            statusLabel.stringValue = L("settings.bad_token")
            return done(false)
        }
        let command = "add-generic-password -U -s \(keychainService) -a \"\(email)\" -T /usr/bin/security -w \"\(token)\"\n"
        shell("/usr/bin/security", ["-i"], input: command) { status, _, _ in
            if status == 0 {
                self.tokenField.stringValue = ""
            } else {
                self.statusLabel.stringValue = L("settings.token_failed")
            }
            done(status == 0)
        }
    }

    func loadMeta() {
        statusLabel.stringValue = L("settings.loading")
        runScript(["--meta"]) { status, out, err in
            if status == 0, let meta = try? JSONDecoder().decode(Meta.self, from: Data(out.utf8)) {
                self.readSelection()
                self.meta = meta
                self.statusLabel.stringValue = L("settings.connected", meta.me.name, meta.board)
                self.renderOptions()
            } else {
                let code = err.split(separator: "\n").last.map(String.init) ?? "unknown"
                self.statusLabel.stringValue = "⚠️ " + errorText(code)
            }
        }
    }

    func readSelection() {
        // A full board link in the Board field also fills in the site.
        let siteText = siteField.stringValue.isEmpty && boardField.stringValue.contains("://") ? boardField.stringValue : siteField.stringValue
        config.site = Config.normalizeSite(siteText) ?? ""
        siteField.stringValue = config.site
        config.email = emailField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let board = Config.parseBoard(boardField.stringValue) {
            config.board = board
            boardField.stringValue = String(board)
        }
        config.sound = soundPopup.indexOfSelectedItem <= 0 ? "" : soundPopup.titleOfSelectedItem ?? ""
        config.interval = intervals[max(intervalPopup.indexOfSelectedItem, 0)]
        if menuBarIcons.indices.contains(iconPopup.indexOfSelectedItem) {
            config.icon = menuBarIcons[iconPopup.indexOfSelectedItem].symbol
        }
        let boxes = checkboxes(in: root)
        guard !boxes.isEmpty else { return }
        let on = boxes.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue }
        func picked(_ prefix: String) -> [String] {
            on.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        if boxes.contains(where: { $0.identifier?.rawValue.hasPrefix("type:") == true }) {
            config.types = picked("type:")
        }
        if boxes.contains(where: { $0.identifier?.rawValue.hasPrefix("status:") == true }) {
            config.statuses = picked("status:")
        }
        config.unassigned = on.contains("unassigned")
        let ids = Set(picked("person:"))
        config.people = people.filter { ids.contains($0.accountId) }
    }

    @objc func connect() {
        readSelection()
        guard config.isSetUp else {
            statusLabel.stringValue = L("settings.missing")
            return
        }
        try? config.save()
        storeToken { ok in
            guard ok else { return }
            self.meta = nil
            self.loadMeta()
        }
    }

    @objc func save() {
        readSelection()
        guard config.isSetUp else {
            statusLabel.stringValue = L("settings.missing")
            return
        }
        do {
            try config.save()
        } catch {
            statusLabel.stringValue = L("settings.save_failed", error.localizedDescription)
            return
        }
        storeToken { ok in
            guard ok else { return }
            self.window?.close()
            self.onSaved()
        }
    }

    @objc func previewSound() {
        if soundPopup.indexOfSelectedItem > 0, let name = soundPopup.titleOfSelectedItem {
            NSSound(named: name)?.play()
        }
    }

    @objc func cancel() {
        window?.close()
    }

    @objc func openTokenPage() {
        NSWorkspace.shared.open(tokenURL)
    }

    func checkboxes(in view: NSView) -> [NSButton] {
        view.subviews.flatMap { sub -> [NSButton] in
            if let box = sub as? NSButton, box.identifier != nil { return [box] }
            return checkboxes(in: sub)
        }
    }

    func checkbox(_ title: String, on: Bool, id: String) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.state = on ? .on : .off
        box.identifier = NSUserInterfaceItemIdentifier(id)
        return box
    }

    func grid(_ views: [NSView], columns: Int = 3) -> NSGridView {
        let grid = NSGridView(views: stride(from: 0, to: views.count, by: columns).map { start in
            let row = Array(views[start..<min(start + columns, views.count)])
            return row + Array(repeating: NSGridCell.emptyContentView, count: columns - row.count)
        })
        grid.columnSpacing = 16
        grid.rowSpacing = 6
        return grid
    }

    func section(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        return label
    }

    func hint(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return label
    }

    func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    func hstack(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        return stack
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let settings = SettingsController()
    var state = State()
    var config = Config.load()
    var refreshing = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        item.menu = menu
        settings.onSaved = { [weak self] in self?.resync() }
        installAgents()
        reload()
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            MainActor.assumeIsolated { self.reload() }
        }
        if !config.isSetUp || state.error == "no_token" || state.error == "setup" {
            settings.show()
        }
    }

    /// Points both agents at wherever this copy of the app lives; rewritten only when something changed.
    func installAgents() {
        let agents = home.appendingPathComponent("Library/LaunchAgents")
        try? FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let poller: [String: Any] = [
            "Label": pollerLabel,
            "ProgramArguments": ["/usr/bin/python3", scriptPath],
            "EnvironmentVariables": ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "MBFJ_LANG": language],
            "StartInterval": 60,
            "RunAtLoad": true,
            "StandardOutPath": logURL.path,
            "StandardErrorPath": logURL.path,
        ]
        let pollerURL = agents.appendingPathComponent("\(pollerLabel).plist")
        if write(poller, to: pollerURL) {
            let domain = "gui/\(getuid())"
            shell("/bin/launchctl", ["bootout", "\(domain)/\(pollerLabel)"]) { _, _, _ in
                shell("/bin/launchctl", ["bootstrap", domain, pollerURL.path]) { _, _, _ in }
            }
        }
        let login: [String: Any] = [
            "Label": loginLabel,
            "ProgramArguments": [Bundle.main.executablePath ?? ""],
            "RunAtLoad": true,
            "ProcessType": "Interactive",
        ]
        write(login, to: agents.appendingPathComponent("\(loginLabel).plist"))
    }

    @discardableResult
    func write(_ plist: [String: Any], to url: URL) -> Bool {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return false }
        if (try? Data(contentsOf: url)) == data { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    var unreadEvents: ArraySlice<Event> {
        (state.events ?? []).prefix(state.unread ?? 0)
    }

    /// The icon turns red for new tickets and comments; status changes only bump the number.
    var hasUnreadNews: Bool {
        unreadEvents.contains { $0.kind == "new" || $0.kind == "comment" }
    }

    func isNew(_ comment: LastComment, on key: String) -> Bool {
        guard !comment.mine else { return false }
        if unreadEvents.contains(where: { $0.kind == "comment" && $0.key == key }) { return true }
        guard let readAt = state.read_at.flatMap(jiraDate.date(from:)), let at = jiraDate.date(from: comment.at) else { return false }
        return at > readAt
    }

    func reload() {
        state = (try? JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL))) ?? State()
        config = Config.load()
        guard let button = item.button else { return }
        let symbol = refreshing ? "arrow.clockwise" : state.error == nil ? config.icon : "exclamationmark.triangle"
        button.image = icon(symbol, red: !refreshing && hasUnreadNews)
        button.imagePosition = .imageLeading
        let unread = state.unread ?? 0
        button.title = unread > 0 ? " \(unread)" : ""
    }

    func icon(_ symbol: String, red: Bool) -> NSImage? {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: "Menu Bar for Jira")
            ?? NSImage(systemSymbolName: "ladybug", accessibilityDescription: "Menu Bar for Jira") else { return nil }
        guard red, let tinted = base.withSymbolConfiguration(.init(paletteColors: [.systemRed])) else {
            base.isTemplate = true
            return base
        }
        tinted.isTemplate = false
        tinted.accessibilityDescription = L("menu.unread")
        return tinted
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        reload()
        menu.removeAllItems()
        let unread = state.unread ?? 0

        menu.addItem(.sectionHeader(title: L("menu.recent")))
        let events = (state.events ?? []).prefix(10)
        if events.isEmpty {
            menu.addItem(disabled(L("menu.no_activity")))
        }
        for (index, event) in events.enumerated() {
            let entry = link(event.title, url: config.browse(event.key))
            let when = jiraDate.date(from: event.at).map(relative) ?? ""
            var parts: [(String, NSColor?)] = index < unread ? [("● ", .systemRed)] : []
            parts.append(("\(event.icon) ", nil))
            if let arrow = event.title.range(of: " → ") {
                parts.append((String(event.title[..<arrow.upperBound]), nil))
                let status = String(event.title[arrow.upperBound...])
                parts.append((status, statusColor(status, category: event.category)))
            } else {
                parts.append((event.title, nil))
            }
            entry.attributedTitle = rich(parts, subtitle: "\(when) · \(event.text)")
            entry.toolTip = event.text
            menu.addItem(entry)
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: L("menu.updated")))
        let issues = (state.issues ?? [:])
            .filter { config.statuses.isEmpty || config.statuses.contains($0.value.status) }
            .compactMap { key, issue in issue.updated.flatMap(jiraDate.date(from:)).map { (key, issue, $0) } }
            .sorted { $0.2 > $1.2 }
            .prefix(10)
        if issues.isEmpty {
            menu.addItem(disabled(L("menu.nothing_24h")))
        }
        for (key, issue, updated) in issues {
            let kind = issue.type.map { "\($0) · " } ?? ""
            let entry = link(key, url: config.browse(key))
            entry.attributedTitle = rich(
                [("\(key) · \(kind)", nil), (issue.status, statusColor(issue.status, category: issue.category))],
                subtitle: "\(relative(updated)) · \(issue.summary ?? "")",
                comment: issue.last_comment.map { ($0, isNew($0, on: key)) }
            )
            entry.toolTip = [issue.summary, issue.last_comment.map { L("menu.last_comment_tooltip", $0.author) + "\n" + $0.text }]
                .compactMap { $0 }
                .joined(separator: "\n\n")
            menu.addItem(entry)
        }

        menu.addItem(.separator())
        let refresh = NSMenuItem(title: refreshing ? L("menu.refreshing") : L("menu.refresh"), action: refreshing ? nil : #selector(refreshNow), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        if let error = state.error {
            menu.addItem(link(L("menu.error_log", errorText(error)), url: logURL))
        } else if let lastRun = state.last_run.flatMap(jiraDate.date(from:)) {
            menu.addItem(disabled(L("menu.last_check", relative(lastRun))))
        }
        if let boardURL = config.boardURL {
            menu.addItem(link(L("menu.open_board"), url: boardURL))
        }
        let prefs = NSMenuItem(title: L("menu.settings"), action: #selector(openSettings), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    func menuDidClose(_ menu: NSMenu) {
        if (state.unread ?? 0) > 0 {
            runScript(["--mark-read"]) { _, _, _ in self.reload() }
        }
    }

    @objc func refreshNow() {
        run(["--now"])
    }

    func resync() {
        run(["--resync"])
    }

    func run(_ arguments: [String]) {
        refreshing = true
        reload()
        runScript(arguments) { _, _, _ in
            self.refreshing = false
            self.reload()
        }
    }

    @objc func openSettings() {
        settings.show()
    }

    @objc func open(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL {
            NSWorkspace.shared.open(url)
        }
    }

    /// Bold coloured runs mark the status; the second line replaces `subtitle`, which an attributed title would drop.
    func rich(_ parts: [(String, NSColor?)], subtitle: String, comment: (LastComment, Bool)? = nil) -> NSAttributedString {
        let font = NSFont.menuFont(ofSize: 0)
        let title = NSMutableAttributedString()
        for (text, color) in parts {
            var attributes: [NSAttributedString.Key: Any] = [.font: font]
            if let color {
                attributes[.foregroundColor] = color
                attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            }
            title.append(NSAttributedString(string: text, attributes: attributes))
        }
        title.append(NSAttributedString(string: "\n" + truncated(subtitle), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        if let (comment, new) = comment {
            let when = jiraDate.date(from: comment.at).map(relative) ?? ""
            let who = comment.mine ? L("person.me", comment.author) : comment.author
            let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
            title.append(NSAttributedString(
                string: "\n" + L(new ? "menu.new_comment" : "menu.last_comment", who, when),
                attributes: [
                    .font: new ? NSFontManager.shared.convert(small, toHaveTrait: .boldFontMask) : small,
                    .foregroundColor: new ? NSColor.systemRed : NSColor.secondaryLabelColor,
                ]
            ))
        }
        return title
    }

    func link(_ title: String, url: URL?) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: url == nil ? nil : #selector(open(_:)), keyEquivalent: "")
        entry.target = self
        entry.representedObject = url
        return entry
    }

    func disabled(_ title: String) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        return entry
    }
}

MainActor.assumeIsolated {
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
    if others.contains(where: { $0 != NSRunningApplication.current }) {
        exit(0)
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
