import SwiftUI

struct MixerMenuView: View {
    @ObservedObject var controller: MixerController
    /// Bumped each time the menu closes, so every control is rebuilt fresh. A slider whose
    /// drag was cut off by the menu closing never gets its mouse-up and would stay stuck.
    var generation = 0
    @State private var hoveredDeviceID: UInt32?
    @State private var hoveredProcessID: String?
    @State private var isRefreshHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().padding(.horizontal, 14) // Inset to the content, like the system menu.
            outputSection
            Divider().padding(.horizontal, 14) // Inset to the content, like the system menu.
            HStack {
                Text("Apps").font(.headline)
                Spacer()
                Button { controller.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 23, height: 23)
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(RefreshButtonStyle(isHovered: isRefreshHovered))
                .onHover { isRefreshHovered = $0 }
                .help("Refresh apps")
            }
            .padding(.horizontal, 14)
            .padding(.top, 7)
            ScrollView {
                Group {
                    if controller.processes.isEmpty {
                        Text("No apps are using audio")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                    } else {
                        processList
                    }
                }
                // Inside the scroll content so it can reach the NSScrollView: float the scroller
                // over the rows instead of reserving a column, even with scroll bars set to "Always".
                .background(OverlayScrollerStyle())
            }
            // SwiftUI reserves the scroller's width whenever indicators may show (even `.hidden`
            // when scroll bars are set to "Always"). `.never` gives rows the full width, and
            // OverlayScrollerStyle adds back an overlay scroller that shows only while scrolling.
            .scrollIndicators(.never)
            .frame(height: appListHeight)
        }
        // Hosted in a menu item: the menu sizes itself to this view's fitting size.
        .frame(width: Self.menuWidth)
        .padding(.bottom, 4)
        // Menu windows never become key, so controls would draw inactive (gray sliders).
        .environment(\.controlActiveState, .key)
        .id(generation)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sound").font(.headline)
            HStack(spacing: 8) {
                // Like the system Sound menu: the end icons step the volume down / up.
                Button { stepSystemVolume(by: -1) } label: {
                    Image(systemName: "speaker.fill")
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VolumeStepButtonStyle())
                .disabled(!controller.canAdjustSystemVolume)
                .help("Turn volume down")
                Slider(value: systemVolumeBinding, in: 0...1) { editing in
                    if !editing { controller.playVolumeFeedback() }
                }
                    .tint(.accentColor)
                    .disabled(!controller.canAdjustSystemVolume)
                    .frame(height: 20)
                Button { stepSystemVolume(by: 1) } label: {
                    Image(systemName: "speaker.wave.3.fill")
                        .frame(width: 24, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VolumeStepButtonStyle())
                .disabled(!controller.canAdjustSystemVolume)
                .help("Turn volume up")
            }
        }
        // Close to the system Sound menu; the menu itself already insets its content by 5pt.
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 9)
    }

    /// One step of the volume keys: 1/16 of the range, snapped to the step grid.
    private func stepSystemVolume(by steps: Double) {
        let stepped = ((controller.systemVolume * 16).rounded() + steps) / 16
        controller.setSystemVolume(min(max(stepped, 0), 1))
        controller.playVolumeFeedback()
    }

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Output").font(.headline)
                .padding(.leading, 4)
            // 32pt pitch, like the system Sound menu.
            VStack(spacing: 0) {
                ForEach(controller.devices) { device in
                    deviceRow(device)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func deviceRow(_ device: AudioOutputDevice) -> some View {
        let isSelected = device.id == controller.selectedDeviceID
        return Button { controller.chooseDevice(device.id) } label: {
            HStack(spacing: 9) {
                // Control Center style: the selected device gets a filled disc
                // (white with an accent symbol in Dark Mode, accent with a white
                // symbol in Light Mode); the others a translucent gray disc.
                let dark = colorScheme == .dark
                Image(systemName: device.symbolName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? (dark ? Color.accentColor : Color.white) : Color.primary)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle().fill(isSelected ? (dark ? Color.white : Color.accentColor)
                                                 : Color.primary.opacity(0.1))
                    )
                Text(device.name).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 6)
                if let battery = controller.bluetoothBattery[device.id] {
                    BatteryLabel(percent: battery)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(hoveredDeviceID == device.id ? Color.primary.opacity(0.07) : .clear)
        )
        .onHover { hoveredDeviceID = $0 ? device.id : nil }
    }

    private var processList: some View {
        // A single ForEach keyed by process ID keeps each cell's identity (and slider binding)
        // stable when an app starts or stops playing; separate sections left stale rows before.
        // Playing apps come first; idle ones are dimmed instead of getting their own header.
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                  spacing: 2) {
            ForEach(controller.processes) { process in
                processRow(process)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    /// One cell of the two-column grid: a 28pt icon, the app's name over a short slider, no card,
    /// a light highlight on hover. Apps that are playing get an animated waveform badge.
    private func processRow(_ process: AudioProcess) -> some View {
        HStack(spacing: 6) {
            Group {
                if let icon = process.icon {
                    Image(nsImage: icon)
                        .resizable()
                } else {
                    Image(systemName: "app.fill")
                        .resizable()
                        .foregroundStyle(.secondary)
                }
            }
            .scaledToFit()
            .frame(width: 28, height: 28)
            // Mark apps that are playing rather than dimming idle ones (dimming reads as disabled).
            .overlay(alignment: .bottomTrailing) {
                if process.isPlaying { PlayingBadge().offset(x: 3, y: 3) }
            }

            // Name on top, slider below.
            VStack(alignment: .leading, spacing: 0) {
                // Names too long for the column end in "…"; the full name shows on hover.
                Text(process.name)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.primary)
                    .padding(.leading, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // No feedback sound for per-app volume; full accent color even when idle, so the
                // slider never looks disabled.
                Slider(value: volumeBinding(for: process), in: 0...1)
                    .tint(.accentColor)
                    .controlSize(.small)
            }
        }
        .frame(height: Self.appCellContentHeight)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(hoveredProcessID == process.id ? Color.primary.opacity(0.07) : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        // Full name for ones too long for the cell.
        .help(process.name)
        .onHover { hoveredProcessID = $0 ? process.id : nil }
    }

    /// About the width of the system Sound menu.
    static let menuWidth: CGFloat = 310

    /// Name line plus small slider; cells add 2pt above and below.
    private static let appCellContentHeight: CGFloat = 33

    /// Fits the list to all its rows (two apps per row, 2pt apart), so the menu grows with
    /// the apps. It scrolls only if the menu would otherwise run off the bottom of the screen.
    private var appListHeight: CGFloat {
        let processes = controller.processes
        guard !processes.isEmpty else { return 60 }
        let rows = CGFloat((processes.count + 1) / 2)
        let cell = Self.appCellContentHeight + 4
        let fitted = rows * cell + (rows - 1) * 2 + 10
        // Room left on screen after the Sound, Output and Settings parts.
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
        let otherParts = 190 + CGFloat(controller.devices.count) * 32
        return min(fitted, max(screenHeight - otherParts - 20, 120))
    }

    private var systemVolumeBinding: Binding<Double> {
        Binding(
            get: { controller.systemVolume },
            set: { controller.setSystemVolume($0) }
        )
    }

    private func volumeBinding(for process: AudioProcess) -> Binding<Double> {
        Binding(
            get: { controller.volume(for: process) },
            set: { controller.setVolume($0, for: process) }
        )
    }

}

private struct RefreshButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(configuration.isPressed ? Color.primary : Color.secondary)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(configuration.isPressed ? Color.primary.opacity(0.18)
                          : (isHovered ? Color.primary.opacity(0.10) : .clear))
            )
    }
}

/// Gives the enclosing NSScrollView an overlay scroller, which draws on top of the content and
/// only appears while scrolling. Used with `.scrollIndicators(.never)` so the list keeps its
/// full width.
private struct OverlayScrollerStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> OverlayScrollerView { OverlayScrollerView() }
    func updateNSView(_ view: OverlayScrollerView, context: Context) { view.apply() }

    final class OverlayScrollerView: NSView {
        private var observer: NSObjectProtocol?

        override func layout() {
            super.layout()
            apply()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            DispatchQueue.main.async { [weak self] in self?.apply() }
            if observer == nil {
                // AppKit resets the style when the system preference changes; set it again.
                observer = NotificationCenter.default.addObserver(
                    forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                    object: nil, queue: .main
                ) { [weak self] _ in
                    DispatchQueue.main.async { self?.apply() }
                }
            }
        }

        func apply() {
            guard let scrollView = enclosingScrollView ?? findScrollView() else { return }
            if scrollView.scrollerStyle != .overlay { scrollView.scrollerStyle = .overlay }
            if !scrollView.hasVerticalScroller { scrollView.hasVerticalScroller = true }
            scrollView.autohidesScrollers = true
        }

        /// The background view may sit beside, not inside, SwiftUI's scroll view; look upward.
        private func findScrollView() -> NSScrollView? {
            var view: NSView? = superview
            while let current = view {
                if let scrollView = current as? NSScrollView { return scrollView }
                if let scrollView = current.subviews.lazy.compactMap({ $0 as? NSScrollView }).first {
                    return scrollView
                }
                view = current.superview
            }
            return nil
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

/// The system Sound menu's end icons: gray at rest, full black (white in Dark Mode) while
/// pressed, faded when the device's volume can't be changed.
private struct VolumeStepButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(!isEnabled ? AnyShapeStyle(Color.secondary.opacity(0.5))
                             : configuration.isPressed ? AnyShapeStyle(Color.primary)
                             : AnyShapeStyle(Color.secondary))
    }
}

/// A small accent disc with an animated waveform, shown on the icon of an app that is playing.
private struct PlayingBadge: View {
    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: 8, weight: .heavy))
            .foregroundStyle(.white)
            .symbolEffect(.variableColor.iterative, options: .repeating)
            .frame(width: 15, height: 15)
            .background(Circle().fill(Color.accentColor))
            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
    }
}

/// "69%" and a battery glyph, as at the end of the system Sound menu's headphone row.
private struct BatteryLabel: View {
    let percent: Int

    var body: some View {
        HStack(spacing: 4) {
            Text("\(percent)%")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(percent <= 20 ? Color.red : Color.secondary)
        }
    }

    private var symbol: String {
        switch percent {
        case ..<13: "battery.0percent"
        case ..<38: "battery.25percent"
        case ..<63: "battery.50percent"
        case ..<88: "battery.75percent"
        default: "battery.100percent"
        }
    }
}
