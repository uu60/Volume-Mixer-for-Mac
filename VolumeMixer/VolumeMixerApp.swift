import AppKit
import Combine
import SwiftUI

@main
struct VolumeMixerApp: App {
    @NSApplicationDelegateAdaptor(StatusBarDelegate.self) private var statusBar

    var body: some Scene {
        Settings { EmptyView() }
    }
}

/// The status item opens a real NSMenu, with the mixer UI hosted in a menu item's view
/// (like Background Music). macOS then handles the click, the highlight capsule, placement
/// under the menu bar, the fade-out and the active appearance exactly like its own menus.
@MainActor
final class StatusBarDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller = MixerController()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let mixerItem = NSMenuItem()
    private let settingsItem = NSMenuItem()
    private let separatorItem = NSMenuItem()
    private var hostingView: MenuItemHostingView<MixerMenuView>!
    private var iconSubscription: AnyCancellable?
    private var sizeSubscription: AnyCancellable?
    private var errorSubscription: AnyCancellable?
    private var visibleRefreshTimer: Timer?
    private var refreshTick = 0
    private var displayedSymbol: String?
    private var menuGeneration = 0
    private var isMenuOpen = false
    private var pendingError: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        hostingView = MenuItemHostingView(rootView: MixerMenuView(controller: controller))
        hostingView.frame.size = hostingView.fittingSize
        mixerItem.view = hostingView
        // A view item rather than a plain one, so its hover is the same light gray as the rows
        // above instead of the accent-colored menu selection.
        let settingsView = NSHostingView(rootView: MenuActionRow(title: "Sound Settings…") { [weak self] in
            self?.menu.cancelTracking()
            self?.controller.openSoundSettings()
        })
        settingsView.frame.size = NSSize(width: MixerMenuView.menuWidth, height: settingsView.fittingSize.height)
        settingsItem.view = settingsView
        // The system Sound menu's last separator is inset only slightly; NSMenu's own is wider.
        let separatorView = NSHostingView(rootView: MenuSeparator())
        separatorView.frame.size = NSSize(width: MixerMenuView.menuWidth, height: separatorView.fittingSize.height)
        separatorItem.view = separatorView

        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        iconSubscription = controller.$systemVolume
            .combineLatest(controller.$systemMuted, controller.$selectedDeviceID, controller.$devices)
            .sink { [weak self] volume, muted, deviceID, devices in
                self?.updateStatusIcon(volume: volume, muted: muted,
                                       device: devices.first { $0.id == deviceID })
            }
        // The device list changes the view's height; the menu follows its item view's frame.
        sizeSubscription = controller.$devices
            .map(\.count)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.fitMixerView() }
        // Alerts can't be presented from inside a menu; errors wait until it has closed.
        errorSubscription = controller.$errorMessage
            .compactMap { $0 }
            .sink { [weak self] message in self?.showError(message) }
    }

    private func fitMixerView() {
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        if hostingView.frame.size != size { hostingView.frame.size = size }
    }

    private static let headphoneSymbols: Set<String> = [
        "headphones", "earbuds", "airpods", "airpodspro", "airpodsmax",
    ]

    private func updateStatusIcon(volume: Double, muted: Bool, device: AudioOutputDevice?) {
        let symbol: String
        if let deviceSymbol = device?.symbolName, Self.headphoneSymbols.contains(deviceSymbol) {
            // Headphones keep their own icon (like the system), even when muted or at 0.
            symbol = deviceSymbol
        } else if muted || volume < 0.01 {
            symbol = "speaker.slash.fill"
        } else if volume < 0.34 {
            symbol = "speaker.wave.1.fill"
        } else if volume < 0.67 {
            symbol = "speaker.wave.2.fill"
        } else {
            symbol = "speaker.wave.3.fill"
        }
        applyStatusIcon(symbol)
    }

    private func applyStatusIcon(_ symbol: String) {
        guard displayedSymbol != symbol else { return }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Volume Mixer")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        image?.isTemplate = true
        statusItem.button?.image = image
        displayedSymbol = symbol
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if NSApp.currentEvent?.type == .rightMouseDown {
            // Right-click: just the app's own commands.
            menu.addItem(withTitle: "Quit Volume Mixer", action: #selector(quitClicked), keyEquivalent: "")
                .target = self
            return
        }
        controller.refresh()
        controller.refreshBluetooth()
        fitMixerView()
        menu.addItem(mixerItem)
        menu.addItem(separatorItem)
        menu.addItem(settingsItem)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu.items.contains(mixerItem) else { return }
        isMenuOpen = true
        controller.setPanelVisible(true)
        refreshTick = 0
        visibleRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshTick += 1
                if self.refreshTick.isMultiple(of: 4) {
                    self.controller.refresh()
                    self.controller.refreshBluetooth()
                } else {
                    self.controller.refreshProcesses()
                }
            }
        }
        // Menus track events in their own run loop mode; .common includes it.
        RunLoop.main.add(timer, forMode: .common)
        visibleRefreshTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        visibleRefreshTimer?.invalidate()
        visibleRefreshTimer = nil
        controller.setPanelVisible(false)
        guard isMenuOpen else { return }
        isMenuOpen = false
        // If the menu closed mid-drag, that slider never saw its mouse-up; rebuild the controls.
        menuGeneration += 1
        hostingView.rootView = MixerMenuView(controller: controller, generation: menuGeneration)
        if let pendingError {
            self.pendingError = nil
            showError(pendingError)
        }
    }

    private func showError(_ message: String) {
        // Closing the menu for an alert could cut off a slider drag; wait until it closes.
        if isMenuOpen {
            pendingError = message
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let alert = NSAlert()
            alert.messageText = "Volume Mixer"
            alert.informativeText = message
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            self.controller.errorMessage = nil
        }
    }

    @objc private func quitClicked() {
        controller.quit()
    }
}

/// Hosts the mixer UI in the menu, and pulls the menu window up against the menu bar the way
/// the system Sound menu sits: NSMenu leaves a gap of several points below status items.
final class MenuItemHostingView<Content: View>: NSHostingView<Content> {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        attachToMenuBar()
        // The menu may still position its window after adding the view; check once more.
        DispatchQueue.main.async { [weak self] in self?.attachToMenuBar() }
    }

    private func attachToMenuBar() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        let menuBarBottom = screen.visibleFrame.maxY
        let gap = menuBarBottom - window.frame.maxY
        // Only close a small gap under the menu bar; leave menus placed elsewhere alone.
        guard gap > 0.5, gap < 20 else { return }
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: menuBarBottom))
    }
}

/// A menu command drawn like the mixer rows: a light gray rounded highlight on hover.
private struct MenuActionRow: View {
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isHovered ? Color.primary.opacity(0.07) : .clear)
        )
        .onHover { isHovered = $0 }
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .frame(width: MixerMenuView.menuWidth)
    }
}

/// A separator line inset 4pt from the menu's sides, like the system Sound menu's last one.
private struct MenuSeparator: View {
    var body: some View {
        Divider()
            .padding(.horizontal, 4)
            .padding(.vertical, 5)
            .frame(width: MixerMenuView.menuWidth)
    }
}
