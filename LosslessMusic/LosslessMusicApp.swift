import AppKit
import QuartzCore

@main
@MainActor
struct LosslessMusicApp {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        // NSApplication.delegate is weak; keep it alive for the entire event loop.
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller = MusicController()
    private var statusItem: NSStatusItem?
    private let errorDot = StatusDotView()
    private var menuInfoView: MenuInfoView?
    private var statusMenu: NSMenu?
    private var restartItem: NSMenuItem?
    private var isMenuOpen = false
    private let devicesMenu = NSMenu(title: String(localized: "Output Devices"))
    private var lastDevices: [AudioOutputDevice]?
    private var lastDevicesError: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "waveform.path", accessibilityDescription: "Lossless Music")
        image?.isTemplate = true
        if let button = item.button {
            button.image = image
            button.target = self
            button.action = #selector(toggleMenu(_:))
            // Act on mouse down so a closing click's mouse up cannot reopen the menu.
            button.sendAction(on: .leftMouseDown)

            // Overlay the status dot as a subview so the template icon keeps native Light/Dark tinting.
            errorDot.translatesAutoresizingMaskIntoConstraints = false
            errorDot.isHidden = true
            button.addSubview(errorDot)
            NSLayoutConstraint.activate([
                errorDot.widthAnchor.constraint(equalToConstant: 6),
                errorDot.heightAnchor.constraint(equalToConstant: 6),
                errorDot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -3),
                errorDot.topAnchor.constraint(equalTo: button.topAnchor, constant: 3),
            ])
        }

        let menu = NSMenu()
        menu.delegate = self
        let header = NSMenuItem()
        let view = MenuInfoView()
        menuInfoView = view
        header.view = view
        menu.addItem(header)
        menu.addItem(.separator())

        let restart = NSMenuItem(title: String(localized: "Restart Log Monitor"),
                                 action: #selector(restartLogMonitor(_:)),
                                 keyEquivalent: "")
        restart.target = self
        restart.isHidden = true
        restartItem = restart
        menu.addItem(restart)

        let devices = NSMenuItem(title: String(localized: "Output Devices"), action: nil, keyEquivalent: "")
        devicesMenu.delegate = self
        devicesMenu.autoenablesItems = false
        devices.submenu = devicesMenu
        menu.addItem(devices)

        let quit = NSMenuItem(title: String(localized: "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        statusMenu = menu
        statusItem = item

        controller.onStateChanged = { [weak self] in
            self?.syncUI()
        }
        controller.onManualRestartFailed = { [weak self] reason in
            self?.showRestartFailedAlert(reason: reason)
        }
        controller.start()
        syncUI()
        updateDevicesMenuIfNeeded()
    }

    @objc private func toggleMenu(_ button: NSStatusBarButton) {
        guard let menu = statusMenu else { return }
        MusicDiagnostics.log("MENU_CLICK", "open=\(isMenuOpen)")
        if isMenuOpen {
            menu.cancelTracking()
            return
        }

        isMenuOpen = true
        button.highlight(true)
        defer {
            isMenuOpen = false
            button.highlight(false)
            MusicDiagnostics.log("MENU_TRACKING_END", "Menu state reset")
        }
        let location = NSPoint(x: button.bounds.minX,
                               y: button.isFlipped ? button.bounds.maxY : button.bounds.minY)
        menu.popUp(positioning: nil, at: location, in: button)
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        isMenuOpen = false
        statusItem?.button?.highlight(false)
        MusicDiagnostics.log("MENU_CLOSE", "Menu closed")
    }

    /// Keeps the status indicator current at all times and live-updates the menu while open.
    private func syncUI() {
        let failed = controller.monitorFailed
        errorDot.isHidden = !failed
        restartItem?.isHidden = !failed
        guard isMenuOpen else { return }
        menuInfoView?.update(controller.playback,
                             deviceName: controller.outputDeviceName,
                             message: controller.displayMessage)
        updateDevicesMenuIfNeeded()
    }

    /// Rebuilds the Output Devices submenu only when the device list or error actually changed.
    private func updateDevicesMenuIfNeeded() {
        let devices = controller.outputDevices
        let error = controller.outputDevicesError
        guard devices != lastDevices || error != lastDevicesError else { return }
        lastDevices = devices
        lastDevicesError = error

        devicesMenu.removeAllItems()
        if devices.isEmpty {
            let item = NSMenuItem(title: error ?? String(localized: "No non-Bluetooth output devices available"),
                                  action: nil,
                                  keyEquivalent: "")
            item.isEnabled = false
            devicesMenu.addItem(item)
            return
        }
        for device in devices {
            let item = NSMenuItem(title: device.name, action: #selector(selectOutputDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device
            item.state = device.isCurrent ? .on : .off
            devicesMenu.addItem(item)
        }
    }

    @objc private func selectOutputDevice(_ sender: NSMenuItem) {
        guard let device = sender.representedObject as? AudioOutputDevice else { return }
        controller.selectOutputDevice(device)
    }

    @objc private func restartLogMonitor(_ sender: NSMenuItem) {
        controller.restartLogMonitorManually()
    }

    private func showRestartFailedAlert(reason: String) {
        // Dismiss any active menu tracking and bring this accessory app forward before running a modal alert.
        statusMenu?.cancelTracking()
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Failed to restart log monitor")
        alert.informativeText = String(localized: "LosslessMusic could not restart Apple Music log monitoring (\(reason)). Please check Apple Music or relaunch LosslessMusic.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === devicesMenu {
            updateDevicesMenuIfNeeded()
            return
        }
        MusicDiagnostics.log("MENU_OPEN", "Refreshing menu snapshot")
        restartItem?.isHidden = !controller.monitorFailed
        menuInfoView?.update(controller.playback,
                             deviceName: controller.outputDeviceName,
                             message: controller.displayMessage)
        updateDevicesMenuIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }
}

/// Small red badge whose layer color updates automatically with system appearance changes.
private final class StatusDotView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("StatusDotView is created programmatically") }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.systemRed.cgColor
        layer?.cornerRadius = bounds.height / 2
    }
}
