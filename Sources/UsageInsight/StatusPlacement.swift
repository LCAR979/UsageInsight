import AppKit

// Anchor in screen coordinates, including flipped buttons and auto-hidden menu bars.
@MainActor
func statusFrame(_ button: NSStatusBarButton, size: NSSize) -> NSRect? {
    guard let bar = button.window else { return nil }
    var anchor = bar.convertToScreen(button.convert(button.bounds, to: nil))
    let pointer = NSEvent.mouseLocation
    let screen = bar.screen ?? NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
    guard let screen else { return nil }
    if !screen.frame.intersects(anchor) {
        // A menu bar manager may have parked the actual button off screen.
        anchor = NSRect(x: pointer.x, y: screen.visibleFrame.maxY, width: 0, height: 0)
    }
    return statusPlacement(anchor, screen.visibleFrame, size)
}

func statusPlacement(_ anchor: NSRect, _ visible: NSRect, _ size: NSSize) -> NSRect {
    let x = min(max(anchor.midX - size.width / 2, visible.minX + 8), visible.maxX - 8 - size.width)
    let top = min(visible.maxY, anchor.minY) - 4
    return NSRect(x: floor(x), y: max(visible.minY, top - size.height), width: size.width, height: size.height)
}
