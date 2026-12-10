import AppKit
import QuartzCore
import AVFoundation
import ScreenCaptureKit
import CoreGraphics
import CoreVideo
import UniformTypeIdentifiers

@MainActor
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private let settingsPopover = NSPopover()
    private var settingsButton: NSButton?
    private var openButton: NSButton?
    private var clearCanvasButton: NSButton?
    private var closeCanvasButton: NSButton?
    private let micGain = NSSlider(value:0,minValue:AudioGain.minimum,maxValue:AudioGain.maximum,target:nil,action:nil)
    private let micGainLabel = NSTextField(labelWithString:AudioGain.label(1))
    private let micLevelLabel = NSTextField(labelWithString:"Пик микрофона")
    private let micMeter = NSLevelIndicator()
    private var micGainPresets:[NSButton] = []
    private let micCheck = NSButton(title: "Проверить",target: nil,action: nil)
    private var micPreview: MicPreview?
    private var micGeneration = 0
    private var previewRequested = false
    private var rawPeak: Double = 0
    private var micMeterTimer: Timer?
    private var micMeterTime = 0.0
    private var micLabelTime = -Double.infinity
    private var micHoldUntil = 0.0
    private var micOverloadUntil = 0.0
    private var micWasOverloaded = false
    private var screenPermissionPending = false
    let mode = NSPopUpButton(), monitor = NSPopUpButton(), microphone = NSPopUpButton()
    private let resolution = NSSlider(value:100,minValue:1,maxValue:100,target:nil,action:nil)
    private let resolutionLabel = NSTextField(labelWithString:"100%")
    let fps = NSPopUpButton(), bitrate = NSPopUpButton()
    private let compression = NSPopUpButton()
    private let container = NSPopUpButton()
    private let codec = NSPopUpButton()
    private var selectedContainer: VideoContainer { VideoContainer(rawValue:container.indexOfSelectedItem) ?? .mp4 }
    private var selectedCodec: VideoCodec { VideoCodec(rawValue:codec.indexOfSelectedItem) ?? .hevc }
    private var resolutionPercent: Int { max(1,min(100,Int(resolution.doubleValue.rounded()))) }
    private static func savedResolutionPercent(_ percent:Int?,legacyIndex:Int?) -> Int {
        if let percent = percent { return max(1,min(100,percent)) }
        let legacy = [100,75,50,40,20]
        let index = max(0,min(legacy.count-1,legacyIndex ?? 0))
        return legacy[index]
    }
    private let videoBitrates = VideoBitrate.values
    private var compressionMode: VideoCompression { VideoCompression(rawValue:compression.indexOfSelectedItem) ?? .fast }
    let defaults = UserDefaults.standard
    var screens: [NSScreen] = []
    var microphones: [AVCaptureDevice] = []
    var canvas: KeyPanel?
    var ink: InkView?
    var toolbar: KeyPanel?
    var selector: KeyPanel?
    var region: CGRect?
    private var regionBorder: NSPanel?
    private var regionBorderView: RegionBorderView?
    private var pressureEnabled = true
    private var pressureToggle: NSButton?
    var recorder: Recorder?
    private var editorWindow: EditorWindow?
    private var recordingURL: URL?
    var recording = false
    var busy = false
    var started: Date?
    var timer: Timer?
    var item: NSStatusItem!
    var stopItem: NSMenuItem!
    private var boardPaper = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
    private var boardInk = NSColor.white
    private var overlayInk = NSColor.systemBlue
    private var toolControl: NSSegmentedControl?
    private var paperButton: PaletteTargetButton?
    private var editingPaper = false
    private var resizeButton: NSButton?
    private var resizeMode = false
    private var brushLabel: NSTextField?
    private var brushWidthSlider: NSSlider?
    private var savePanel: NSSavePanel?
    private var dialogDepth = 0
    private var hueStrip: HueStrip?
    private var colorField: InkColorField?
    private var colorPreview: InkColorPreview?
    private var opacitySlider: NSSlider?
    private var glowSlider: NSSlider?
    private var glowLabel: NSTextField?
    private var effectTitle: NSTextField?
    private var bendSlider: NSSlider?
    private var bendLabel: NSTextField?
    private var brushBend: CGFloat = 0
    private var calligraphy=CalligraphySettings.standard
    private let penPopover = NSPopover()
    private var penButton:NSButton?
    private var penSliders:[NSSlider]=[]
    private var penValues:[NSTextField]=[]
    private struct ToolSettings {
        var diameter: CGFloat
        var opacity: CGFloat
        var effect: CGFloat
    }
    private var brushSettings = ToolSettings(diameter:4,opacity:1,effect:1)
    private var eraserSettings = ToolSettings(diameter:24,opacity:1,effect:0)
    private var selectedSettings: ToolSettings {
        get { currentTool == .eraser ? eraserSettings : brushSettings }
        set {
            if currentTool == .eraser { eraserSettings = newValue }
            else { brushSettings = newValue }
        }
    }
    private var glowIntensity: CGFloat {
        get { selectedSettings.effect }
        set { selectedSettings.effect = newValue }
    }
    private var opacityLabel: NSTextField?
    // HSV coordinates are the selection, not a reconstruction from RGB.
    // Black (V=0) cannot encode the user's hue or saturation in RGB.
    private struct PalettePosition {
        var hue: CGFloat
        var saturation: CGFloat
        var brightness: CGFloat
    }
    private var boardPosition = PalettePosition(hue:0.6,saturation:0,brightness:1)
    private var overlayPosition = PalettePosition(hue:0.6,saturation:1,brightness:1)
    private var paperPosition = PalettePosition(hue:0.6,saturation:0,brightness:0.11)
    private var palettePosition: PalettePosition {
        get {
            if editingPaper { return paperPosition }
            return isBoard ? boardPosition : overlayPosition
        }
        set {
            if editingPaper { paperPosition = newValue }
            else if isBoard { boardPosition = newValue }
            else { overlayPosition = newValue }
        }
    }
    private var paletteColor: NSColor { editingPaper ? boardPaper : currentColor }
    private var recordButton: NSButton?
    private var isBoard: Bool { mode.indexOfSelectedItem == 0 }
    private var isFullScreenMode: Bool { mode.indexOfSelectedItem == 2 }
    private var currentColor: NSColor {
        (isBoard ? boardInk : overlayInk).withAlphaComponent(brushSettings.opacity)
    }
    var thickness: CGFloat {
        get { selectedSettings.diameter }
        set { selectedSettings.diameter = newValue }
    }
    var currentTool: DrawingTool = .inkBrush

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        settingsPopover.behavior = .transient
        settingsPopover.delegate = self
        penPopover.behavior = .transient
        penPopover.delegate = self
        mode.addItems(withTitles: ["Холст", "Область экрана", "Весь монитор"])
        let savedPercent = defaults.object(forKey:"resolutionPercent") == nil ? nil : defaults.integer(forKey:"resolutionPercent")
        let legacyIndex = defaults.object(forKey:"resolutionScaleIndex") == nil ? nil : defaults.integer(forKey:"resolutionScaleIndex")
        resolution.integerValue = Self.savedResolutionPercent(savedPercent,legacyIndex:legacyIndex)
        resolution.target = self; resolution.action = #selector(resolutionChanged(_:))
        resolution.isContinuous = true
        resolution.setAccessibilityLabel("Разрешение записи, проценты")
        resolutionLabel.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
        resolutionLabel.alignment = .right
        resolutionLabel.widthAnchor.constraint(equalToConstant:48).isActive = true
        resolutionChanged(resolution)
        defaults.removeObject(forKey:"resolutionScaleIndex")
        fps.addItems(withTitles: ["15","24","30","60"])
        bitrate.addItems(withTitles: VideoBitrate.titles)
        compression.addItems(withTitles: VideoCompression.allCases.map { $0.title })
        container.addItems(withTitles:VideoContainer.allCases.map { $0.title })
        codec.addItems(withTitles:VideoCodec.allCases.map { $0.title })
        container.autoenablesItems = false
        compression.toolTip = "Интервал ключевых кадров и переупорядочивание для HEVC и H.264"
        codec.toolTip = "ProRes 422 и несжатое видео требуют MOV"
        bitrate.toolTip = "Автоматический — битрейт выбирает кодировщик; ручной — целевой средний битрейт"
        resolution.toolTip = "Процент исходной ширины и высоты, с сохранением пропорций"
        // Old resolution stored an index into absolute height presets.
        // Never reinterpret that index as a percentage.
        defaults.removeObject(forKey:"resolution")
        if defaults.object(forKey:"videoCodec") == nil && defaults.integer(forKey:"compressionMode") == 3 {
            defaults.set(VideoCodec.uncompressed.rawValue,forKey:"videoCodec")
            defaults.set(VideoContainer.mov.rawValue,forKey:"videoContainer")
            defaults.set(VideoCompression.fast.rawValue,forKey:"compressionMode")
        }
        for (control,key,fallback) in [(mode,"mode",0),(fps,"fps",2),(bitrate,"bitrate",1),(compression,"compressionMode",0),(container,"videoContainer",0),(codec,"videoCodec",0)] {
            let index = defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
            control.selectItem(at: max(0,min(control.numberOfItems-1,index)))
            control.target = self; control.action = #selector(changed(_:))
        }
        syncVideoSettings()
        currentTool = isBoard ? .inkBrush : .cursor
        monitor.target = self; monitor.action = #selector(changed(_:))
        microphone.target = self; microphone.action = #selector(changed(_:))
        func savedSetting(_ key:String,_ fallback:CGFloat,_ lower:CGFloat,_ upper:CGFloat) -> CGFloat {
            guard defaults.object(forKey:key) != nil else { return fallback }
            let value = CGFloat(defaults.double(forKey:key))
            return value.isFinite ? max(lower,min(upper,value)) : fallback
        }
        brushSettings.diameter = savedSetting("brushDiameter",savedSetting("thickness",4,1,50),1,50)
        brushSettings.opacity = savedSetting("brushOpacity",1,0.05,1)
        eraserSettings.diameter = savedSetting("eraserDiameter",24,1,100)
        eraserSettings.opacity = savedSetting("eraserOpacity",1,0.05,1)
        eraserSettings.effect = savedSetting("eraserSoftness",0,0,1)
        defaults.removeObject(forKey:"smoothing") // Smoothing is always 100%.
        if let rgb = defaults.array(forKey: "boardPaper") as? [Double], rgb.count == 3,
           rgb.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) {
            boardPaper = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        }
        boardInk = contrastingInk(boardPaper)
        boardPosition = initialPalettePosition(boardInk)
        overlayPosition = initialPalettePosition(overlayInk)
        paperPosition = initialPalettePosition(boardPaper)
        // Retain the exact background picker position, even for saved black.
        if let saved = defaults.array(forKey:"paperHSV") as? [Double],
           saved.count == 3,saved.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) {
            paperPosition = PalettePosition(hue:CGFloat(saved[0]),saturation:CGFloat(saved[1]),brightness:CGFloat(saved[2]))
        }
        pressureEnabled = defaults.object(forKey: "pressureEnabled") == nil || defaults.bool(forKey: "pressureEnabled")
        defaults.removeObject(forKey:"brushSensitivity")
        defaults.removeObject(forKey:"brushTrail")
        brushSettings.effect = savedSetting("glowIntensity",1,0,1)
        brushBend = savedSetting("brushBend",0,0,1)
        calligraphy.angle=savedSetting("penAngle",-45,-90,90)
        calligraphy.sensitivity=savedSetting("penSensitivity",1,0,1)
        calligraphy.minimumWidth=savedSetting("penMinimumWidth",0.025,0,0.5)
        calligraphy.taper=savedSetting("penTaper",0.76,0,1)
        calligraphy.smoothing=savedSetting("penSmoothing",0.85,0,1)
        micGain.doubleValue = AudioGain.clamp(defaults.double(forKey:"micGainDB"))
        micGain.target = self; micGain.action = #selector(micGainChanged(_:))
        micGain.isContinuous = true
        micGain.toolTip = "Цифровое усиление только для записи Vihvater"
        micGain.widthAnchor.constraint(equalToConstant: 160).isActive = true
        micGainLabel.widthAnchor.constraint(equalToConstant:65).isActive = true
        micGainLabel.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
        micMeter.minValue = 0; micMeter.maxValue = 1
        micMeter.warningValue = AudioGain.meter(0.9); micMeter.criticalValue = AudioGain.meter(1)
        micMeter.levelIndicatorStyle = .continuousCapacity
        micMeter.widthAnchor.constraint(equalToConstant: 140).isActive = true
        micCheck.target = self; micCheck.action = #selector(toggleMicPreview)
        refreshDevices()
        updateMicMeter()
        let refresh = NSButton(title: "Обновить устройства", target: self, action: #selector(refreshDevices))
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let heading = NSTextField(labelWithString: "Настройки записи")
        heading.font = .systemFont(ofSize: 19, weight: .semibold)
        stack.addArrangedSubview(heading)
        let resolutionRow = NSStackView(views:[resolution,resolutionLabel])
        resolutionRow.orientation = .horizontal; resolutionRow.spacing = 12
        let controls: [(String,NSView)] = [("Режим",mode),("Монитор",monitor),("Микрофон",microphone),("Разрешение",resolutionRow),("Кадры в секунду",fps),("Контейнер",container),("Кодек",codec),("Битрейт",bitrate),("Сжатие",compression)]
        for (label,control) in controls {
            let title = NSTextField(labelWithString: label)
            title.widthAnchor.constraint(equalToConstant: 145).isActive = true
            control.widthAnchor.constraint(equalToConstant: 240).isActive = true
            let row = NSStackView(views: [title,control])
            row.orientation = .horizontal; row.spacing = 12
            stack.addArrangedSubview(row)
            if control === microphone {
                let gainTitle = NSTextField(labelWithString:"Усиление")
                gainTitle.widthAnchor.constraint(equalToConstant: 145).isActive = true
                stack.addArrangedSubview(NSStackView(views:[gainTitle,micGain,micGainLabel]))
                micGainPresets = AudioGain.presets.enumerated().map { index,db in
                    let button = NSButton(title:AudioGain.presetLabel(db),target:self,action:#selector(micGainPreset(_:)))
                    button.tag = index; button.controlSize = .small; button.bezelStyle = .rounded
                    return button
                }
                let indent = NSView(); indent.widthAnchor.constraint(equalToConstant:145).isActive = true
                stack.addArrangedSubview(NSStackView(views:[indent]+micGainPresets.map { $0 as NSView }))
                micLevelLabel.widthAnchor.constraint(equalToConstant:145).isActive = true
                micLevelLabel.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
                stack.addArrangedSubview(NSStackView(views:[micLevelLabel,micMeter,micCheck]))
            }
        }
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(12,after:last) }
        stack.addArrangedSubview(refresh)
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor,constant: 24),
          stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor,constant: -24),
          stack.topAnchor.constraint(equalTo: content.topAnchor,constant: 24),
          stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor,constant: -16)])
        installPopover(settingsPopover,content:content,
            size:CGSize(width:455,height:ceil(stack.fittingSize.height)+40))
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon()
        let menu = NSMenu()
        menu.addItem(withTitle: "Настройки", action: #selector(showSettings), keyEquivalent: "").target = self
        stopItem = menu.addItem(withTitle: "Начать запись", action: #selector(toggleRecord), keyEquivalent: "")
        stopItem.target = self
        menu.addItem(withTitle: "Видеоредактор", action: #selector(showEditor), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Последняя запись в редактор", action: #selector(editLastRecording), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Панель рисования", action: #selector(showTools), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Перо", action: #selector(showPenSettings), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Выход", action: #selector(quit), keyEquivalent: "q").target = self
        item.menu = menu
        let main = NSMenu()
        let appMenuItem = NSMenuItem(); main.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Настройки", action: #selector(showSettings), keyEquivalent: ",").target = self
        let penItem=appMenu.addItem(withTitle:"Перо",action:#selector(showPenSettings),keyEquivalent:"p")
        penItem.target=self; penItem.keyEquivalentModifierMask=[.command,.shift]
        appMenu.addItem(withTitle: "Начать / остановить", action: #selector(toggleRecord), keyEquivalent: "r").target = self
        appMenu.addItem(withTitle: "Видеоредактор", action: #selector(showEditor), keyEquivalent: "e").target = self
        appMenu.addItem(withTitle: "Последняя запись в редактор", action: #selector(editLastRecording), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Отменить штрих", action: #selector(undo), keyEquivalent: "z").target = self
        let redoItem = appMenu.addItem(withTitle: "Повторить штрих", action: #selector(redo), keyEquivalent: "Z")
        redoItem.target = self; redoItem.keyEquivalentModifierMask = [.command,.shift]
        appMenu.addItem(withTitle: "Выход", action: #selector(quit), keyEquivalent: "q").target = self
        appMenuItem.submenu = appMenu; NSApp.mainMenu = main
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let screen = selectedScreen { createToolbar(screen: screen) }
    }

    func applicationDidResignActive(_ notification: Notification) {
        ink?.updateModifiers([])
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        ink?.updateModifiers(NSEvent.modifierFlags)
    }
    // NSWindow.sendEvent is main-actor isolated. Handle shortcuts in our
    // drawing windows without moving NSEvent across an actor boundary.
    private func handleDrawingKeyboard(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            if dialogDepth == 0 { ink?.updateModifiers(event.modifierFlags) }
            return false
        }
        guard event.type == .keyDown, !busy, savePanel == nil, dialogDepth == 0,
              !settingsPopover.isShown,!penPopover.isShown,
              selector == nil, currentTool != .cursor,
              let w = event.window ?? NSApp.keyWindow,
              w === canvas || w === toolbar,
              !(w.firstResponder is NSTextView),
              event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty
        else { return false }
        let key = event.charactersIgnoringModifiers
        // Physical US bracket positions also work on Russian layouts.
        if key == "[" || event.keyCode == 33 { adjustBrushWidth(-1); return true }
        if key == "]" || event.keyCode == 30 { adjustBrushWidth(1); return true }
        return false
    }
    @objc func refreshDevices() {
        guard !recording && !busy else { return }
        stopMicPreview()
        let selected = defaults.string(forKey: "display")
        screens = NSScreen.screens
        monitor.removeAllItems()
        for screen in screens { monitor.addItem(withTitle: screen.localizedName) }
        if let i = screens.firstIndex(where: { String(displayID($0)) == selected }) { monitor.selectItem(at: i) }
        let micID = defaults.string(forKey: "mic")
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            types = [.microphone, .external]
        } else {
            types = [.builtInMicrophone, .externalUnknown]
        }
        microphones = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio,
                                                        position: .unspecified).devices
        // Keep the system default available even if a driver reports an unusual type.
        if let device = AVCaptureDevice.default(for: .audio),
           !microphones.contains(where: { $0.uniqueID == device.uniqueID }) {
            microphones.insert(device, at: 0)
        }
        microphone.removeAllItems(); microphone.addItem(withTitle: "Без микрофона")
        for device in microphones { microphone.addItem(withTitle: device.localizedName) }
        if let i = microphones.firstIndex(where: { $0.uniqueID == micID }) { microphone.selectItem(at: i+1) }
        else if micID == nil, let d = AVCaptureDevice.default(for: .audio),
                let i = microphones.firstIndex(where: { $0.uniqueID == d.uniqueID }) { microphone.selectItem(at: i+1) }
        updateMicControls()
    }
    private var selectedMic: AVCaptureDevice? {
        let i = microphone.indexOfSelectedItem - 1
        return microphones.indices.contains(i) ? microphones[i] : nil
    }
    private func updateMicControls() {
        let enabled = selectedMic != nil && !busy && !recording
        micGain.isEnabled = enabled; micCheck.isEnabled = enabled
        micGainPresets.forEach { $0.isEnabled = enabled }
    }
    @objc private func micGainPreset(_ sender:NSButton) {
        guard AudioGain.presets.indices.contains(sender.tag),micGain.isEnabled else { return }
        micGain.doubleValue = AudioGain.presets[sender.tag]; micGainChanged(micGain)
    }
    @objc func micGainChanged(_ sender: NSSlider) {
        defaults.set(sender.doubleValue,forKey:"micGainDB"); updateMicMeter()
    }
    private func updateMicMeter(force:Bool = true) {
        let now = ProcessInfo.processInfo.systemUptime
        let gain = AudioGain.linear(micGain.doubleValue)
        if force {
            let label = AudioGain.label(gain)
            if micGainLabel.stringValue != label { micGainLabel.stringValue = label }
            // An explicit slider change should clear the old clip hold.
            micOverloadUntil = 0
        }
        let amplified = rawPeak*gain
        if previewRequested && AudioGain.overloaded(amplified) { micOverloadUntil = now+0.35 }
        let overloaded = previewRequested && now < micOverloadUntil
        let level = AudioGain.meter(amplified)
        if force || abs(micMeter.doubleValue-level) >= 0.002 {
            // No implicit layer animations chasing the latest audio value.
            CATransaction.begin(); CATransaction.setDisableActions(true)
            micMeter.doubleValue = level
            CATransaction.commit()
        }
        let changed = overloaded != micWasOverloaded
        if force || changed || now-micLabelTime >= 0.1 {
            let label = overloaded ? "⚠ Перегрузка" : (previewRequested ? "Пик "+AudioGain.peakLabel(amplified) : "Пик микрофона")
            if micLevelLabel.stringValue != label { micLevelLabel.stringValue = label }
            if force || changed {
                micLevelLabel.textColor = overloaded ? .systemOrange : .secondaryLabelColor
                micMeter.toolTip = overloaded ? AudioGain.overloadMessage : "Пик микрофона после усиления"
            }
            micWasOverloaded = overloaded; micLabelTime = now
        }
    }
    private func startMicMeter() {
        micMeterTimer?.invalidate()
        micMeterTime = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval:1.0/60,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickMicMeter() }
        }
        timer.tolerance = 0.003
        RunLoop.main.add(timer,forMode:.common)
        micMeterTimer = timer
    }
    private func tickMicMeter() {
        guard previewRequested,let preview = micPreview else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = min(0.25,max(0,now-micMeterTime))
        micMeterTime = now
        // Fast attack, short peak hold, smooth exponential decay. Polling
        // continues while the slider is dragged in the common run-loop modes.
        if let peak = preview.takePeak(),peak >= rawPeak {
            rawPeak = peak; micHoldUntil = now+0.045
        } else if now >= micHoldUntil {
            rawPeak *= exp(-dt/0.18)
            if rawPeak < 0.00001 { rawPeak = 0 }
        }
        updateMicMeter(force:false)
    }
    @objc func toggleMicPreview() {
        if previewRequested { stopMicPreview(); return }
        guard !busy,!recording,let device = selectedMic else { return }
        previewRequested = true; micGeneration += 1
        let generation = micGeneration
        micCheck.title = "Стоп"
        Task { [self] in
            let allowed = await AVCaptureDevice.requestAccess(for:.audio)
            guard previewRequested,generation == micGeneration else { return }
            guard allowed else {
                stopMicPreview()
                alert(CaptureFailure.message("Разрешите доступ к микрофону в настройках macOS.")); return
            }
            let preview = MicPreview()
            micPreview = preview
            startMicMeter()
            do { try await preview.start(device:device) }
            catch { if generation == micGeneration { stopMicPreview(); alert(error) } }
        }
    }
    private func stopMicPreview() {
        micGeneration += 1; previewRequested = false
        micMeterTimer?.invalidate(); micMeterTimer = nil
        micPreview?.stop(); micPreview = nil
        micHoldUntil = 0; micOverloadUntil = 0
        micCheck.title = "Проверить"; rawPeak = 0; updateMicMeter()
    }
    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === settingsPopover { stopMicPreview() }
    }
    func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }
    var selectedScreen: NSScreen? {
        let i = monitor.indexOfSelectedItem
        return screens.indices.contains(i) ? screens[i] : NSScreen.main
    }
    @objc func displayChanged() {
        guard savePanel == nil, dialogDepth == 0 else { return }
        if recording { toggleRecord() }
        else if !busy { closeCanvas(); refreshDevices(); if let screen = selectedScreen { createToolbar(screen: screen) } }
    }
    private func syncVideoSettings() {
        let requiresMOV = selectedCodec.requiresMOV
        if requiresMOV && selectedContainer != .mov { container.selectItem(at:VideoContainer.mov.rawValue) }
        container.item(at:VideoContainer.mp4.rawValue)?.isEnabled = !requiresMOV
        let enabled = !busy && !recording
        bitrate.isEnabled = enabled && selectedCodec.supportsRateControl
        compression.isEnabled = enabled && selectedCodec.supportsRateControl
    }
    @objc private func resolutionChanged(_ sender:NSSlider) {
        let percent = resolutionPercent
        sender.integerValue = percent
        resolutionLabel.stringValue = "\(percent)%"
        defaults.set(percent,forKey:"resolutionPercent")
    }
    @objc func changed(_ sender: NSPopUpButton) {
        if sender === codec || sender === container {
            syncVideoSettings()
            defaults.set(selectedContainer.rawValue,forKey:"videoContainer")
            defaults.set(selectedCodec.rawValue,forKey:"videoCodec")
        } else {
            // Only persist the setting that changed.
            for (control,key) in [(mode,"mode"),(fps,"fps"),(bitrate,"bitrate"),(compression,"compressionMode")] where sender === control {
                defaults.set(control.indexOfSelectedItem,forKey:key)
            }
        }
        if sender === monitor,let s = selectedScreen { defaults.set(String(displayID(s)),forKey:"display") }
        if sender === microphone {
            let i = microphone.indexOfSelectedItem-1
            defaults.set(microphones.indices.contains(i) ? microphones[i].uniqueID : "",forKey:"mic")
        }
        if sender === microphone { stopMicPreview(); updateMicControls() }
        if sender === mode || sender === monitor {
            closeCanvas()
            currentTool = isBoard ? .inkBrush : .cursor
            if let screen = selectedScreen { createToolbar(screen: screen); showSettings() }
        }
    }
    private func closeSettings() {
        stopMicPreview()
        if settingsPopover.isShown { settingsPopover.performClose(nil) }
        closePenSettings()
    }
    // Both toolbar settings buttons use the same AppKit presentation
    // path, content controller and transient-popover configuration.
    private func installPopover(_ popover:NSPopover,content:NSView,size:CGSize) {
        let controller=NSViewController()
        content.frame=CGRect(origin:.zero,size:size)
        controller.view=content
        popover.behavior = .transient
        popover.delegate=self
        popover.contentViewController=controller
        popover.contentSize=size
        content.layoutSubtreeIfNeeded()
    }
    private func presentToolbarPopover(_ popover:NSPopover,anchor:NSButton) {
        guard let toolbar=toolbar,anchor.window === toolbar else { return }
        toolbar.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        toolbar.contentView?.layoutSubtreeIfNeeded()
        popover.show(relativeTo:anchor.bounds,of:anchor,preferredEdge:.maxY)
    }
    @objc func showPenSettings() {
        guard !editingPaper,!busy,dialogDepth==0,savePanel==nil,selector==nil else { return }
        if penPopover.isShown { closePenSettings(); return }
        closeSettings()
        if toolbar==nil,let screen=selectedScreen { createToolbar(screen:screen) }
        guard let anchor=penButton else { return }
        if penPopover.contentViewController==nil {
            let heading=NSTextField(labelWithString:"Каллиграфия")
            heading.font = .systemFont(ofSize:16,weight:.semibold)
            let stack=NSStackView(views:[heading])
            stack.orientation = .vertical; stack.alignment = .leading; stack.spacing=10
            stack.translatesAutoresizingMaskIntoConstraints=false
            let specs:[(String,Double,Double,String)] = [
                ("Угол пера",-90,90,"Ориентация плоского наконечника. Используется при изгибе больше 0%."),
                ("Чувствительность",0,100,"При большем значении толщина быстрее растёт от лёгкого нажима."),
                ("Мин. толщина",0,50,"Минимальная доля толщины при лёгком нажиме."),
                ("Сужение конца",0,100,"Насколько тонким становится конец штриха при отпускании пера."),
                ("Сглаживание",0,100,"0% — прямая реакция на точки, 100% — максимальное сглаживание траектории. Не зависит от нажима.")
            ]
            for (index,spec) in specs.enumerated() {
                let name=NSTextField(labelWithString:spec.0)
                name.font = .systemFont(ofSize:12,weight:.medium)
                let value=NSTextField(labelWithString:"")
                value.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
                value.alignment = .right
                value.widthAnchor.constraint(equalToConstant:62).isActive=true
                let spacer=NSView()
                spacer.setContentHuggingPriority(.defaultLow,for:.horizontal)
                let header=NSStackView(views:[name,spacer,value])
                header.orientation = .horizontal; header.alignment = .centerY
                let slider=NSSlider(value:0,minValue:spec.1,maxValue:spec.2,target:self,action:#selector(penSettingChanged(_:)))
                slider.tag=index; slider.isContinuous=true; slider.toolTip=spec.3
                slider.widthAnchor.constraint(equalToConstant:246).isActive=true
                let cell=NSStackView(views:[header,slider])
                cell.orientation = .vertical; cell.alignment = .leading; cell.spacing=3
                // Activate cross-view constraints only after both views
                // have a common ancestor. Otherwise AppKit throws.
                header.widthAnchor.constraint(equalTo:slider.widthAnchor).isActive=true
                stack.addArrangedSubview(cell)
                penSliders.append(slider); penValues.append(value)
            }
            let reset=NSButton(title:"По умолчанию",target:self,action:#selector(resetPenSettings))
            reset.bezelStyle = .rounded
            let done=NSButton(title:"Готово",target:self,action:#selector(closePenSettings))
            done.bezelStyle = .rounded
            done.keyEquivalent="\r"
            let space=NSView()
            space.setContentHuggingPriority(.defaultLow,for:.horizontal)
            let actions=NSStackView(views:[reset,space,done])
            actions.orientation = .horizontal
            actions.alignment = .centerY
            actions.widthAnchor.constraint(equalToConstant:246).isActive=true
            stack.addArrangedSubview(actions)
            let content=NSView(frame:CGRect(x:0,y:0,width:278,height:320))
            content.addSubview(stack)
            NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:content.leadingAnchor,constant:16),
                stack.trailingAnchor.constraint(lessThanOrEqualTo:content.trailingAnchor,constant:-16),
                stack.topAnchor.constraint(equalTo:content.topAnchor,constant:14),
                stack.bottomAnchor.constraint(lessThanOrEqualTo:content.bottomAnchor,constant:-14)])
            installPopover(penPopover,content:content,
                size:CGSize(width:278,height:ceil(stack.fittingSize.height)+28))
        }
        syncPenSettings()
        presentToolbarPopover(penPopover,anchor:anchor)
    }
    @objc private func closePenSettings() {
        if penPopover.isShown { penPopover.close() }
    }
    private func syncPenSettings() {
        guard penSliders.count==5,penValues.count==5 else { return }
        let values=[calligraphy.angle,calligraphy.sensitivity*100,calligraphy.minimumWidth*100,calligraphy.taper*100,calligraphy.smoothing*100]
        for (index,value) in values.enumerated() {
            if penSliders[index].doubleValue != Double(value) { penSliders[index].doubleValue=Double(value) }
            penValues[index].stringValue=String(format:index==0 ? "%.0f°" : (index==2 ? "%.1f%%" : "%.0f%%"),Double(value))
            penSliders[index].isEnabled = !editingPaper && (index==0 || index==4 || pressureEnabled)
        }
    }
    private func applyPenSettings() {
        ink?.calligraphy=calligraphy
        for (key,value) in [("penAngle",calligraphy.angle),("penSensitivity",calligraphy.sensitivity),
                            ("penMinimumWidth",calligraphy.minimumWidth),("penTaper",calligraphy.taper),("penSmoothing",calligraphy.smoothing)] {
            if defaults.object(forKey:key)==nil || defaults.double(forKey:key) != Double(value) {
                defaults.set(Double(value),forKey:key)
            }
        }
        syncPenSettings()
    }
    @objc private func penSettingChanged(_ sender:NSSlider) {
        guard !editingPaper else { return }
        let value=CGFloat(sender.doubleValue)
        switch sender.tag {
        case 0: calligraphy.angle=max(-90,min(90,value.rounded()))
        case 1: calligraphy.sensitivity=max(0,min(100,value))/100
        case 2: calligraphy.minimumWidth=max(0,min(50,value))/100
        case 3: calligraphy.taper=max(0,min(100,value))/100
        case 4: calligraphy.smoothing=max(0,min(100,value))/100
        default:return
        }
        applyPenSettings()
    }
    @objc private func resetPenSettings() {
        guard !editingPaper else { return }
        calligraphy = .standard
        applyPenSettings()
    }
    @objc func showSettings() {
        guard !busy, !recording, savePanel == nil, dialogDepth == 0 else { return }
        if settingsPopover.isShown { closeSettings(); return }
        closePenSettings()
        if !isBoard { chooseTool(.cursor) }
        if toolbar == nil, let screen = selectedScreen { createToolbar(screen: screen) }
        guard let anchor = settingsButton else { return }
        presentToolbarPopover(settingsPopover,anchor:anchor)
    }
    @objc func showTools() {
        guard !busy, savePanel == nil, dialogDepth == 0 else { return }
        if let canvas = canvas {
            if isBoard { canvas.makeKeyAndOrderFront(nil) }
            else { canvas.orderFrontRegardless() }
            ink?.requestRender()
            toolbar?.orderFrontRegardless()
            syncCanvasControls()
        } else if let screen = selectedScreen {
            if toolbar == nil { createToolbar(screen: screen) }
            toolbar?.makeKeyAndOrderFront(nil)
        }
    }
    private func rememberBoardSize() {
        guard let canvas = canvas, ink?.paper != nil,
              let size = canvas.contentView?.bounds.size else { return }
        defaults.set(Double(size.width), forKey: "boardWidth")
        defaults.set(Double(size.height), forKey: "boardHeight")
        syncCanvasControls()
    }
    func closeCanvas() {
        finishResize()
        rememberBoardSize()
        closeSettings()
        selector?.orderOut(nil); selector = nil
        regionBorder?.orderOut(nil); regionBorder = nil; regionBorderView = nil
        canvas?.orderOut(nil); canvas = nil
        toolbar?.orderOut(nil); toolbar = nil
        toolControl = nil; paperButton = nil; editingPaper = false; recordButton = nil; pressureToggle = nil; settingsButton = nil; openButton = nil; penButton=nil
        clearCanvasButton = nil; closeCanvasButton = nil
        ink = nil; region = nil
        resizeButton = nil; brushLabel = nil; brushWidthSlider = nil
        hueStrip = nil; colorField = nil; colorPreview = nil; opacitySlider = nil; opacityLabel = nil
        glowSlider = nil; glowLabel = nil; effectTitle = nil; bendSlider = nil; bendLabel = nil
    }
    private func hideCanvas() {
        finishResize()
        rememberBoardSize()
        canvas?.orderOut(nil)
        closeSettings()
        setPaletteTarget(paper:false)
        syncCanvasControls()
        toolbar?.orderFrontRegardless()
    }
    @objc func closeBoard() {
        guard !busy, isBoard, savePanel == nil, dialogDepth == 0 else { return }
        if recording {
            let question = NSAlert()
            question.messageText = "Остановить запись и закрыть холст?"
            question.informativeText = "Запись будет завершена. Рисунок сохранится до смены режима или выхода."
            question.addButton(withTitle: "Остановить и закрыть")
            question.addButton(withTitle: "Отмена")
            guard presentAlert(question) == .alertFirstButtonReturn else { return }
            Task { await stopRecording(); hideCanvas() }
        } else { hideCanvas() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === canvas { closeBoard(); return false }
        if sender === toolbar {
            closeSettings()
            toolbar?.orderOut(nil)
            if !isBoard { chooseTool(.cursor); canvas?.orderOut(nil) }
            return false
        }
        return true
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === canvas else { return }
        rememberBoardSize()
    }
    @objc func toggleCanvas() {
        guard !busy, savePanel == nil, dialogDepth == 0, selector == nil else { return }
        if isBoard && canvas?.isVisible == true {
            closeBoard()
        } else {
            prepareCanvas()
        }
    }
    @objc func prepareCanvas() {
        guard !recording && !busy, savePanel == nil, dialogDepth == 0, let screen = selectedScreen else { return }
        if isBoard, let canvas = canvas {
            closeSettings()
            canvas.makeKeyAndOrderFront(nil); toolbar?.orderFrontRegardless()
            if let ink = ink { canvas.makeFirstResponder(ink); ink.requestRender() }
            syncCanvasControls()
            return
        }
        closeCanvas()
        if mode.indexOfSelectedItem == 1 { selectRegion(on: screen) { _ in } }
        else { openCanvas(on: screen, rect: nil) }
    }
    func selectRegion(on screen: NSScreen, completion: @escaping (Bool)->Void) {
        closeSettings()
        toolbar?.orderOut(nil)
        let panel = KeyPanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.setFrame(screen.frame, display: true)
        panel.level = .screenSaver; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.isReleasedWhenClosed = false
        let view = RegionView(frame: CGRect(origin: .zero,size: screen.frame.size))
        view.autoresizingMask = [.width,.height]; panel.contentView = view
        view.onSelect = { [weak self] rect in
            guard let self = self else { return }
            self.selector?.orderOut(nil); self.selector = nil
            if let rect = rect { completion(self.openCanvas(on:screen,rect:rect)) }
            else { if self.toolbar == nil { self.createToolbar(screen: screen) }; self.toolbar?.orderFrontRegardless(); completion(false) }
        }
        selector = panel; panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
    }
    private func boardContentSize(on screen: NSScreen) -> CGSize {
        let v = screen.frame
        let maxW = v.width, maxH = v.height
        let savedW = defaults.double(forKey: "boardWidth"), savedH = defaults.double(forKey: "boardHeight")
        let width = savedW > 0 ? savedW : min(1000, maxW)
        let height = savedH > 0 ? savedH : width * 9 / 16
        return CGSize(width: min(maxW, max(240, width)), height: min(maxH, max(160, height)))
    }
    @discardableResult
    func openCanvas(on screen: NSScreen, rect: CGRect?) -> Bool {
        let board = isBoard
        region = rect
        var frame = screen.frame
        if let rect = rect {
            frame = CGRect(x: screen.frame.minX + rect.minX,
                           y: screen.frame.maxY - rect.maxY, width: rect.width,height: rect.height)
        } else if board {
            let size = boardContentSize(on: screen), visible = screen.frame
            frame = CGRect(x: visible.midX-size.width/2, y: visible.midY-size.height/2,
                           width: size.width, height: size.height)
        }
        let style: NSWindow.StyleMask = [.borderless]
        let p = KeyPanel(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
        p.level = board ? .normal : .floating
        if board { p.isFloatingPanel = false }
        p.title = ""
        p.delegate = self
        p.isOpaque = board
        p.backgroundColor = board ? boardPaper : NSColor.black.withAlphaComponent(0.01)
        p.hasShadow = false
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = board ? [.managed] : [.canJoinAllSpaces,.fullScreenAuxiliary]
        if board {
            p.contentMinSize = CGSize(width: 240,height: 160)
            p.isMovable = true
            p.isMovableByWindowBackground = false
        }
        let view:InkView
        do {
            view=InkView(frame:CGRect(origin:.zero,size:frame.size),renderer:try MetalInkRenderer())
        } catch {
            region=nil
            alert(error)
            if toolbar == nil { createToolbar(screen:screen) }
            toolbar?.orderFrontRegardless()
            return false
        }
        view.autoresizingMask = [.width,.height]; view.paper = board ? boardPaper : nil
        currentTool = board ? .inkBrush : .cursor
        view.ink = currentColor
        view.configureTool(currentTool,diameter:thickness)
        view.allowWindowDrag = board
        if board { view.onGeometryEnd = { [weak self] in self?.rememberBoardSize() } }
        view.pressureEnabled = pressureEnabled
        view.glowIntensity = brushSettings.effect
        view.nibBend = brushBend
        view.calligraphy=calligraphy
        view.eraserOpacity = eraserSettings.opacity
        view.eraserSoftness = eraserSettings.effect
        view.onHistoryChange = { [weak self] in self?.syncClearButton() }
        view.onPointerDown = { [weak self] in self?.closePenSettings() }
        p.contentView = view
        p.onKeyboardEvent = { [weak self] event in self?.handleDrawingKeyboard(event) ?? false }
        ink = view; canvas = p
        p.ignoresMouseEvents = !board
        if board { p.makeKeyAndOrderFront(nil); p.makeFirstResponder(view) } else { p.orderFrontRegardless() }
        view.requestRender()
        closeSettings()
        toolbar?.orderOut(nil)
        createToolbar(screen: screen)
        if rect != nil { createRegionBorder(frame: frame, screen: screen) }
        if editorWindow?.window?.isVisible == true { syncEditorWindowLevels(editorVisible:true) }
        return true
    }
    private func createRegionBorder(frame: CGRect, screen: NSScreen) {
        regionBorder?.orderOut(nil)
        let outer = frame.insetBy(dx: -4, dy: -4).intersection(screen.frame)
        let p = NSPanel(contentRect: outer, styleMask: [.borderless,.nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.setFrame(outer, display: true)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        p.isOpaque = false; p.backgroundColor = .clear
        p.hasShadow = false; p.ignoresMouseEvents = true; p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        let view = RegionBorderView(frame: CGRect(origin: .zero,size: outer.size))
        view.outline = frame.offsetBy(dx: -outer.minX, dy: -outer.minY)
        p.contentView = view
        regionBorder = p; regionBorderView = view
        p.orderFrontRegardless()
    }

    private func contrastingInk(_ color: NSColor) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return .white }
        let luminance = 0.2126*rgb.redComponent + 0.7152*rgb.greenComponent + 0.0722*rgb.blueComponent
        return luminance > 0.55 ? .black : .white
    }
    private func initialPalettePosition(_ color: NSColor) -> PalettePosition {
        guard let rgb = color.usingColorSpace(.deviceRGB) else {
            return PalettePosition(hue:0.6,saturation:0,brightness:1)
        }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        rgb.getHue(&h,saturation:&s,brightness:&b,alpha:&a)
        return PalettePosition(hue:s > 0.001 && b > 0.001 ? h : 0.6,saturation:s,brightness:b)
    }
    private func setInkColor(_ color: NSColor) {
        if isBoard { boardInk = color } else { overlayInk = color }
        ink?.ink = color
        syncColorControls()
    }
    private func syncColorControls() {
        let position = palettePosition
        hueStrip?.hue = position.hue
        colorField?.hue = position.hue
        colorField?.saturation = position.saturation
        colorField?.brightness = position.brightness
        colorPreview?.color = paletteColor
        colorPreview?.toolTip = editingPaper ? "Текущий цвет фона" : "Текущий цвет чернил"
        paperButton?.color = boardPaper
        let targetState:NSControl.StateValue=editingPaper ? .on : .off
        if paperButton?.state != targetState { paperButton?.state=targetState }
    }
    private func setPaletteTarget(paper: Bool) {
        let next = paper && isBoard
        if editingPaper != next {
            editingPaper = next
            if next { closePenSettings() }
            syncColorControls()
            syncToolSettingsControls()
            syncPenSettings()
        }
    }
    @objc func togglePaperPalette(_ sender: NSButton) {
        guard isBoard,!busy,dialogDepth == 0 else {
            sender.state = editingPaper ? .on : .off
            return
        }
        setPaletteTarget(paper:!editingPaper)
    }
    private func setPaletteColor(_ color: NSColor) {
        if editingPaper { setPaper(color) }
        else { setInkColor(color) }
    }
    private func applyPalettePosition(_ position: PalettePosition) {
        palettePosition = position
        setPaletteColor(NSColor(hue:position.hue,saturation:position.saturation,
                                brightness:position.brightness,alpha:paletteColor.alphaComponent))
    }
    private func selectHue(_ hue: CGFloat) {
        var position = palettePosition
        position.hue = hue
        // Preserve the black point and its saturation. For nonblack gray,
        // selecting a hue retains the previous convenient saturated preview.
        if position.brightness > 0 && position.saturation < 0.01 { position.saturation = 1 }
        applyPalettePosition(position)
    }
    private func selectIntensity(saturation: CGFloat,brightness: CGFloat) {
        var position = palettePosition
        position.saturation = saturation
        position.brightness = brightness
        applyPalettePosition(position)
    }
    @objc func opacityChanged(_ sender: NSSlider) {
        guard !editingPaper,currentTool != .cursor else { return }
        let next=CGFloat(max(5,min(100,sender.doubleValue))/100)
        guard next != selectedSettings.opacity else { return }
        selectedSettings.opacity=next
        if currentTool == .eraser {
            ink?.eraserOpacity = eraserSettings.opacity
            defaults.set(Double(eraserSettings.opacity),forKey:"eraserOpacity")
        } else {
            ink?.ink = currentColor
            colorPreview?.color = currentColor
            defaults.set(Double(brushSettings.opacity),forKey:"brushOpacity")
        }
        opacityLabel?.stringValue=String(format:"%.0f%%",Double(selectedSettings.opacity)*100)
    }
    private func setPaper(_ color: NSColor) {
        guard isBoard, let rgb = color.usingColorSpace(.sRGB) else { return }
        let opaque = rgb.withAlphaComponent(1)
        // Background edits must not silently alter the selected ink color.
        if boardPaper != opaque {
            boardPaper=opaque; ink?.paper=opaque
            canvas?.backgroundColor=opaque
            defaults.set([Double(rgb.redComponent),Double(rgb.greenComponent),Double(rgb.blueComponent)],forKey:"boardPaper")
        }
        let hsv=[Double(paperPosition.hue),Double(paperPosition.saturation),Double(paperPosition.brightness)]
        if defaults.array(forKey:"paperHSV") as? [Double] != hsv { defaults.set(hsv,forKey:"paperHSV") }
        syncColorControls()
    }
    private func syncClearButton() {
        let restore = ink?.canRestoreClear == true
        let title = restore ? "Вернуть" : "Очистить"
        let tip = restore ? "Вернуть весь очищенный рисунок" : "Очистить холст / слой рисунка"
        if let button = clearCanvasButton {
            if button.title != title {
                button.title = title
                button.image = isBoard ? nil : NSImage(systemSymbolName:restore ? "arrow.uturn.backward" : "trash",accessibilityDescription:tip)
                button.imagePosition = isBoard ? .noImage : .imageLeading
                button.toolTip = tip
            }
            let enabled = canvas?.isVisible == true && !busy && ink?.canClearDrawing == true
            if button.isEnabled != enabled { button.isEnabled = enabled }
        }
    }
    private func syncCanvasControls() {
        let visible = canvas?.isVisible == true
        syncClearButton()
        closeCanvasButton?.isEnabled = visible && !busy
        openButton?.isEnabled = !busy && (!recording || (isBoard && visible))
        if isBoard {
            let title = visible ? "Закрыть" : "Открыть"
            let tip = visible ? "Закрыть холст, сохранив рисунок" : "Открыть холст"
            if openButton?.title != title {
                openButton?.title = title
                openButton?.image = nil
                openButton?.imagePosition = .noImage
                openButton?.toolTip = tip
            }
        }
    }
    private func finishResize() {
        resizeMode = false
        ink?.editingGeometry = false
        resizeButton?.title = "Размер"
        resizeButton?.image = nil
        resizeButton?.imagePosition = .noImage
        resizeButton?.toolTip = "Размер и формат холста"
        rememberBoardSize()
    }
    @objc func showCanvasSizeMenu(_ sender: NSButton) {
        guard isBoard,!recording,!busy,savePanel == nil,dialogDepth == 0 else { return }
        if resizeMode { finishResize(); return }
        let menu = NSMenu(title:"Размер холста")
        let sizes: [(String,Int)] = [("Свободный размер…",4),("16:9",1),("4:3",2),("1:1",3)]
        for (title,tag) in sizes {
            if tag == 1 { menu.addItem(.separator()) }
            let item = NSMenuItem(title:title,action:#selector(sizeChanged(_:)),keyEquivalent:"")
            item.target = self
            item.tag = tag
            menu.addItem(item)
        }
        menu.popUp(positioning:nil,at:CGPoint(x:0,y:0),in:sender)
    }
    private func toggleBoardResize() {
        guard isBoard,!recording,!busy else { return }
        if resizeMode { finishResize(); return }
        if canvas?.isVisible != true { prepareCanvas() }
        guard let canvas = canvas, let ink = ink else { return }
        closeSettings()
        canvas.makeKeyAndOrderFront(nil)
        toolbar?.orderFrontRegardless()
        resizeMode = true
        ink.editingGeometry = true
        resizeButton?.title = "Готово"
        resizeButton?.image = nil
        resizeButton?.imagePosition = .noImage
        resizeButton?.toolTip = "Завершить изменение размера холста"
        syncCanvasControls()
    }
    @objc func sizeChanged(_ sender: NSMenuItem) {
        let selection = sender.tag
        guard (1...4).contains(selection), isBoard,!recording,!busy,savePanel == nil,dialogDepth == 0 else { return }
        if canvas?.isVisible != true { prepareCanvas() }
        guard let canvas = canvas, let screen = selectedScreen else { return }
        if selection == 4 {
            if !resizeMode { toggleBoardResize() }
            return
        }
        finishResize()
        let visible = screen.visibleFrame
        // Reserve room below the floating toolbar, then fit a comfortable
        // preset at 80% of that workspace while preserving aspect ratio.
        let top = min(visible.maxY,toolbar?.frame.minY ?? visible.maxY)-12
        let workspace = CGRect(x:visible.minX,y:visible.minY,width:visible.width,
                               height:max(160,top-visible.minY))
        let ratio: CGFloat = selection == 1 ? 16.0/9.0 : (selection == 2 ? 4.0/3.0 : 1)
        let w = min(workspace.width*0.8,workspace.height*0.8*ratio), h = w/ratio
        canvas.setFrame(CGRect(x:workspace.midX-w/2,y:workspace.midY-h/2,width:w,height:h),display:true)
        canvas.makeKeyAndOrderFront(nil)
        toolbar?.orderFrontRegardless()
        rememberBoardSize()
    }

    func createToolbar(screen: NSScreen) {
        closePenSettings()
        // Measure the actual groups before choosing the layout; no stretching
        // a pop-up to fill unused space or squeezing/truncating labels.
        let available = max(300,screen.visibleFrame.width-20)
        let p = KeyPanel(contentRect: CGRect(x:0,y:0,width:available,height:100),
                         styleMask:[.titled,.closable,.utilityWindow,.nonactivatingPanel],backing:.buffered,defer:false)
        p.title = "Vihvater"; p.level = .statusBar; p.hidesOnDeactivate = false; p.delegate = self
        p.isReleasedWhenClosed = false; p.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        func button(_ title:String,_ symbol:String,_ action:Selector,_ tip:String? = nil) -> NSButton {
            let b = NSButton(title:title,target:self,action:action)
            b.bezelStyle = .rounded; b.controlSize = .regular; b.font = .systemFont(ofSize:11,weight:.medium)
            b.toolTip = tip ?? title
            if let image = NSImage(systemSymbolName:symbol,accessibilityDescription:tip ?? title) {
                b.image = image; b.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            } else if title.isEmpty { b.title = String((tip ?? "?").prefix(1)) }
            b.heightAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true
            b.widthAnchor.constraint(greaterThanOrEqualToConstant:32).isActive = true
            b.setContentCompressionResistancePriority(.required,for:.horizontal)
            return b
        }
        func label(_ value:String) -> NSTextField {
            let l = NSTextField(labelWithString:value); l.font = .systemFont(ofSize:11,weight:.medium)
            l.textColor = .secondaryLabelColor
            l.setContentCompressionResistancePriority(.required,for:.horizontal)
            l.setContentHuggingPriority(.required,for:.horizontal)
            return l
        }
        func row(_ views:[NSView]) -> NSStackView {
            let stack = NSStackView(views:views); stack.orientation = .horizontal
            stack.alignment = .centerY; stack.spacing = ToolbarStyle.gap; return stack
        }
        func group(_ title:String,_ views:[NSView]) -> NSStackView {
            var elements = views
            if !title.isEmpty {
                let name = label(title)
                name.font = .systemFont(ofSize:11,weight:.semibold)
                elements.insert(name,at:0)
            }
            let g = row(elements)
            g.edgeInsets = NSEdgeInsets(top:3,left:7,bottom:3,right:7)
            g.wantsLayer = true
            g.layer?.cornerRadius = 9
            g.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
            g.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.24).cgColor
            g.layer?.borderWidth = 0.5
            g.setContentHuggingPriority(.required,for:.horizontal)
            g.setContentCompressionResistancePriority(.required,for:.horizontal)
            return g
        }
        func space() -> NSView {
            let v = NSView()
            v.setContentHuggingPriority(.defaultLow,for:.horizontal)
            return v
        }
        var sliderWidths:[NSLayoutConstraint] = []
        func slider(_ value:Double,_ min:Double,_ max:Double,_ action:Selector,_ tip:String,_ w:CGFloat) -> NSSlider {
            let s = NSSlider(value:value,minValue:min,maxValue:max,target:self,action:action)
            s.controlSize = .small; s.isContinuous = true; s.toolTip = tip
            let width = s.widthAnchor.constraint(equalToConstant:w)
            width.isActive = true
            sliderWidths.append(width)
            s.heightAnchor.constraint(equalToConstant:19).isActive = true
            return s
        }
        let labels = ["Чернила","Ластик","Курсор"]
        let tools = NSSegmentedControl(labels:labels,trackingMode:.selectOne,target:self,action:#selector(toolChanged(_:)))
        tools.controlSize = .regular; tools.segmentStyle = .rounded
        tools.heightAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true
        for (i,symbol) in ["paintbrush.pointed.fill","eraser","cursorarrow"].enumerated() {
            if let image = NSImage(systemSymbolName:symbol,accessibilityDescription:labels[i]) {
                tools.setImage(image,forSegment:i); tools.setLabel("",forSegment:i)
            }
            tools.setToolTip(labels[i],forSegment:i); tools.setWidth(32,forSegment:i)
        }
        tools.selectedSegment = currentTool.rawValue; toolControl = tools
        let strip = HueStrip(frame:.zero); hueStrip = strip
        strip.widthAnchor.constraint(equalToConstant:92).isActive = true
        strip.heightAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true
        strip.toolTip = "Оттенок"; strip.onColor = { [weak self,weak strip] _ in
            if let hue = strip?.hue { self?.selectHue(hue) }
        }
        let field = InkColorField(frame:.zero); colorField = field
        field.widthAnchor.constraint(equalToConstant:86).isActive = true
        field.heightAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true
        field.toolTip = "Насыщенность / яркость"
        field.onChange = { [weak self] sat,val in
            guard let self = self else { return }
            self.selectIntensity(saturation:sat,brightness:val)
        }
        let preview = InkColorPreview(frame:.zero); colorPreview = preview
        preview.widthAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true; preview.heightAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true
        preview.toolTip = "Текущий цвет чернил"
        let sliderWidth: CGFloat = 108
        func sliderValue(_ text:String) -> NSTextField {
            let value = label(text)
            value.font = .monospacedDigitSystemFont(ofSize:11,weight:.semibold)
            value.textColor = .labelColor
            value.alignment = .right
            return value
        }
        func parameter(_ title:String,_ control:NSSlider,_ value:NSTextField) -> NSStackView {
            let name = label(title)
            if control === glowSlider { effectTitle = name }
            let header = row([name,space(),value])
            header.spacing = 4
            let stack = NSStackView(views:[header,control])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 0
            header.widthAnchor.constraint(equalTo:control.widthAnchor).isActive = true
            stack.setContentHuggingPriority(.required,for:.horizontal)
            stack.setContentCompressionResistancePriority(.required,for:.horizontal)
            return stack
        }
        let opacity = slider(100,5,100,#selector(opacityChanged(_:)),"Непрозрачность",sliderWidth); opacitySlider = opacity
        let opacityValue = sliderValue("100%"); opacityLabel = opacityValue
        let glow = slider(Double(glowIntensity)*100,0,100,#selector(glowChanged(_:)),"Интенсивность эффекта",sliderWidth)
        glowSlider = glow
        let glowValue = sliderValue(String(format:"%.0f%%",Double(glowIntensity)*100))
        glowLabel = glowValue
        glow.isEnabled = currentTool != .cursor
        let bend = slider(Double(brushBend)*100,0,100,#selector(bendChanged(_:)),
                          "Изгиб: 0% — круглая кисть, 100% — наклонное перо",sliderWidth)
        bendSlider = bend
        let bendValue = sliderValue(String(format:"%.0f%%",Double(brushBend)*100))
        bendLabel = bendValue
        let undoButton = button("","arrow.uturn.backward",#selector(undo),"Отмена (⌘Z)")
        let redoButton = button("","arrow.uturn.forward",#selector(redo),"Повтор")
        let clearButton = button("Очистить","trash",#selector(clear),"Очистить холст / слой рисунка")
        if isBoard {
            clearButton.image = nil
            clearButton.imagePosition = .noImage
        }
        clearButton.widthAnchor.constraint(greaterThanOrEqualToConstant:isBoard ? 72 : 94).isActive = true
        let config = ToolbarActionButton(title:"Настройки",target:self,action:#selector(showSettings))
        config.toolTip = "Настройки записи"
        settingsButton = config
        let record = ToolbarActionButton(title:recording ? "Стоп" : (screenPermissionPending ? "Доступ" : "Запись"),target:self,action:#selector(toggleRecord))
        record.isRecordingAction = true
        record.toolTip = "Начать или остановить запись (⌘R)"
        let rightWidth: CGFloat = 126
        let actionHeight: CGFloat = 36
        for action in [config,record] {
            action.isBordered = false
            action.widthAnchor.constraint(equalToConstant:rightWidth).isActive = true
            action.heightAnchor.constraint(equalToConstant:actionHeight).isActive = true
            action.setContentCompressionResistancePriority(.required,for:.horizontal)
        }
        recordButton = record
        let palette = group("",[strip,field,preview])
        preview.onSelectInk = { [weak self] in self?.setPaletteTarget(paper:false) }
        let width = slider(Double(thickness),Double(DrawingTool.minimumDiameter),Double(currentTool.maximumDiameter),
                           #selector(widthChanged(_:)),"Размер · [ уменьшить / ] увеличить",sliderWidth)
        brushWidthSlider = width
        let widthValue = sliderValue(strokeWidthText()); brushLabel = widthValue
        widthValue.toolTip = "Размер в пунктах: максимальный диаметр чернил или диаметр ластика"
        let pressure = NSButton(checkboxWithTitle:"Нажим",target:self,action:#selector(pressureChanged(_:)))
        pressure.controlSize = .regular; pressure.state = pressureEnabled ? .on : .off; pressureToggle = pressure
        pressure.heightAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true
        // Explicit native button with first-click handling when the
        // floating toolbar is not the active/key window.
        let pen=PenSettingsButton(title:"Перо",target:self,action:#selector(showPenSettings))
        pen.bezelStyle = .rounded
        pen.controlSize = .regular
        pen.font = .systemFont(ofSize:11,weight:.medium)
        pen.image=NSImage(systemSymbolName:"slider.horizontal.3",accessibilityDescription:"Настройки каллиграфии")
        pen.imagePosition = .imageLeading
        pen.toolTip="Настройки каллиграфии"
        pen.widthAnchor.constraint(greaterThanOrEqualToConstant:68).isActive=true
        pen.heightAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive=true
        pen.setContentCompressionResistancePriority(.required,for:.horizontal)
        penButton=pen
        let toolGroup = group("",[tools,undoButton,redoButton,pressure,pen])
        let parameters = [
            parameter("Размер",width,widthValue),
            parameter("Плотность",opacity,opacityValue),
            parameter("Свечение",glow,glowValue),
            parameter("Изгиб",bend,bendValue)
        ]
        openButton = nil
        closeCanvasButton = nil
        clearCanvasButton = clearButton
        var boardControls:[NSView] = []
        if !isFullScreenMode {
            let open = button(isBoard ? "Открыть" : "Выбрать",isBoard ? "rectangle" : "viewfinder",#selector(toggleCanvas),isBoard ? "Открыть холст" : "Выбрать область экрана")
            if isBoard {
                open.image = nil
                open.imagePosition = .noImage
            }
            open.widthAnchor.constraint(equalToConstant:84).isActive = true
            openButton = open
            if !isBoard { boardControls.append(open) }
        }
        if isBoard {
            let well = PaletteTargetButton(title:"Фон",target:self,action:#selector(togglePaperPalette(_:)))
            well.setButtonType(.pushOnPushOff)
            well.isBordered = false
            well.color = boardPaper
            well.toolTip = "Редактировать фон в общей палитре. Повторное нажатие — цвет чернил."
            well.widthAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true
            well.heightAnchor.constraint(equalToConstant:ToolbarStyle.height).isActive = true
            paperButton = well
            let resize = button(resizeMode ? "Готово" : "Размер",resizeMode ? "checkmark" : "arrow.up.left.and.arrow.down.right",#selector(showCanvasSizeMenu),"Размер и формат холста")
            resizeButton = resize
            resize.image = nil
            resize.imagePosition = .noImage
            resize.widthAnchor.constraint(equalToConstant:68).isActive = true
            boardControls += [well,resize,clearButton]
            if let open = openButton { boardControls.append(open) }
        } else if isFullScreenMode {
            // The whole monitor needs no region/layer selection. Drawing is
            // activated by its tool; Cursor returns normal mouse interaction.
            boardControls.append(clearButton)
        } else {
            let close = button("Скрыть","eye.slash",#selector(hideOverlay),"Скрыть рисование")
            closeCanvasButton = close
            boardControls += [clearButton,close]
        }
        let canvasControls = group(isBoard ? "Холст" : (isFullScreenMode ? "Экран" : "Область"),boardControls)
        // Fixed right column, with a measured grid on the left. Both rows
        // share exactly the same edges; parameters stay compact even on
        // very wide monitors. Narrow displays wrap only the left column.
        let topGroups: [NSView] = [toolGroup,palette,canvasControls]
        let gap = ToolbarStyle.gap
        let outer: CGFloat = 7
        let leftBudget = max(140,available-rightWidth-gap-2*outer)
        let topWidths = topGroups.map { ceil($0.fittingSize.width) }
        let fullTop = topWidths.reduce(0,+)+gap*2
        let parameterGap: CGFloat = 12
        let minFour = sliderWidth*4+parameterGap*3+14
        let leftWidth = ceil(max(topWidths.max() ?? 0,min(leftBudget,max(fullTop,minFour))))
        var lines:[NSStackView] = []
        var pending:[NSView] = []
        var pendingWidth: CGFloat = 0
        for (index,view) in topGroups.enumerated() {
            let nextWidth = topWidths[index]+(pending.isEmpty ? 0 : gap)
            if !pending.isEmpty && pendingWidth+nextWidth > leftWidth {
                let line = row(pending)
                line.distribution = .equalSpacing
                lines.append(line)
                pending = []; pendingWidth = 0
            }
            pendingWidth += topWidths[index]+(pending.isEmpty ? 0 : gap)
            pending.append(view)
        }
        if !pending.isEmpty {
            let line = row(pending)
            line.distribution = .equalSpacing
            lines.append(line)
        }
        let columns = leftWidth >= minFour ? 4 : (leftWidth >= sliderWidth*2+parameterGap+14 ? 2 : 1)
        // Equal cells, exact shared edges and a constant 12-point gutter.
        // Do not cap the track and distribute the remaining space as holes.
        let compactWidth = max(sliderWidth,floor((leftWidth-14-parameterGap*CGFloat(columns-1))/CGFloat(columns)))
        for constraint in sliderWidths { constraint.constant = compactWidth }
        for start in stride(from:0,to:parameters.count,by:columns) {
            let line = group("",Array(parameters[start..<min(start+columns,parameters.count)]))
            line.spacing = parameterGap
            line.distribution = .equalSpacing
            lines.append(line)
        }
        let left = NSStackView(views:lines)
        left.orientation = .vertical; left.alignment = .leading; left.spacing = 5
        left.widthAnchor.constraint(equalToConstant:leftWidth).isActive = true
        for line in lines { line.widthAnchor.constraint(equalTo:left.widthAnchor).isActive = true }
        let leftHeight = ceil(left.fittingSize.height)
        let viewportWidth = min(leftBudget,leftWidth)
        let scrolling = leftWidth > viewportWidth
        let panelHeight = max(leftHeight+(scrolling ? 14 : 0),actionHeight*2+6)
        let leftView: NSView
        if scrolling {
            // Keep recording actions visible even when the display is
            // narrower than an indivisible canvas-controls group.
            let scroll = NSScrollView(frame:.zero)
            scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
            let document = NSView(frame:CGRect(x:0,y:0,width:leftWidth,height:leftHeight))
            left.translatesAutoresizingMaskIntoConstraints = false
            document.addSubview(left)
            NSLayoutConstraint.activate([left.leadingAnchor.constraint(equalTo:document.leadingAnchor),
                left.topAnchor.constraint(equalTo:document.topAnchor)])
            scroll.documentView = document
            scroll.widthAnchor.constraint(equalToConstant:viewportWidth).isActive = true
            scroll.heightAnchor.constraint(equalToConstant:panelHeight).isActive = true
            leftView = scroll
        } else {
            leftView = left
        }
        let actionSpace = NSView()
        actionSpace.setContentHuggingPriority(.defaultLow,for:.vertical)
        let actions = NSStackView(views:[config,actionSpace,record])
        actions.orientation = .vertical; actions.alignment = .centerX; actions.spacing = 3
        actions.edgeInsets = NSEdgeInsets(top:0,left:0,bottom:0,right:0)
        actions.widthAnchor.constraint(equalToConstant:rightWidth).isActive = true
        actions.heightAnchor.constraint(equalToConstant:panelHeight).isActive = true
        let stack = row([leftView,actions])
        stack.alignment = .top
        stack.translatesAutoresizingMaskIntoConstraints = false
        let w = viewportWidth+gap+rightWidth+2*outer
        let h = panelHeight+2*outer
        let content = NSView(frame:CGRect(x:0,y:0,width:w,height:h))
        content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:content.leadingAnchor,constant:outer),
            stack.trailingAnchor.constraint(equalTo:content.trailingAnchor,constant:-outer),
            stack.topAnchor.constraint(equalTo:content.topAnchor,constant:outer),
            stack.bottomAnchor.constraint(equalTo:content.bottomAnchor,constant:-outer)])
        p.contentView = content
        p.setContentSize(CGSize(width:w,height:h))
        p.setFrameOrigin(CGPoint(x:screen.visibleFrame.midX-p.frame.width/2,y:screen.visibleFrame.maxY-p.frame.height-8))
        p.onKeyboardEvent = { [weak self] event in self?.handleDrawingKeyboard(event) ?? false }
        toolbar = p
        syncCanvasControls(); syncColorControls(); syncToolSettingsControls()
        p.orderFrontRegardless()
    }
    @objc func hideOverlay() {
        guard !isBoard else { return }
        closeSettings(); chooseTool(.cursor); canvas?.orderOut(nil); toolbar?.orderOut(nil)
    }
    private func syncToolSettingsControls() {
        let drawing = !editingPaper && currentTool != .cursor
        let erasing = currentTool == .eraser
        let brush = drawing && currentTool == .inkBrush
        brushWidthSlider?.isEnabled = drawing
        brushWidthSlider?.maxValue = Double(currentTool.maximumDiameter)
        brushWidthSlider?.doubleValue = Double(thickness)
        brushWidthSlider?.toolTip = "Размер 1–\(Int(currentTool.maximumDiameter)) пт · [ уменьшить / ] увеличить"
        brushLabel?.stringValue = strokeWidthText()
        opacitySlider?.isEnabled = drawing
        opacitySlider?.doubleValue = Double(selectedSettings.opacity)*100
        opacityLabel?.stringValue = String(format:"%.0f%%",Double(selectedSettings.opacity)*100)
        glowSlider?.isEnabled = drawing
        glowSlider?.doubleValue = Double(glowIntensity)*100
        glowLabel?.stringValue = String(format:"%.0f%%",Double(glowIntensity)*100)
        effectTitle?.stringValue = erasing ? "Мягкость" : "Свечение"
        glowSlider?.toolTip = erasing ? "Мягкость края ластика" : "Интенсивность свечения чернил"
        pressureToggle?.isEnabled = brush
        penButton?.isEnabled = !editingPaper && !busy && savePanel == nil && dialogDepth == 0
        bendSlider?.isEnabled = brush
        brushLabel?.textColor = drawing ? .labelColor : .secondaryLabelColor
        opacityLabel?.textColor = drawing ? .labelColor : .secondaryLabelColor
        glowLabel?.textColor = drawing ? .labelColor : .secondaryLabelColor
        bendSlider?.doubleValue = Double(brushBend)*100
        bendLabel?.stringValue = String(format:"%.0f%%",Double(brushBend)*100)
        bendLabel?.textColor = brush ? .labelColor : .secondaryLabelColor
    }
    private func chooseTool(_ tool: DrawingTool) {
        closePenSettings()
        if resizeMode { finishResize() }
        currentTool = tool
        ink?.configureTool(tool,diameter:thickness)
        if editingPaper { setPaletteTarget(paper:false) }
        else { syncToolSettingsControls() }
        if toolControl?.selectedSegment != tool.rawValue { toolControl?.selectedSegment = tool.rawValue }
        let ignore = !isBoard && tool == .cursor
        if canvas?.ignoresMouseEvents != ignore { canvas?.ignoresMouseEvents = ignore }
        if !isBoard && tool != .cursor && canvas?.isVisible != true {
            canvas?.orderFrontRegardless()
            ink?.requestRender()
        }
        syncCanvasControls()
        ink?.updateCursorUnderPointer()
    }
    @objc func toolChanged(_ sender: NSSegmentedControl) {
        let selected = DrawingTool(rawValue:sender.selectedSegment) ?? .inkBrush
        guard !busy, savePanel == nil, dialogDepth == 0 else {
            sender.selectedSegment = currentTool.rawValue
            return
        }
        if isFullScreenMode, selected != .cursor, canvas == nil {
            guard let screen = selectedScreen else {
                sender.selectedSegment = currentTool.rawValue
                return
            }
            // Lazy full-screen overlay: no separate layer button needed.
            guard openCanvas(on:screen,rect:nil) else { sender.selectedSegment=currentTool.rawValue; return }
        }
        chooseTool(selected)
        if selected != .cursor {
            // Drawing tools deliberately take keyboard focus when chosen.
            if !NSApp.isActive { NSApp.activate(ignoringOtherApps:true) }
            if let canvas = canvas,canvas.isVisible {
                if !canvas.isKeyWindow { canvas.makeKey() }
                if let ink = ink,canvas.firstResponder !== ink { canvas.makeFirstResponder(ink) }
            }
            ink?.updateCursorUnderPointer()
        }
    }
    @objc func glowChanged(_ sender: NSSlider) {
        guard !editingPaper,currentTool != .cursor else { return }
        let next=CGFloat(max(0,min(100,sender.doubleValue))/100)
        guard next != glowIntensity else { return }
        glowIntensity=next
        if currentTool == .eraser {
            ink?.eraserSoftness = eraserSettings.effect
            defaults.set(Double(eraserSettings.effect),forKey:"eraserSoftness")
        } else {
            ink?.glowIntensity = brushSettings.effect
            defaults.set(Double(brushSettings.effect),forKey:"glowIntensity")
        }
        glowLabel?.stringValue = String(format:"%.0f%%",Double(glowIntensity)*100)
    }
    @objc func bendChanged(_ sender: NSSlider) {
        guard !editingPaper,currentTool == .inkBrush else { return }
        let next=CGFloat(max(0,min(100,sender.doubleValue))/100)
        guard next != brushBend else { return }
        brushBend=next
        ink?.nibBend = brushBend
        bendLabel?.stringValue = String(format:"%.0f%%",Double(brushBend)*100)
        defaults.set(Double(brushBend),forKey:"brushBend")
    }
    @objc func pressureChanged(_ sender: NSButton) {
        guard !editingPaper,currentTool == .inkBrush else {
            sender.state = pressureEnabled ? .on : .off
            return
        }
        pressureEnabled = sender.state == .on
        ink?.pressureEnabled = pressureEnabled
        defaults.set(pressureEnabled, forKey: "pressureEnabled")
        syncPenSettings()
    }
    private func strokeWidthText() -> String {
        guard currentTool != .cursor else { return "—" }
        let diameter = Double(currentTool.nominalDiameter(thickness))
        return String(format:"%.1f пт",diameter)
    }
    private func setBrushWidth(_ value: CGFloat) {
        guard !editingPaper,currentTool != .cursor else { return }
        let next=currentTool.clampedDiameter(value)
        guard next != thickness else { return }
        thickness=next
        brushWidthSlider?.doubleValue = Double(thickness)
        ink?.configureTool(currentTool,diameter:thickness)
        defaults.set(Double(thickness),forKey:currentTool == .eraser ? "eraserDiameter" : "brushDiameter")
        brushLabel?.stringValue = strokeWidthText()
    }
    private func adjustBrushWidth(_ direction: CGFloat) {
        // Photoshop-style steps: finer at small sizes, larger at wide sizes.
        let step: CGFloat = thickness < 8 ? 1 : (thickness < 30 ? 2 : 5)
        setBrushWidth(thickness+direction*step)
    }
    @objc func widthChanged(_ sender: NSSlider) {
        setBrushWidth(CGFloat(sender.doubleValue))
    }
    @objc func undo() { ink?.undoStroke() }
    @objc func redo() { ink?.redoStroke() }
    @objc func clear() { ink?.clear() }

    // A board always has normal window stacking, unlike the drawing overlay.
    private func syncEditorWindowLevels(editorVisible:Bool) {
        guard dialogDepth == 0 else { return }
        let canvasLevel:NSWindow.Level = isBoard || editorVisible ? .normal : .floating
        let borderLevel:NSWindow.Level = editorVisible ? .normal : NSWindow.Level(rawValue:NSWindow.Level.floating.rawValue+1)
        if let canvas = canvas,canvas.level != canvasLevel { canvas.level = canvasLevel }
        if let border = regionBorder,border.level != borderLevel { border.level = borderLevel }
    }
    @objc func showEditor() {
        guard !recording, !busy, savePanel == nil, selector == nil else { return }
        if let editor = editorWindow, editor.window?.isVisible == true {
            syncEditorWindowLevels(editorVisible:true)
            NSApp.activate(ignoringOtherApps: true)
            editor.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard dialogDepth == 0 else { return }
        closeSettings()
        finishResize()
        let editor = editorWindow ?? EditorWindow()
        editorWindow = editor
        editor.window?.level = .normal
        editor.didClose = { [weak self] in
            self?.syncEditorWindowLevels(editorVisible:false)
            self?.editorWindow?.didClose = nil
        }
        syncEditorWindowLevels(editorVisible:true)
        NSApp.activate(ignoringOtherApps: true)
        editor.showWindow(nil)
        editor.window?.makeKeyAndOrderFront(nil)
    }
    @objc func editLastRecording() {
        guard !recording, !busy, savePanel == nil, selector == nil else { return }
        guard let path = defaults.string(forKey: "lastEditorRecording"),
              FileManager.default.fileExists(atPath: path) else {
            if dialogDepth == 0 { alert(CaptureFailure.message("Последняя запись недоступна. Откройте видео в редакторе.")) }
            return
        }
        showEditor()
        if let editor = editorWindow, editor.window?.isVisible == true {
            editor.model.addVideos([URL(fileURLWithPath: path)])
        }
    }

    @objc func toggleRecord() {
        if let panel = savePanel {
            NSApp.activate(ignoringOtherApps:true)
            panel.makeKeyAndOrderFront(nil)
            return
        }
        guard !busy, dialogDepth == 0, selector == nil else { return }
        if recording { Task { await stopRecording() }; return }
        if let editor = editorWindow,editor.window?.isVisible == true {
            guard editor.window?.attachedSheet == nil else { editor.window?.makeKeyAndOrderFront(nil); return }
            editor.model.pause()
        }
        closeSettings()
        finishResize()
        // Request permission from the explicit Record action, before selecting a file.
        guard requestScreenRecordingAccess() else { return }
        guard let screen = selectedScreen else { return }
        if canvas == nil && mode.indexOfSelectedItem == 1 {
            selectRegion(on: screen) { [weak self] ok in if ok { self?.chooseFileAndStart() } }
        } else {
            if canvas == nil && !openCanvas(on:screen,rect:nil) { return }
            // Reopen a hidden board without raising one already visible.
            if isBoard,let canvas = canvas,!canvas.isVisible { canvas.makeKeyAndOrderFront(nil); ink?.requestRender() }
            syncCanvasControls()
            chooseFileAndStart()
        }
    }
    private func requestScreenRecordingAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            screenPermissionPending = false
            recordButton?.title = "Запись"
            recordButton?.toolTip = "Начать или остановить запись (⌘R)"
            stopItem.title = "Начать запись"
            return true
        }
        let previouslyRequested = screenPermissionPending
        let snapshot = lowerDrawingWindows()
        NSApp.activate(ignoringOtherApps:true)
        // The native macOS permission dialog is never replaced by an NSAlert.
        let allowed = CGRequestScreenCaptureAccess()
        restoreDrawingWindows(snapshot)
        if allowed {
            screenPermissionPending = false
            recordButton?.title = "Запись"
            recordButton?.toolTip = "Начать или остановить запись (⌘R)"
            stopItem.title = "Начать запись"
            return true
        }
        screenPermissionPending = true
        recordButton?.title = "Доступ"
        recordButton?.toolTip = "Разрешение записи экрана в системных настройках macOS"
        stopItem.title = "Разрешение записи экрана…"
        // macOS may not show the native alert again after a refusal. On a
        // subsequent explicit click, offer the real system preference pane.
        if previouslyRequested, let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        return false
    }
    // Canvas/toolbar use elevated window levels. A regular AppKit save
    // panel or permission/error dialog can otherwise appear behind them,
    // creating an apparent deadlock even while the modal event loop runs.
    private struct DialogWindow {
        let window: NSWindow
        let level: NSWindow.Level
        let ignoresMouseEvents: Bool
    }
    private func lowerDrawingWindows() -> [DialogWindow] {
        closePenSettings()
        dialogDepth += 1
        ink?.updateModifiers([])
        let windows: [NSWindow?] = [canvas,toolbar,regionBorder,selector]
        var snapshot: [DialogWindow] = []
        for case let w? in windows {
            snapshot.append(DialogWindow(window:w,level:w.level,ignoresMouseEvents:w.ignoresMouseEvents))
            if w.level != .normal { w.level = .normal }
            w.ignoresMouseEvents = true
        }
        return snapshot
    }
    private func restoreDrawingWindows(_ snapshot: [DialogWindow]) {
        for entry in snapshot {
            if entry.window.level != entry.level { entry.window.level = entry.level }
            entry.window.ignoresMouseEvents = entry.ignoresMouseEvents
        }
        dialogDepth = max(0,dialogDepth-1)
        if dialogDepth == 0 {
            syncEditorWindowLevels(editorVisible:editorWindow?.window?.isVisible == true)
            if isBoard,let canvas = canvas,canvas.isKeyWindow,let ink = ink {
                canvas.makeFirstResponder(ink)
            }
            if toolbar?.isVisible == true { toolbar?.orderFrontRegardless() }
            ink?.updateModifiers(NSEvent.modifierFlags)
        }
    }
    private func presentAlert(_ question: NSAlert) -> NSApplication.ModalResponse {
        let snapshot = lowerDrawingWindows()
        defer { restoreDrawingWindows(snapshot) }
        NSApp.activate(ignoringOtherApps:true)
        question.window.level = .modalPanel
        question.window.center()
        return question.runModal()
    }
    func chooseFileAndStart() {
        guard savePanel == nil, !busy, !recording else { return }
        closeSettings()
        let panel = NSSavePanel()
        let format = selectedContainer
        panel.allowedContentTypes = [format == .mov ? .quickTimeMovie : .mpeg4Movie]
        panel.nameFieldStringValue = "Vihvater-" + ISO8601DateFormatter().string(from:Date()).replacingOccurrences(of:":",with:"-") + "." + format.fileExtension
        if selectedCodec == .uncompressed { panel.message = "Несжатое видео MOV может занимать сотни гигабайт в час. Звук остаётся AAC." }
        else if selectedCodec == .proRes { panel.message = "ProRes 422 предназначен для монтажа и может занимать значительно больше места, чем HEVC." }
        panel.canCreateDirectories = true
        panel.title = "Сохранить запись Vihvater"
        panel.prompt = "Начать запись"
        panel.level = .modalPanel
        if let screen = selectedScreen {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(CGPoint(x:frame.midX-panel.frame.width/2,y:frame.midY-panel.frame.height/2))
        }
        savePanel = panel
        recordButton?.title = "Выбор файла…"
        let snapshot = lowerDrawingWindows()
        NSApp.activate(ignoringOtherApps:true)
        // Avoid a nested blocking runModal() from a nonactivating toolbar.
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                let url = response == .OK ? panel.url : nil
                panel.orderOut(nil)
                self.savePanel = nil
                self.restoreDrawingWindows(snapshot)
                self.recordButton?.title = "Запись"
                guard let url = url else { return }
                // Never overwrite an existing video.
                if FileManager.default.fileExists(atPath:url.path) {
                    self.alert(CaptureFailure.message("Выберите новое имя файла."))
                    return
                }
                Task { @MainActor in await self.startRecording(url:url) }
            }
        }
        panel.makeKeyAndOrderFront(nil)
    }
    func setBusy(_ value: Bool) {
        busy = value
        if value { closePenSettings() }
        penButton?.isEnabled = !value && !editingPaper
        for c in [mode,monitor,microphone,fps,container,codec] { c.isEnabled = !value && !recording }
        resolution.isEnabled = !value && !recording
        syncVideoSettings()
        stopItem.isEnabled = !value
        updateMicControls()
        settingsButton?.isEnabled = !value && !recording
        openButton?.isEnabled = !value && !recording
        recordButton?.isEnabled = !value
        paperButton?.isEnabled = !value
        resizeButton?.isEnabled = !value && !recording
        ink?.allowWindowDrag = isBoard && !value && !recording
        if value || recording { finishResize() }
        syncCanvasControls()
    }
    // AppKit global points have a bottom-left origin; ScreenCaptureKit
    // display-local crop points have a top-left origin.
    static func boardCaptureRect(_ board:CGRect,on display:CGRect) -> CGRect? {
        let visible = board.intersection(display)
        guard !visible.isNull,!visible.isEmpty,visible.width.isFinite,visible.height.isFinite,
              visible.width >= 1,visible.height >= 1 else { return nil }
        return CGRect(x:visible.minX-display.minX,y:display.maxY-visible.maxY,
                      width:visible.width,height:visible.height)
    }
    func startRecording(url: URL) async {
        guard !busy, !recording, let screen = selectedScreen, let canvas = canvas else { return }
        guard requestScreenRecordingAccess() else { return }
        editorWindow?.model.pause(); editorWindow?.window?.orderOut(nil)
        syncEditorWindowLevels(editorVisible:false)
        setBusy(true)
        recordButton?.title = "Подготовка…"
        stopItem.title = "Подготовка записи…"
        defer {
            if !recording {
                recordButton?.title = "Запись"
                stopItem.title = "Начать запись"
            }
            setBusy(false)
        }
        do {
            if selectedMic != nil, AVCaptureDevice.authorizationStatus(for:.audio) != .authorized {
                let snapshot = lowerDrawingWindows()
                NSApp.activate(ignoringOtherApps:true)
                let allowed = await AVCaptureDevice.requestAccess(for:.audio)
                restoreDrawingWindows(snapshot)
                guard allowed else {
                    throw CaptureFailure.message("Разрешите доступ к микрофону в настройках macOS.")
                }
            }
            closeSettings()
            let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly: false)
            let config = SCStreamConfiguration()
            // Board mode captures its visible screen rectangle, including
            // overlapping windows. Do not isolate the board's window ID.
            let captureScreen = isBoard ? (canvas.screen ?? screen) : screen
            guard let display = content.displays.first(where: { $0.displayID == displayID(captureScreen) }) else {
                throw CaptureFailure.message("Монитор отключён.")
            }
            let hiddenIDs = [toolbar?.windowNumber ?? -1,regionBorder?.windowNumber ?? -1,editorWindow?.window?.windowNumber ?? -1]
            let filter = SCContentFilter(display:display,excludingWindows:content.windows.filter { hiddenIDs.contains(Int($0.windowID)) })
            let crop: CGRect?
            if isBoard {
                guard canvas.isVisible,let rect = Self.boardCaptureRect(canvas.frame,on:captureScreen.frame) else {
                    throw CaptureFailure.message("Холст находится за пределами экрана.")
                }
                crop = rect
            } else { crop = region }
            let source: CGSize
            if let crop = crop {
                config.sourceRect = crop
                source = CGSize(width:crop.width*captureScreen.backingScaleFactor,height:crop.height*captureScreen.backingScaleFactor)
            } else {
                source = CGSize(width:captureScreen.frame.width*captureScreen.backingScaleFactor,height:captureScreen.frame.height*captureScreen.backingScaleFactor)
            }
            let percent = resolutionPercent
            let (w,h) = outputSize(source,percent:percent)
            let compressionMode = self.compressionMode
            let frameRate = [15,24,30,60][fps.indexOfSelectedItem]
            config.width = w; config.height = h
            config.minimumFrameInterval = CMTime(value:1,timescale:Int32(frameRate))
            config.queueDepth = 3
            let videoCodec = selectedCodec
            let videoContainer = selectedContainer
            config.pixelFormat = videoCodec.pixelFormat
            config.showsCursor = mode.indexOfSelectedItem != 0
            let deviceIndex = microphone.indexOfSelectedItem-1
            let device = microphones.indices.contains(deviceIndex) ? microphones[deviceIndex] : nil
            let r = Recorder(onFailure: { [weak self] _ in Task { @MainActor in if self?.recording == true { await self?.stopRecording() } } })
            try await r.start(filter:filter,configuration:config,bitrate:videoBitrates[bitrate.indexOfSelectedItem],fps:frameRate,container:videoContainer,codec:videoCodec,compression:compressionMode,microphone:device,gainDB:micGain.doubleValue,url:url)
            recorder = r; recording = true; started = Date(); recordingURL = url
            regionBorderView?.recording = true
            stopItem.title = "Остановить запись"; recordButton?.title = "Стоп"
            updateStatusIcon()
            updateTimer()
            timer = Timer.scheduledTimer(withTimeInterval: 1,repeats: true) { [weak self] _ in
                Task { @MainActor in self?.updateTimer() }
            }
        } catch { alert(error) }
    }
    // Miniature canvas and ink gesture, matching the Dock icon.
    // Template artwork adapts to both light and dark menu bars.
    private lazy var idleStatusImage = makeStatusImage(active: false)
    private lazy var activeStatusImage = makeStatusImage(active: true)

    private func makeStatusImage(active: Bool) -> NSImage {
        let image = NSImage(size:NSSize(width:22,height:18),flipped:false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let frame = NSBezierPath()
            frame.move(to:CGPoint(x:13.6,y:15.5))
            frame.line(to:CGPoint(x:4.5,y:15.5))
            frame.curve(to:CGPoint(x:2,y:13),controlPoint1:CGPoint(x:3.1,y:15.5),controlPoint2:CGPoint(x:2,y:14.4))
            frame.line(to:CGPoint(x:2,y:5))
            frame.curve(to:CGPoint(x:4.5,y:2.5),controlPoint1:CGPoint(x:2,y:3.6),controlPoint2:CGPoint(x:3.1,y:2.5))
            frame.line(to:CGPoint(x:17.5,y:2.5))
            frame.curve(to:CGPoint(x:20,y:5),controlPoint1:CGPoint(x:18.9,y:2.5),controlPoint2:CGPoint(x:20,y:3.6))
            frame.line(to:CGPoint(x:20,y:9.1))
            frame.lineWidth = 1.5
            frame.lineJoinStyle = .round
            frame.lineCapStyle = .round
            frame.stroke()
            let ink = NSBezierPath()
            ink.move(to:CGPoint(x:4.8,y:5.1))
            ink.curve(to:CGPoint(x:9.3,y:11.9),controlPoint1:CGPoint(x:6.5,y:8.2),controlPoint2:CGPoint(x:7.7,y:12.9))
            ink.curve(to:CGPoint(x:11.7,y:7.2),controlPoint1:CGPoint(x:10.8,y:11),controlPoint2:CGPoint(x:9.6,y:7.7))
            ink.curve(to:CGPoint(x:16.5,y:12.4),controlPoint1:CGPoint(x:13.4,y:6.8),controlPoint2:CGPoint(x:15.4,y:11.9))
            ink.curve(to:CGPoint(x:12,y:5.5),controlPoint1:CGPoint(x:15.7,y:9),controlPoint2:CGPoint(x:14.1,y:5.4))
            ink.curve(to:CGPoint(x:8.6,y:10.1),controlPoint1:CGPoint(x:9.6,y:5.6),controlPoint2:CGPoint(x:10.1,y:9.6))
            ink.curve(to:CGPoint(x:4.8,y:5.1),controlPoint1:CGPoint(x:7.7,y:10.4),controlPoint2:CGPoint(x:6.2,y:6))
            ink.close(); ink.fill()
            let dot = NSBezierPath(ovalIn:CGRect(x:16,y:12,width:4.5,height:4.5))
            if active { dot.fill() }
            else { dot.lineWidth = 1.2; dot.stroke() }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = active ? "Vihvater — запись" : "Vihvater"
        return image
    }

    private func updateStatusIcon() {
        guard let button = item?.button else { return }
        button.image = recording ? activeStatusImage : idleStatusImage
        button.imagePosition = .imageLeft
        button.toolTip = recording ? "Vihvater — запись" : "Vihvater — захват экрана"
        if !recording { button.title = "" }
    }
    func updateTimer() {
        guard let date = started else { return }
        let s = max(0,Int(Date().timeIntervalSince(date)))
        item.button?.title = String(format:"%02d:%02d:%02d",s/3600,(s/60)%60,s%60)
    }
    func stopRecording() async {
        guard let r = recorder, !busy else { return }
        setBusy(true); timer?.invalidate(); timer = nil
        recordButton?.title = "Сохранение…"
        stopItem.title = "Сохранение…"
        do {
            try await r.stop()
            if let url = recordingURL { defaults.set(url.path, forKey: "lastEditorRecording") }
        } catch { alert(error) }
        recordingURL = nil
        recorder = nil; recording = false; started = nil
        regionBorderView?.recording = false
        stopItem.title = "Начать запись"; recordButton?.title = "Запись"; updateStatusIcon()
        setBusy(false); if !isBoard { chooseTool(.cursor) }; toolbar?.orderFrontRegardless()
    }
    func alert(_ error: Error) {
        _ = presentAlert(NSAlert(error:error))
    }
    @objc func quit() {
        if editorWindow?.model.exporting == true { return }
        if busy && recording { return } // Do not interrupt video finalization.
        if let panel = savePanel { panel.cancel(nil) }
        if recording { Task { await stopRecording(); NSApp.terminate(nil) } }
        else { NSApp.terminate(nil) }
    }
    // Exercise the real toolbar control and its target/action without
    // synthesizing protected global mouse events on CI.
    static func runPenUITest() throws {
        // Recording scale migration and arbitrary percentages, including both endpoints.
        guard savedResolutionPercent(nil,legacyIndex:nil) == 100,
              [100,75,50,40,20].enumerated().allSatisfy({ savedResolutionPercent(nil,legacyIndex:$0.offset) == $0.element }),
              savedResolutionPercent(37,legacyIndex:0) == 37,
              savedResolutionPercent(0,legacyIndex:nil) == 1,
              savedResolutionPercent(101,legacyIndex:nil) == 100 else {
            throw CaptureFailure.message("Resolution regression: saved percentage or migration")
        }
        for percent in 1...100 {
            let (w,h) = outputSize(CGSize(width:1920,height:1080),percent:percent)
            guard w == (1920*percent/100)/2*2,h == (1080*percent/100)/2*2,w >= 2,h >= 2 else {
                throw CaptureFailure.message("Resolution regression: incorrect output at \(percent)%")
            }
        }
        print("Recording resolution percentage and migration tests passed.")
        guard let screen=NSScreen.main else {
            print("Pen UI test skipped: no attached screen.")
            return
        }
        let app=App()
        app.penPopover.animates=false
        app.mode.addItems(withTitles:["Холст","Область экрана","Весь монитор"])
        app.mode.selectItem(at:2)
        app.currentTool = .cursor
        app.createToolbar(screen:screen)
        defer { app.closePenSettings(); app.toolbar?.orderOut(nil) }
        guard let button=app.penButton,button.isEnabled,button.window === app.toolbar else {
            throw CaptureFailure.message("Pen UI regression: button unavailable")
        }
        app.toolbar?.contentView?.layoutSubtreeIfNeeded()
        guard button.bounds.width>0,button.bounds.height>0,button.acceptsFirstMouse(for:nil) else {
            throw CaptureFailure.message("Pen UI regression: invalid button layout")
        }
        button.performClick(nil)
        guard app.penPopover.isShown,app.penSliders.count==5,app.penPopover.contentSize.height>100 else {
            throw CaptureFailure.message("Pen UI regression: button did not open settings")
        }
        button.performClick(nil)
        guard !app.penPopover.isShown else {
            throw CaptureFailure.message("Pen UI regression: button did not close settings")
        }
        app.showPenSettings()
        guard app.penPopover.isShown else {
            throw CaptureFailure.message("Pen UI regression: direct menu action failed")
        }
        app.pressureEnabled=false
        app.syncPenSettings()
        guard app.penSliders[4].isEnabled,!app.penSliders[1].isEnabled else {
            throw CaptureFailure.message("Pen UI regression: smoothing must be independent of pressure")
        }
        print("Pen UI target/action and popover visibility tests passed.")
        // Check the actual board-mode controls, not just a Boolean model.
        app.closePenSettings()
        app.toolbar?.orderOut(nil)
        app.mode.selectItem(at:0)
        app.currentTool = .inkBrush
        app.createToolbar(screen:screen)
        guard let paper=app.paperButton,let width=app.brushWidthSlider,
              let density=app.opacitySlider,let effect=app.glowSlider,let bend=app.bendSlider,
              let pressure=app.pressureToggle,let pen=app.penButton else {
            throw CaptureFailure.message("Palette regression: missing controls")
        }
        for tool in [DrawingTool.inkBrush,.eraser,.cursor] {
            app.currentTool=tool
            app.syncToolSettingsControls()
            paper.performClick(nil)
            guard app.editingPaper,[width,density,effect,bend].allSatisfy({ !$0.isEnabled }),
                  !pressure.isEnabled,!pen.isEnabled else {
                throw CaptureFailure.message("Palette regression: drawing controls enabled during paper editing")
            }
            app.showPenSettings()
            guard !app.penPopover.isShown else {
                throw CaptureFailure.message("Palette regression: pen opened during paper editing")
            }
            paper.performClick(nil)
            let drawing=tool != .cursor
            let brush=tool == .inkBrush
            guard !app.editingPaper,width.isEnabled==drawing,density.isEnabled==drawing,
                  effect.isEnabled==drawing,bend.isEnabled==brush,pressure.isEnabled==brush,pen.isEnabled else {
                throw CaptureFailure.message("Palette regression: controls not restored for selected tool")
            }
        }
        print("Paper palette control availability tests passed.")
        let display = CGRect(x:-1920,y:100,width:1920,height:1080)
        let board = CGRect(x:-1800,y:300,width:800,height:450)
        guard App.boardCaptureRect(board,on:display) == CGRect(x:120,y:430,width:800,height:450),
              App.boardCaptureRect(CGRect(x:-2000,y:100,width:200,height:200),on:display) == CGRect(x:0,y:880,width:120,height:200),
              App.boardCaptureRect(CGRect(x:10,y:100,width:100,height:100),on:display) == nil else {
            throw CaptureFailure.message("Board capture regression: wrong display crop")
        }
        guard app.openCanvas(on:screen,rect:nil),app.canvas?.level == .normal else {
            throw CaptureFailure.message("Board window regression: must use normal level")
        }
        app.syncEditorWindowLevels(editorVisible:true); app.syncEditorWindowLevels(editorVisible:false)
        guard app.canvas?.level == .normal else { throw CaptureFailure.message("Board window regression: editor changed level") }
        app.closeCanvas()
        print("Board capture coordinates and normal window level tests passed.")
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if editorWindow?.model.exporting == true { return .terminateCancel }
        if busy && recording { return .terminateCancel }
        if let panel = savePanel { panel.cancel(nil) }
        closeSettings()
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
        if CommandLine.arguments.contains("--test-ink") {
            do { try MetalInkRenderer.runSelfTests() }
            catch { fputs(error.localizedDescription+"\n",stderr); exit(1) }
            return
        }
        let app = NSApplication.shared
        if CommandLine.arguments.contains("--test-editor") {
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                do { try await EditorRegression.run(); exit(0) }
                catch { fputs(error.localizedDescription+"\n",stderr); exit(1) }
            }
            app.run()
            return
        }
        if CommandLine.arguments.contains("--test-pen-ui") {
            app.setActivationPolicy(.accessory)
            do { try App.runPenUITest() }
            catch { fputs(error.localizedDescription+"\n",stderr); exit(1) }
            return
        }
        let delegate = App()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
