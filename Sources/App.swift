import AppKit
import AVFoundation
import ScreenCaptureKit
import CoreGraphics
import CoreVideo
import UniformTypeIdentifiers

@MainActor
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let settings = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 480,height: 470),
                            styleMask: [.titled,.closable,.miniaturizable], backing: .buffered, defer: false)
    let mode = NSPopUpButton(), monitor = NSPopUpButton(), microphone = NSPopUpButton()
    let resolution = NSPopUpButton(), fps = NSPopUpButton(), bitrate = NSPopUpButton()
    let start = NSButton(title: "Начать запись", target: nil, action: nil)
    let prepare = NSButton(title: "Открыть полотно / выбрать область", target: nil, action: nil)
    let status = NSTextField(labelWithString: "Готово")
    let defaults = UserDefaults.standard
    var screens: [NSScreen] = []
    var microphones: [AVCaptureDevice] = []
    var canvas: KeyPanel?
    var ink: InkView?
    var toolbar: KeyPanel?
    var selector: KeyPanel?
    var region: CGRect?
    var recorder: Recorder?
    var recording = false
    var busy = false
    var started: Date?
    var timer: Timer?
    var item: NSStatusItem!
    var stopItem: NSMenuItem!
    var selectionCompletion: ((Bool)->Void)?
    var currentColor = NSColor.systemBlue
    var thickness: CGFloat = 4
    var smoothing: CGFloat = 0.65
    var currentTool: DrawingTool = .pen

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        settings.title = "Vihvater"
        settings.isReleasedWhenClosed = false
        settings.delegate = self
        settings.center()
        mode.addItems(withTitles: ["Доска", "Выделенная область", "Весь экран"])
        resolution.addItems(withTitles: ["720p","1080p","1440p","2160p","Исходное"])
        fps.addItems(withTitles: ["15","24","30","60"])
        bitrate.addItems(withTitles: ["0.8 Мбит/с","2 Мбит/с","4 Мбит/с","8 Мбит/с"])
        for (control,key,fallback) in [(mode,"mode",0),(resolution,"resolution",1),(fps,"fps",2),(bitrate,"bitrate",1)] {
            let index = defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
            control.selectItem(at: max(0,min(control.numberOfItems-1,index)))
            control.target = self; control.action = #selector(changed(_:))
        }
        monitor.target = self; monitor.action = #selector(changed(_:))
        microphone.target = self; microphone.action = #selector(changed(_:))
        thickness = defaults.object(forKey: "thickness") == nil ? 4 : CGFloat(defaults.double(forKey: "thickness"))
        smoothing = defaults.object(forKey: "smoothing") == nil ? 0.65 : CGFloat(defaults.double(forKey: "smoothing"))
        refreshDevices()
        start.target = self; start.action = #selector(toggleRecord)
        start.bezelStyle = .rounded
        start.keyEquivalent = "\r"
        prepare.target = self; prepare.action = #selector(prepareCanvas)
        let refresh = NSButton(title: "Обновить устройства", target: self, action: #selector(refreshDevices))
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let heading = NSTextField(labelWithString: "Запись экрана")
        heading.font = .systemFont(ofSize: 24, weight: .semibold)
        stack.addArrangedSubview(heading)
        for (label,control) in [("Режим",mode),("Монитор",monitor),("Микрофон",microphone),("Разрешение",resolution),("Кадры в секунду",fps),("HEVC / H.265",bitrate)] {
            let title = NSTextField(labelWithString: label)
            title.widthAnchor.constraint(equalToConstant: 145).isActive = true
            control.widthAnchor.constraint(equalToConstant: 240).isActive = true
            let row = NSStackView(views: [title,control])
            row.orientation = .horizontal; row.spacing = 12
            stack.addArrangedSubview(row)
        }
        stack.addArrangedSubview(refresh)
        stack.addArrangedSubview(prepare)
        stack.addArrangedSubview(start)
        status.lineBreakMode = .byTruncatingTail
        stack.addArrangedSubview(status)
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor,constant: 24),
          stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor,constant: -24),
          stack.topAnchor.constraint(equalTo: content.topAnchor,constant: 24),
          stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor,constant: -16)])
        settings.contentView = content
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Vihvater"
        let menu = NSMenu()
        menu.addItem(withTitle: "Настройки", action: #selector(showSettings), keyEquivalent: "").target = self
        stopItem = menu.addItem(withTitle: "Начать запись", action: #selector(toggleRecord), keyEquivalent: "")
        stopItem.target = self
        menu.addItem(withTitle: "Панель рисования", action: #selector(showTools), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Выход", action: #selector(quit), keyEquivalent: "q").target = self
        item.menu = menu
        let main = NSMenu()
        let appMenuItem = NSMenuItem(); main.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Настройки", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: "Начать / остановить", action: #selector(toggleRecord), keyEquivalent: "r").target = self
        appMenu.addItem(withTitle: "Отменить штрих", action: #selector(undo), keyEquivalent: "z").target = self
        let redoItem = appMenu.addItem(withTitle: "Повторить штрих", action: #selector(redo), keyEquivalent: "Z")
        redoItem.target = self; redoItem.keyEquivalentModifierMask = [.command,.shift]
        appMenu.addItem(withTitle: "Выход", action: #selector(quit), keyEquivalent: "q").target = self
        appMenuItem.submenu = appMenu; NSApp.mainMenu = main
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        showSettings()
    }

    @objc func refreshDevices() {
        guard !recording && !busy else { return }
        let selected = defaults.string(forKey: "display")
        screens = NSScreen.screens
        monitor.removeAllItems()
        for screen in screens { monitor.addItem(withTitle: screen.localizedName) }
        if let i = screens.firstIndex(where: { String(displayID($0)) == selected }) { monitor.selectItem(at: i) }
        let micID = defaults.string(forKey: "mic")
        microphones = AVCaptureDevice.devices(for: .audio)
        microphone.removeAllItems(); microphone.addItem(withTitle: "Без микрофона")
        for device in microphones { microphone.addItem(withTitle: device.localizedName) }
        if let i = microphones.firstIndex(where: { $0.uniqueID == micID }) { microphone.selectItem(at: i+1) }
        else if micID == nil, let d = AVCaptureDevice.default(for: .audio),
                let i = microphones.firstIndex(where: { $0.uniqueID == d.uniqueID }) { microphone.selectItem(at: i+1) }
    }
    func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }
    var selectedScreen: NSScreen? {
        let i = monitor.indexOfSelectedItem
        return screens.indices.contains(i) ? screens[i] : NSScreen.main
    }
    @objc func displayChanged() {
        if recording { toggleRecord() }
        else if !busy { closeCanvas(); refreshDevices() }
    }
    @objc func changed(_ sender: NSPopUpButton) {
        for (control,key) in [(mode,"mode"),(resolution,"resolution"),(fps,"fps"),(bitrate,"bitrate")] {
            defaults.set(control.indexOfSelectedItem,forKey:key)
        }
        if let s = selectedScreen { defaults.set(String(displayID(s)), forKey:"display") }
        let i = microphone.indexOfSelectedItem - 1
        defaults.set(microphones.indices.contains(i) ? microphones[i].uniqueID : "", forKey:"mic")
        if sender === mode || sender === monitor { closeCanvas() }
    }
    @objc func showSettings() { settings.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func showTools() { toolbar?.orderFrontRegardless() }
    func closeCanvas() {
        selector?.orderOut(nil); selector = nil
        canvas?.orderOut(nil); canvas = nil
        toolbar?.orderOut(nil); toolbar = nil
        ink = nil; region = nil
    }
    @objc func prepareCanvas() {
        guard !recording && !busy, let screen = selectedScreen else { return }
        closeCanvas()
        if mode.indexOfSelectedItem == 1 { selectRegion(on: screen) { _ in } }
        else { openCanvas(on: screen, rect: nil) }
    }
    func selectRegion(on screen: NSScreen, completion: @escaping (Bool)->Void) {
        settings.orderOut(nil)
        let panel = KeyPanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.setFrame(screen.frame, display: true)
        panel.level = .screenSaver; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.isReleasedWhenClosed = false
        let view = RegionView(frame: CGRect(origin: .zero,size: screen.frame.size))
        view.autoresizingMask = [.width,.height]; panel.contentView = view
        view.onSelect = { [weak self] rect in
            guard let self = self else { return }
            self.selector?.orderOut(nil); self.selector = nil
            if let rect = rect { self.openCanvas(on: screen, rect: rect); completion(true) }
            else { self.showSettings(); completion(false) }
        }
        selector = panel; panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
    }
    func openCanvas(on screen: NSScreen, rect: CGRect?) {
        let board = mode.indexOfSelectedItem == 0
        region = rect
        var frame = screen.frame
        if let rect = rect {
            frame = CGRect(x: screen.frame.minX + rect.minX,
                           y: screen.frame.maxY - rect.maxY, width: rect.width,height: rect.height)
        } else if board {
            frame = screen.visibleFrame.insetBy(dx: 60,dy: 80)
        }
        let p = KeyPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        p.setFrame(frame, display: true); p.level = .floating
        p.isOpaque = board; p.backgroundColor = board ? .white : NSColor.black.withAlphaComponent(0.01)
        p.hasShadow = false; p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false; p.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        let view = InkView(frame: CGRect(origin: .zero,size: frame.size))
        view.autoresizingMask = [.width,.height]; view.paper = board ? .white : nil
        view.ink = currentColor; view.thickness = thickness; view.smoothing = smoothing
        view.tool = .pen; currentTool = .pen; p.contentView = view
        ink = view; canvas = p
        p.makeKeyAndOrderFront(nil)
        createToolbar(screen: screen)
        settings.orderOut(nil)
    }

    func createToolbar(screen: NSScreen) {
        let p = KeyPanel(contentRect: CGRect(x: screen.visibleFrame.midX-400,y:screen.visibleFrame.maxY-70,width:800,height:54),
                        styleMask: [.titled,.utilityWindow,.nonactivatingPanel], backing: .buffered, defer: false)
        p.title = "Рисование"; p.level = .statusBar; p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false; p.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        let strip = HueStrip(frame: .zero); strip.widthAnchor.constraint(equalToConstant: 95).isActive = true
        strip.heightAnchor.constraint(equalToConstant: 25).isActive = true
        strip.onColor = { [weak self] color in self?.currentColor = color; self?.ink?.ink = color }
        let tools = NSSegmentedControl(labels: ["Перо","Маркер","Ластик","Курсор"], trackingMode: .selectOne, target: self, action: #selector(toolChanged(_:)))
        tools.selectedSegment = 0
        let width = NSSlider(value: Double(thickness), minValue: 1,maxValue: 24,target: self,action: #selector(widthChanged(_:)))
        width.widthAnchor.constraint(equalToConstant: 65).isActive = true
        width.toolTip = "Толщина кисти"
        let smooth = NSSlider(value: Double(smoothing)*100,minValue: 0,maxValue:100,target:self,action:#selector(smoothChanged(_:)))
        smooth.widthAnchor.constraint(equalToConstant: 65).isActive = true
        smooth.toolTip = "Сглаживание"
        let views: [NSView] = [tools, strip,
            NSButton(title:"⚫",target:self,action:#selector(blackInk)),
            NSButton(title:"⚪",target:self,action:#selector(whiteInk)),
            width,smooth,
            NSButton(title:"↶",target:self,action:#selector(undo)),
            NSButton(title:"↷",target:self,action:#selector(redo)),
            NSButton(title:"Очистить",target:self,action:#selector(clear)),
            NSButton(title:"● / ■",target:self,action:#selector(toggleRecord)),
            NSButton(title:"⚙",target:self,action:#selector(showSettings))]
        let stack = NSStackView(views: views); stack.orientation = .horizontal; stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView(); content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor,constant: 8),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor,constant: -8),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor)])
        p.contentView = content; toolbar = p; p.orderFrontRegardless()
    }
    @objc func toolChanged(_ sender: NSSegmentedControl) {
        currentTool = DrawingTool(rawValue: sender.selectedSegment) ?? .pen
        ink?.tool = currentTool
        canvas?.ignoresMouseEvents = currentTool == .cursor
    }
    @objc func widthChanged(_ sender: NSSlider) { thickness = CGFloat(sender.doubleValue); ink?.thickness = thickness; defaults.set(sender.doubleValue,forKey:"thickness") }
    @objc func smoothChanged(_ sender: NSSlider) { smoothing = CGFloat(sender.doubleValue/100); ink?.smoothing = smoothing; defaults.set(sender.doubleValue/100,forKey:"smoothing") }
    @objc func blackInk() { currentColor = .black; ink?.ink = .black }
    @objc func whiteInk() { currentColor = .white; ink?.ink = .white }
    @objc func undo() { ink?.undoStroke() }
    @objc func redo() { ink?.redoStroke() }
    @objc func clear() { ink?.clear() }

    @objc func toggleRecord() {
        guard !busy else { return }
        if recording { Task { await stopRecording() }; return }
        guard let screen = selectedScreen else { return }
        if canvas == nil && mode.indexOfSelectedItem == 1 {
            selectRegion(on: screen) { [weak self] ok in if ok { self?.chooseFileAndStart() } }
        } else {
            if canvas == nil { openCanvas(on: screen, rect: nil) }
            chooseFileAndStart()
        }
    }
    func chooseFileAndStart() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "Vihvater-" + ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of:":",with:"-") + ".mp4"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            // NSSavePanel can confirm replacement; do not destroy an existing recording.
            if FileManager.default.fileExists(atPath: url.path) { alert(CaptureFailure.message("Выберите новое имя файла.")); return }
            Task { await startRecording(url: url) }
        }
    }
    func setBusy(_ value: Bool) {
        busy = value
        for c in [mode,monitor,microphone,resolution,fps,bitrate,prepare] as [NSControl] { c.isEnabled = !value && !recording }
        start.isEnabled = !value; stopItem.isEnabled = !value
    }
    func startRecording(url: URL) async {
        guard !busy, !recording, let screen = selectedScreen, let canvas = canvas else { return }
        setBusy(true); status.stringValue = "Подготовка записи…"
        defer { setBusy(false) }
        do {
            if !CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess() {
                throw CaptureFailure.message("Разрешите запись экрана в настройках macOS и перезапустите Vihvater.")
            }
            settings.orderOut(nil)
            let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly: false)
            let filter: SCContentFilter
            let config = SCStreamConfiguration()
            let source: CGSize
            if mode.indexOfSelectedItem == 0 {
                guard let window = content.windows.first(where: { $0.windowID == CGWindowID(canvas.windowNumber) }) else {
                    throw CaptureFailure.message("Полотно не найдено. Откройте его заново.")
                }
                filter = SCContentFilter(desktopIndependentWindow: window)
                source = CGSize(width: canvas.frame.width * screen.backingScaleFactor,height: canvas.frame.height * screen.backingScaleFactor)
            } else {
                guard let display = content.displays.first(where: { $0.displayID == displayID(screen) }) else {
                    throw CaptureFailure.message("Монитор отключён.")
                }
                let hiddenIDs = [settings.windowNumber,toolbar?.windowNumber ?? -1]
                filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { hiddenIDs.contains(Int($0.windowID)) })
                if let rect = region {
                    config.sourceRect = rect
                    source = CGSize(width: rect.width * screen.backingScaleFactor,height: rect.height * screen.backingScaleFactor)
                } else {
                    source = CGSize(width: screen.frame.width * screen.backingScaleFactor,height: screen.frame.height * screen.backingScaleFactor)
                }
            }
            let limits = [720,1080,1440,2160,0]
            let (w,h) = outputSize(source,maxHeight:limits[resolution.indexOfSelectedItem])
            let frameRate = [15,24,30,60][fps.indexOfSelectedItem]
            config.width = w; config.height = h
            config.minimumFrameInterval = CMTime(value:1,timescale:Int32(frameRate))
            config.queueDepth = 3; config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.showsCursor = mode.indexOfSelectedItem != 0
            let deviceIndex = microphone.indexOfSelectedItem-1
            let device = microphones.indices.contains(deviceIndex) ? microphones[deviceIndex] : nil
            let r = Recorder()
            r.onFailure = { [weak self] _ in Task { @MainActor in if self?.recording == true { await self?.stopRecording() } } }
            try await r.start(filter:filter,configuration:config,bitrate:[800000,2000000,4000000,8000000][bitrate.indexOfSelectedItem],fps:frameRate,microphone:device,url:url)
            recorder = r; recording = true; started = Date()
            start.title = "Остановить запись"; stopItem.title = start.title
            status.stringValue = "Запись: \(w) × \(h)"
            updateTimer()
            timer = Timer.scheduledTimer(withTimeInterval: 1,repeats: true) { [weak self] _ in
                Task { @MainActor in self?.updateTimer() }
            }
        } catch { status.stringValue = "Ошибка"; alert(error) }
    }
    func updateTimer() {
        guard let date = started else { return }
        let s = max(0,Int(Date().timeIntervalSince(date)))
        item.button?.title = String(format:"● %02d:%02d:%02d",s/3600,(s/60)%60,s%60)
    }
    func stopRecording() async {
        guard let r = recorder, !busy else { return }
        setBusy(true); timer?.invalidate(); timer = nil
        status.stringValue = "Сохранение…"
        do { try await r.stop(); status.stringValue = "Видео сохранено" }
        catch { status.stringValue = "Ошибка записи"; alert(error) }
        recorder = nil; recording = false; started = nil
        start.title = "Начать запись"; stopItem.title = start.title; item.button?.title = "Vihvater"
        setBusy(false); showSettings()
    }
    func alert(_ error: Error) {
        let alert = NSAlert(error:error); alert.runModal()
    }
    @objc func quit() {
        if busy { return }
        if recording { Task { await stopRecording(); NSApp.terminate(nil) } }
        else { NSApp.terminate(nil) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if busy { return .terminateCancel }
        if recording {
            Task { await stopRecording(); sender.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        return .terminateNow
    }
}

@main
struct Vihvater {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
