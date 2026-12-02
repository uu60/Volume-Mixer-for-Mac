import SwiftUI

struct MixerMenuView: View {
    @ObservedObject var controller: MixerController
    @State private var hoveredDeviceID: UInt32?
    @State private var hoveredProcessID: String?
    @State private var isSettingsHovered = false
    @State private var isRefreshHovered = false

    static func panelHeight(deviceCount: Int) -> CGFloat {
        423 + CGFloat(deviceCount) * 29
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            outputSection
            Divider()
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
                            .frame(maxWidth: .infinity, minHeight: 260, alignment: .center)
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
            .frame(height: 260)
            Divider()
            Button("Sound Settings…") { controller.openSoundSettings() }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(isSettingsHovered ? Color.primary.opacity(0.09) : .clear)
                )
                .padding(.horizontal, 6)
                .padding(.bottom, 5)
                .onHover { isSettingsHovered = $0 }
        }
        .frame(width: 290, height: Self.panelHeight(deviceCount: controller.devices.count))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .alert("Volume Mixer", isPresented: errorIsPresented) {
            Button("OK", role: .cancel) { controller.errorMessage = nil }
        } message: {
            Text(controller.errorMessage ?? "Unknown error")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sound").font(.headline)
            HStack(spacing: 8) {
                Button { controller.toggleSystemMute() } label: {
                    Image(systemName: controller.systemMuted ? "speaker.slash.fill" : "speaker.fill")
                        .foregroundStyle(controller.canAdjustSystemVolume ? Color.primary : Color.secondary.opacity(0.5))
                }
                .buttonStyle(.plain)
                .allowsHitTesting(controller.canAdjustSystemVolume)
                .help(controller.systemMuted ? "Unmute output" : "Mute output")
                Slider(value: systemVolumeBinding, in: 0...1) { editing in
                    if !editing { controller.playVolumeFeedback() }
                }
                    .tint(.accentColor)
                    .disabled(!controller.canAdjustSystemVolume)
                    .frame(height: 20)
                Image(systemName: "speaker.wave.3.fill")
                    .foregroundStyle(controller.canAdjustSystemVolume ? Color.primary : Color.secondary.opacity(0.5))
            }
        }
        .padding(14)
    }

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Output").font(.headline)
                .padding(.leading, 4)
            VStack(spacing: 1) {
                    ForEach(controller.devices) { device in
                        Button { controller.chooseDevice(device.id) } label: {
                            HStack(spacing: 8) {
                                Group {
                                    if let url = device.iconURL, let icon = DeviceIconCache.image(for: url) {
                                        Image(nsImage: icon)
                                            .resizable()
                                            .scaledToFit()
                                    } else {
                                        Image(systemName: device.symbolName)
                                            .resizable()
                                            .scaledToFit()
                                            .padding(3)
                                    }
                                }
                                .frame(width: 22, height: 22)
                                Text(device.name).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(device.id == controller.selectedDeviceID
                                      ? Color.accentColor.opacity(0.20)
                                      : (hoveredDeviceID == device.id ? Color.primary.opacity(0.09) : .clear))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(device.id == controller.selectedDeviceID
                                              ? Color.accentColor.opacity(0.35) : .clear, lineWidth: 1)
                        )
                        .onHover { hoveredDeviceID = $0 ? device.id : nil }
                    }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var processList: some View {
        // One ForEach over the playing-first list keeps each row's identity stable when an app
        // starts or stops playing. Two ForEach sections in a lazy stack left a stale row behind
        // (wrong value, slider bound to old data) when an app moved between them.
        let processes = controller.processes
        VStack(spacing: 2) {
            ForEach(Array(processes.enumerated()), id: \.element.id) { index, process in
                VStack(spacing: 2) {
                    if !process.isPlaying && (index == 0 || processes[index - 1].isPlaying) {
                        Text("Not playing")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 6)
                            .padding(.top, index == 0 ? 0 : 6)
                    }
                    processRow(process)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func processRow(_ process: AudioProcess) -> some View {
        HStack(spacing: 8) {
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
            .frame(width: 24, height: 24)
            .opacity(process.isPlaying ? 1 : 0.55)

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(process.name)
                        .lineLimit(1)
                        .foregroundStyle(process.isPlaying ? Color.primary : Color.secondary)
                    Spacer()
                    Text("\(Int((controller.volume(for: process) * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
                .offset(y: 2)
                Slider(value: volumeBinding(for: process), in: 0...1) { editing in
                    if !editing { controller.playVolumeFeedback(volume: controller.volume(for: process)) }
                }
                    .tint(.accentColor)
            }

            Button {
                controller.toggleMute(for: process)
            } label: {
                Image(systemName: controller.isMuted(process) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 18)
            }
            .buttonStyle(.plain)
            .help(controller.isMuted(process) ? "Unmute" : "Mute")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.primary.opacity(hoveredProcessID == process.id ? 0.09 : 0.035))
        )
        .onHover { hoveredProcessID = $0 ? process.id : nil }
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

    private var errorIsPresented: Binding<Bool> {
        Binding(
            get: { controller.errorMessage != nil },
            set: { if !$0 { controller.errorMessage = nil } }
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

/// Device icons come from image files; loading them in `body` re-decoded them on every
/// re-render (e.g. each volume change), which made them flicker. Load each file once.
@MainActor
private enum DeviceIconCache {
    private static var images: [URL: NSImage] = [:]

    static func image(for url: URL) -> NSImage? {
        if let cached = images[url] { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        images[url] = image
        return image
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
