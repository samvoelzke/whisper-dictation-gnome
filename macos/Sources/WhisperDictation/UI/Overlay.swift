import AppKit
import SwiftUI

/// Floating, non-activating glass pill at the bottom of the screen – never steals focus from the
/// app you are dictating into.
final class OverlayPanel: NSPanel {
    private let controller: DictationController

    init(controller: DictationController) {
        self.controller = controller
        super.init(contentRect: NSRect(x: 0, y: 0, width: 560, height: 120),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: OverlayView().environment(controller))
        host.sizingOptions = []
        contentView = host
        alphaValue = 0
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Results ("Eingefügt", warnings) sit at the top, right under the menu bar, so they never cover
    /// the text field you are typing into. Recording and transcribing stay at the bottom.
    static func isNotice(_ controller: DictationController) -> Bool {
        controller.phase != .recording && !controller.phase.isBusy
    }

    func show() {
        guard controller.config.showOverlay else { return }
        let atTop = Self.isNotice(controller)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let origin = NSPoint(x: visible.midX - frame.width / 2,
                                 y: atTop ? visible.maxY - frame.height - 6 : visible.minY + 18)
            if origin != frame.origin {
                if isVisible { alphaValue = 0 }   // jump without sliding across the screen
                setFrameOrigin(origin)
            }
        }
        // A notice never needs clicks – let them pass through to whatever is underneath.
        ignoresMouseEvents = atTop
        if !isVisible { orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            animator().alphaValue = 1
        }
    }

    func hide() {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.alphaValue == 0 else { return }
                self.orderOut(nil)
            }
        })
    }
}

struct OverlayView: View {
    @Environment(DictationController.self) private var controller

    var body: some View {
        let atTop = OverlayPanel.isNotice(controller)
        VStack {
            if !atTop { Spacer(minLength: 0) }
            content
                .padding(.horizontal, 18).padding(.vertical, 12)
                .frame(minHeight: 54)
                .glassEffect(.regular.tint(tint), in: .capsule)
                .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
                .animation(.spring(response: 0.38, dampingFraction: 0.82), value: stateKey)
            if atTop { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: atTop ? .top : .bottom)
        .padding(.bottom, atTop ? 0 : 10)
        .padding(.top, atTop ? 6 : 0)
    }

    private var stateKey: String {
        switch controller.phase {
        case .recording: "rec"
        case .transcribing: "tr"
        case .refining: "ref"
        default: controller.flash.map { "f-\($0.title)" } ?? "idle"
        }
    }

    private var tint: Color? {
        switch controller.phase {
        case .recording: controller.isCommandRecording ? .purple.opacity(0.18) : .red.opacity(0.18)
        case .refining: .purple.opacity(0.18)
        default:
            switch controller.flash?.kind {
            case .success: .green.opacity(0.14)
            case .warning: .orange.opacity(0.18)
            default: nil
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch controller.phase {
        case .recording:
            HStack(spacing: 14) {
                PulsingDot(color: controller.isCommandRecording ? .purple : .red)
                if controller.isCommandRecording {
                    Text("Befehl sprechen …").font(.system(size: 13, weight: .semibold))
                }
                AudioVisualizer(levels: Array(controller.levels.suffix(40)), style: controller.config.visualizer == .off ? .waves : controller.config.visualizer,
                                color: .primary)
                    .frame(width: controller.isCommandRecording ? 120 : 180, height: 28)
                ElapsedText(start: controller.recordingStartedAt).foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
                Button { controller.stopRecording() } label: {
                    Image(systemName: "stop.fill").font(.system(size: 12, weight: .bold)).frame(width: 28, height: 28)
                }
                .buttonStyle(.glassProminent).tint(Theme.recordRed).buttonBorderShape(.circle)
                .help("Aufnahme beenden")
            }
        case .transcribing:
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Transkribiere …").font(.system(size: 14, weight: .semibold))
                Text(WhisperModel.named(controller.config.model).name).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        case .refining:
            HStack(spacing: 12) {
                Image(systemName: "sparkles").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.ai)
                    .symbolEffect(.variableColor.iterative, options: .repeating)
                Text("KI verfeinert …").font(.system(size: 14, weight: .semibold))
                Text(LLMClient.current.displayName).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        default:
            if let flash = controller.flash {
                HStack(spacing: 12) {
                    Image(systemName: flash.kind.symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(flash.kind.color)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(flash.title).font(.system(size: 13, weight: .semibold))
                        if !flash.detail.isEmpty {
                            Text(flash.detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: 380, alignment: .leading)
                }
            }
        }
    }
}
