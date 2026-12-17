import AppKit
import SwiftUI

@MainActor
@Observable
final class HUDViewModel {
    var state: FlowState = .idle
    var triggerSymbol: String = "Right ⌘"
    var audioLevel: Float = 0
    var isVisible: Bool = false
}

private struct VoiceBarsView: View {
    let level: Float
    private let weights: [CGFloat] = [0.45, 0.85, 1.0, 0.78, 0.5]

    var body: some View {
        HStack(spacing: 2.2) {
            ForEach(0..<weights.count, id: \.self) { idx in
                let dynamic = CGFloat(max(0.16, min(1.0, level))) * weights[idx]
                Capsule(style: .continuous)
                    .fill(Color(red: 0.22, green: 0.88, blue: 0.62))
                    .frame(width: 2.5, height: max(4, 14 * dynamic))
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
        .frame(width: 22, height: 15)
    }
}

private struct FloatingHUDContentView: View {
    var model: HUDViewModel

    var body: some View {
        if model.isVisible, model.state != .idle {
            HStack(spacing: hasLabelText ? 9 : 0) {
                leadingIndicator
                if hasLabelText {
                    labelText
                }
            }
            .padding(.horizontal, hasLabelText ? 14 : 15)
            .padding(.vertical, 9)
            .background {
                Capsule(style: .continuous)
                    .fill(.regularMaterial)
                    .overlay {
                        Capsule(style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 0.8)
                    }
            }
            .preferredColorScheme(.dark)
            .shadow(color: Color.black.opacity(0.30), radius: 14, x: 0, y: 5)
            .fixedSize()
            .padding(12)
        }
    }

    private var hasLabelText: Bool {
        switch model.state {
        case .recording, .idle: false
        case .loadingModel, .transcribing, .notice, .error: true
        }
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        switch model.state {
        case .recording:
            VoiceBarsView(level: model.audioLevel)
        case .loadingModel, .transcribing:
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.8)
                .frame(width: 14, height: 14)
        case .notice:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(red: 0.22, green: 0.88, blue: 0.62))
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.28))
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private var labelText: some View {
        switch model.state {
        case .loadingModel:
            Text("Loading persian-v3-turbo…")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.90))
        case .recording:
            EmptyView()
        case .transcribing:
            Text("Transcribing…")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.90))
        case .notice(let message):
            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
                .frame(maxWidth: 340, alignment: .leading)
        case .error(let message):
            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
                .frame(maxWidth: 340, alignment: .leading)
        case .idle:
            EmptyView()
        }
    }

    private var borderColor: Color {
        switch model.state {
        case .recording, .notice:
            Color(red: 0.22, green: 0.88, blue: 0.62).opacity(0.45)
        case .loadingModel, .transcribing:
            Color.white.opacity(0.20)
        case .error:
            Color(red: 1.0, green: 0.72, blue: 0.28).opacity(0.45)
        case .idle:
            Color.clear
        }
    }
}

@MainActor
final class FloatingHUD {
    private let model = HUDViewModel()
    private var panel: NSPanel?
    private var hostingView: NSHostingView<FloatingHUDContentView>?
    private var hideGeneration = 0

    func updateAudioLevel(_ level: Float) {
        model.audioLevel = level
    }

    func update(state: FlowState, triggerSymbol: String, enabled: Bool) {
        model.triggerSymbol = triggerSymbol

        guard enabled, state != .idle else {
            hide()
            return
        }

        hideGeneration += 1
        model.state = state
        model.isVisible = true

        ensurePanel()
        positionPanel()

        guard let panel else { return }
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
                panel.animator().alphaValue = 1
            }
        } else {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }

        Task { @MainActor [weak self] in
            self?.positionPanel()
        }
    }

    func hide() {
        guard let panel else {
            model.isVisible = false
            return
        }
        hideGeneration += 1
        let gen = hideGeneration

        let duration: TimeInterval = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.hideGeneration == gen else { return }
                self.model.isVisible = false
                self.panel?.orderOut(nil)
            }
        })
    }

    private func ensurePanel() {
        if panel != nil { return }

        let hosting = NSHostingView(rootView: FloatingHUDContentView(model: model))
        hosting.sizingOptions = .intrinsicContentSize

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 230, height: 54),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.contentView = hosting

        self.panel = p
        self.hostingView = hosting
    }

    private func positionPanel() {
        guard let panel, let hostingView else { return }
        hostingView.invalidateIntrinsicContentSize()
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        guard size.width > 0, size.height > 0 else { return }

        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.main
            ?? NSScreen.screens.first { NSMouseInRect(mouseLoc, $0.frame, false) }
            ?? NSScreen.screens.first

        guard let visible = screen?.visibleFrame else { return }
        let x = visible.midX - (size.width / 2)
        let y = visible.minY + 34
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }
}
