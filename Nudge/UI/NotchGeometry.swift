import AppKit
import CoreGraphics

enum DisplayKind: Equatable {
    case notch
    case standard
}

struct NotchGeometry: Equatable {
    let kind: DisplayKind
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let compactWidth: CGFloat
    let anchorX: CGFloat
    let screenFrame: CGRect
    let visibleFrame: CGRect

    @MainActor
    init(screen: NSScreen) {
        self.init(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryLeft: screen.auxiliaryTopLeftArea ?? .zero,
            auxiliaryRight: screen.auxiliaryTopRightArea ?? .zero
        )
    }

    init(screenFrame: CGRect, visibleFrame: CGRect, safeAreaTop: CGFloat,
         auxiliaryLeft left: CGRect, auxiliaryRight right: CGRect) {
        self.screenFrame = screenFrame
        self.visibleFrame = visibleFrame
        let hasTopCutout = !left.isEmpty && !right.isEmpty
            && abs(left.maxY - screenFrame.maxY) < 3
            && abs(right.maxY - screenFrame.maxY) < 3
            && right.minX > left.maxX
        if hasTopCutout {
            kind = .notch
            notchWidth = right.minX - left.maxX
            notchHeight = max(safeAreaTop, max(left.height, right.height))
            compactWidth = notchWidth + 84
            anchorX = (left.maxX + right.minX) / 2
        } else {
            kind = .standard
            notchWidth = 0
            notchHeight = 0
            compactWidth = 200
            anchorX = screenFrame.midX
        }
    }

    func size(for mode: NotchPresentation, phase: SessionPhase = .thinking,
              activeSessionCount: Int = 1, attentionHeight: CGFloat? = nil) -> CGSize {
        let desired = Self.preferredSize(kind: kind, compactWidth: compactWidth, notchHeight: notchHeight,
                                         mode: mode, phase: phase, activeSessionCount: activeSessionCount,
                                         attentionHeight: attentionHeight)
        return CGSize(width: min(desired.width, availableWidth),
                      height: min(desired.height, max(0, screenFrame.height - 32)))
    }

    var availableWidth: CGFloat {
        max(0, 2 * min(anchorX - screenFrame.minX, screenFrame.maxX - anchorX) - 24)
    }

    static func preferredSize(kind: DisplayKind, compactWidth: CGFloat, notchHeight: CGFloat,
                              mode: NotchPresentation, phase: SessionPhase,
                              activeSessionCount: Int = 1, attentionHeight: CGFloat? = nil) -> CGSize {
        let bandHeight = notchHeight + 2
        let expandedHeight: CGFloat = 160 + (activeSessionCount > 1 ? 10 : 0)
        let attentionHeight = attentionHeight ?? (phase == .waitingInput ? 192 : 224)
        let desired: CGSize
        switch (kind, mode) {
        case (.notch, .collapsed): desired = CGSize(width: compactWidth, height: bandHeight)
        case (.notch, .expanded): desired = CGSize(width: max(compactWidth, 480), height: notchHeight + expandedHeight)
        case (.notch, .attention):
            desired = CGSize(width: max(compactWidth, phase == .waitingInput ? 340 : 380),
                             height: notchHeight + attentionHeight)
        case (.notch, .confirmation): desired = CGSize(width: max(compactWidth, 260), height: notchHeight + 46)
        case (.standard, .collapsed): desired = CGSize(width: compactWidth, height: 38)
        case (.standard, .expanded): desired = CGSize(width: 480, height: expandedHeight)
        case (.standard, .attention):
            desired = CGSize(width: phase == .waitingInput ? 340 : 380, height: attentionHeight)
        case (.standard, .confirmation): desired = CGSize(width: 260, height: 46)
        }
        return desired
    }

    // The native window is a stable canvas; only the SwiftUI shell changes size.
    var canvasSize: CGSize {
        let sizes = NotchPresentation.allCases.flatMap { mode in
            [size(for: mode, phase: .waitingPermission), size(for: mode, phase: .waitingInput)]
        }
        // Leave transparent room for the spring's small overshoot. This margin
        // must never become the target shell size or its pointer hit region.
        let canvasWidthLimit = max(0, 2 * min(anchorX - screenFrame.minX, screenFrame.maxX - anchorX) - 8)
        return CGSize(width: min((sizes.map(\.width).max() ?? 0) + 16, canvasWidthLimit),
                      height: min((sizes.map(\.height).max() ?? 0) + 12, max(0, screenFrame.height - 20)))
    }

    var canvasFrame: CGRect { frame(forVisibleSize: canvasSize) }

    func frame(for mode: NotchPresentation, phase: SessionPhase = .thinking) -> CGRect {
        frame(forVisibleSize: size(for: mode, phase: phase))
    }

    func frame(forVisibleSize size: CGSize) -> CGRect {
        // The non-notch fallback lives below the menu bar rather than covering its items.
        let anchorY: CGFloat
        if kind == .notch {
            anchorY = screenFrame.maxY
        } else {
            anchorY = visibleFrame.maxY - 6
        }
        return CGRect(
            x: anchorX - size.width / 2,
            y: anchorY - size.height,
            width: size.width,
            height: size.height
        )
    }

    func containsInteractionPoint(_ point: CGPoint, panelFrame: CGRect) -> Bool {
        // Retain the original compact trigger throughout frame animation and display fallback.
        frame(for: .collapsed).contains(point) || panelFrame.contains(point)
    }
}
