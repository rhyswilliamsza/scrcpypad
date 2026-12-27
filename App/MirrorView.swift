import MediaKit
import ScrcpyProtocol
import SwiftUI

struct MirrorView: View {
    let mirror: Mirror
    let isReconnecting: Bool
    let onRefit: (DisplaySize) -> Void
    let onClose: () -> Void
    /// The settings at the start of the mirror.
    @State private var settings = MirrorSettings.load()
    @State private var fittingSize: DisplaySize?
    @State private var showsToolbar = true
    @State private var showsStats = false
    @State private var showsKeyboard = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // Stays away from the keyboard and the Home bar. A touch near the Home bar shows it
            // again.
            VideoInputView(mirror: mirror, showsKeyboard: $showsKeyboard)
                .ignoresSafeArea(.container, edges: settings.leavesRoomForHomeBar ? [.top, .horizontal] : .all)
            status
        }
        .overlay(alignment: .top) { toolbar.padding(.top, 8) }
        .overlay(alignment: .bottomLeading) { if showsStats { stats.padding() } }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // Android gets the first swipe from an edge.
        .defersSystemGestures(on: settings.leavesRoomForHomeBar ? [.top, .horizontal] : .all)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in fittingSize = DisplaySize.fitting(settings) }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    @ViewBuilder private var status: some View {
        if isReconnecting {
            waiting("Reconnecting…")
        } else {
            switch mirror.phase {
            case .creatingDisplay: waiting("Starting display…")
            case .starting: waiting("Starting scrcpy…")
            case .running where mirror.video.packets == 0: waiting("Waiting for picture…", tip: "Unlock the phone to see the picture.")
            case .running: EmptyView()
            case .ended(let reason):
                ContentUnavailableView {
                    Label("Mirroring Ended", systemImage: "rectangle.on.rectangle.slash")
                } description: {
                    if let reason { Text(reason) }
                } actions: {
                    Button("Close", action: onClose).buttonStyle(.borderedProminent)
                }
                .background(.black)
            }
        }
    }

    private func waiting(_ text: String, tip: String? = nil) -> some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text(text)
            if let tip { Label(tip, systemImage: "lock.open").font(.headline) }
        }
        .padding(24)
        .background(.black.opacity(0.7), in: .rect(cornerRadius: 16))
    }

    private var toolbar: some View {
        Group {
            if showsToolbar {
                HStack(spacing: 4) {
                    button("Stop Mirroring", "xmark", action: onClose)
                    if let input = mirror.input {
                        Divider().frame(height: 24)
                        button("Back", "chevron.backward", action: input.back)
                        button("Home", "circle", action: input.home)
                        button("Recent Apps", "square.on.square", action: input.appSwitch)
                        button("Keyboard", showsKeyboard ? "keyboard.chevron.compact.down" : "keyboard") { showsKeyboard.toggle() }
                        Divider().frame(height: 24)
                    }
                    if let fittingSize, fittingSize != mirror.displaySize {
                        button("Fit to Screen", "arrow.up.left.and.arrow.down.right") { onRefit(fittingSize) }
                    }
                    button("Statistics", "chart.bar") { showsStats.toggle() }
                    button("Hide Toolbar", "chevron.up") { withAnimation { showsToolbar = false } }
                }
                .padding(4)
                .background(.regularMaterial, in: .capsule)
            } else {
                Button { withAnimation { showsToolbar = true } } label: {
                    Capsule().fill(.white.opacity(0.5)).frame(width: 48, height: 5)
                        .shadow(radius: 1)
                        .frame(width: 88, height: 28)
                        .contentShape(.rect)
                }
                .accessibilityLabel("Show Toolbar")
            }
        }
        .buttonStyle(.plain)
    }

    private func button(_ title: String, _ image: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: image).labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(.rect)
        }
    }

    private var stats: some View {
        VStack(alignment: .leading) {
            Text(mirror.deviceName).bold()
            Text("\(mirror.video.width) × \(mirror.video.height) \(mirror.video.codec)")
            Text("\(mirror.framesPerSecond) fps, \(String(format: "%.1f", mirror.megabitsPerSecond)) Mbps")
            Text("Audio: \(mirror.audio.codec), \(mirror.audio.packets) packets")
        }
        .font(.caption.monospacedDigit())
        .padding(8)
        .background(.black.opacity(0.6), in: .rect(cornerRadius: 8))
        .allowsHitTesting(false)
    }
}

extension DisplaySize {
    @MainActor static func fitting(_ settings: MirrorSettings) -> DisplaySize? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
            let window = scene.keyWindow ?? scene.windows.first
        else { return nil }
        // `nativeBounds` is in physical pixels. "More Space" changes `bounds`.
        let (native, screen) = (scene.screen.nativeBounds, scene.screen.bounds)
        let pixelsPerPoint = max(native.width, native.height) / max(screen.width, screen.height)
        func pixels(_ points: CGFloat) -> Int { Int((points * pixelsPerPoint).rounded()) }
        return DisplaySize(
            screenWidth: pixels(window.bounds.width), height: pixels(window.bounds.height), points: window.bounds.width,
            reserved: settings.leavesRoomForHomeBar ? pixels(window.safeAreaInsets.bottom) : 0,
            longestSide: settings.longestSide)
    }
}
