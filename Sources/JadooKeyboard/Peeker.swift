import AppKit

/// Finds jadoo.png in the app bundle, or Resources/jadoo.png when run via `swift run`.
func loadJadoo() -> NSImage? {
    if let url = Bundle.main.url(forResource: "jadoo", withExtension: "png") { return NSImage(contentsOf: url) }
    let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Resources/jadoo.png")
    return NSImage(contentsOf: local)
}

private func mirrored(_ image: NSImage) -> NSImage {
    NSImage(size: image.size, flipped: false) { rect in
        let t = NSAffineTransform()
        t.translateX(by: rect.width, yBy: 0)
        t.scaleX(by: -1, yBy: 1)
        t.concat()
        image.draw(in: rect)
        return true
    }
}

/// Slides Jadoo in from a side of the screen, holds for a moment, and slides him back out.
final class Peeker {
    enum Edge: CaseIterable { case left, right }

    private let leftImage: NSImage
    private let rightImage: NSImage
    private var window: NSWindow?

    init(image: NSImage) {
        leftImage = image
        rightImage = mirrored(image)
    }

    /// The (screen index, edge) pairs he can come from. An edge is usable only if no
    /// other monitor lies beyond it — otherwise the "hidden" part of the window would
    /// show up on that monitor. With two side by side, the left one uses its left edge
    /// and the right one its right edge.
    static func exposedEdges(of screens: [CGRect]) -> [(Int, Edge)] {
        screens.indices.flatMap { i in
            Edge.allCases.compactMap { edge in
                let frame = screens[i]
                let probeX = edge == .left ? frame.minX - 5 : frame.maxX + 5
                let probe = CGRect(x: probeX, y: frame.minY, width: 1, height: frame.height)
                let blocked = screens.indices.contains { $0 != i && screens[$0].intersects(probe) }
                return blocked ? nil : (i, edge)
            }
        }
    }

    /// Does nothing if he's already out.
    func peek() {
        guard window == nil else { return }
        let screens = NSScreen.screens
        guard let (index, edge) = Peeker.exposedEdges(of: screens.map(\.frame)).randomElement() else { return }
        let screen = screens[index]

        let image = edge == .left ? leftImage : rightImage
        let height = screen.visibleFrame.height * CGFloat.random(in: 0.45...0.70)
        let width = height * image.size.width / image.size.height
        // At least 80% of him, so his whole face always clears the edge.
        let reveal = width * CGFloat.random(in: 0.8...1.0)

        let hiddenX = edge == .left ? screen.frame.minX - width : screen.frame.maxX
        let shownX = edge == .left ? hiddenX + reveal : hiddenX - reveal

        // The picture is cut off flat at the waist, so it sits on the bottom of the screen.
        let win = NSWindow(contentRect: NSRect(x: hiddenX, y: screen.frame.minY, width: width, height: height),
                           styleMask: .borderless, backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = .screenSaver
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.isReleasedWhenClosed = false

        let view = NSImageView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        view.image = image
        view.imageScaling = .scaleProportionallyUpOrDown
        win.contentView = view
        win.orderFrontRegardless()
        window = win

        slide(win, toX: shownX, duration: 0.9) {
            DispatchQueue.main.asyncAfter(deadline: .now() + .random(in: 1.5...3.5)) {
                self.slide(win, toX: hiddenX, duration: 0.6) {
                    win.orderOut(nil)
                    self.window = nil
                }
            }
        }
    }

    private func slide(_ win: NSWindow, toX x: CGFloat, duration: TimeInterval, completion: @escaping () -> Void) {
        var frame = win.frame
        frame.origin.x = x
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            win.animator().setFrame(frame, display: true)
        }, completionHandler: completion)
    }
}
