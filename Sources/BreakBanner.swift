import AppKit
import SwiftUI

/// The break reminder as a banner that slides in at the top of the screen and stays until answered.
/// It looks nothing like the (red) posture warnings and never takes keyboard focus away from you.
final class BreakBannerController {
    var onStretch: (() -> Void)?
    var onSnooze: (() -> Void)?

    private var panel: NSPanel?

    var isShowing: Bool { panel != nil }

    func show(minutes: Int, tip: String, stretchMinutes: Int?) {
        hide(animated: false)
        let view = BreakBannerView(
            minutes: minutes, tip: tip, stretchMinutes: stretchMinutes,
            stretch: { [weak self] in self?.hide(); self?.onStretch?() },
            snooze: { [weak self] in self?.hide(); self?.onSnooze?() },
            dismiss: { [weak self] in self?.hide() }
        )
        let host = FirstClickHostingView(rootView: view)
        let size = host.fittingSize

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false // drawn by the view
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        // Top centre of the screen the mouse is on, just below the menu bar.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let target = NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 6,
                            width: size.width, height: size.height)
        panel.setFrame(target.offsetBy(dx: 0, dy: 40), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }
        self.panel = panel
    }

    func hide(animated: Bool = true) {
        guard let panel else { return }
        self.panel = nil
        guard animated else { panel.orderOut(nil); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            panel.animator().alphaValue = 0
        }, completionHandler: { panel.orderOut(nil) })
    }
}

/// The panel never becomes active, so buttons must react to the very first click.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct BreakBannerView: View {
    let minutes: Int
    let tip: String
    let stretchMinutes: Int?
    let stretch: () -> Void
    let snooze: () -> Void
    let dismiss: () -> Void

    @State private var pulse = false

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ZStack {
                Circle().fill(.white.opacity(0.18))
                Circle().stroke(.white.opacity(0.5), lineWidth: 2)
                    .scaleEffect(pulse ? 1.25 : 1)
                    .opacity(pulse ? 0 : 1)
                Image(systemName: "figure.walk")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 60, height: 60)
            .onAppear {
                withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { pulse = true }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Time for a break").font(.title3.weight(.bold))
                    Spacer()
                    Button(action: dismiss) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                            .padding(5)
                            .background(Circle().fill(.white.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss (reminds you again in 15 min)")
                }
                Text("You've been sitting for \(minutes) min.").font(.callout.weight(.medium))
                Text(tip).font(.callout).opacity(0.85).fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    if let stretchMinutes {
                        BannerButton(title: "Start stretches · \(stretchMinutes) min", icon: "figure.cooldown",
                                     prominent: true, action: stretch)
                    } else {
                        BannerButton(title: "OK, taking one", icon: "checkmark", prominent: true, action: dismiss)
                    }
                    BannerButton(title: "In 10 min", icon: "clock", prominent: false, action: snooze)
                }
                .padding(.top, 6)
            }
        }
        .foregroundStyle(.white)
        .padding(18)
        .frame(width: 440)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.05, green: 0.62, blue: 0.52),
                                              Color(red: 0.10, green: 0.40, blue: 0.75)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.25), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        .padding(24) // room for the shadow
    }
}

private struct BannerButton: View {
    let title: String
    let icon: String
    let prominent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .foregroundStyle(prominent ? Color(red: 0.05, green: 0.40, blue: 0.45) : .white)
                .background(Capsule().fill(prominent ? Color.white : Color.white.opacity(0.18)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
