import AppKit

final class DocumentWindow: NSWindow {
    var onFloatingOutsideMouseDown: (() -> Void)?
    var onFloatingCancel: (() -> Void)?
    weak var floatingSurface: NSView?

    var hidesNativeTabBar = false {
        didSet { if hidesNativeTabBar != oldValue { syncNativeTabBar() } }
    }
    private let hiddenTabBars = NSHashTable<NSTitlebarAccessoryViewController>.weakObjects()

    override func addTitlebarAccessoryViewController(_ childViewController: NSTitlebarAccessoryViewController) {
        super.addTitlebarAccessoryViewController(childViewController)
        syncNativeTabBar()
    }

    override func insertTitlebarAccessoryViewController(
        _ childViewController: NSTitlebarAccessoryViewController, at index: Int
    ) {
        super.insertTitlebarAccessoryViewController(childViewController, at: index)
        syncNativeTabBar()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if hidesNativeTabBar, item.action == #selector(toggleTabBar(_:)) { return false }
        return super.validateUserInterfaceItem(item)
    }

    /// AppKit mounts the tab bar as a bottom titlebar accessory, and Downright
    /// adds no accessories of its own.
    func syncNativeTabBar() {
        if hidesNativeTabBar {
            for accessory in titlebarAccessoryViewControllers
            where accessory.layoutAttribute == .bottom && !accessory.isHidden {
                accessory.isHidden = true
                hiddenTabBars.add(accessory)
            }
        } else {
            hiddenTabBars.allObjects.forEach { $0.isHidden = false }
            hiddenTabBars.removeAllObjects()
        }
    }

    static func shouldDismissFloatingClick(
        at locationInWindow: NSPoint,
        content: NSView,
        surface: NSView
    ) -> Bool {
        let contentPoint = content.convert(locationInWindow, from: nil)
        let surfacePoint: NSPoint
        if surface.window === content.window {
            surfacePoint = surface.convert(locationInWindow, from: nil)
        } else if let sourceWindow = content.window, let surfaceWindow = surface.window {
            let screenPoint = sourceWindow.convertToScreen(
                NSRect(origin: locationInWindow, size: .zero)
            ).origin
            let childPoint = surfaceWindow.convertFromScreen(
                NSRect(origin: screenPoint, size: .zero)
            ).origin
            surfacePoint = surface.convert(childPoint, from: nil)
        } else {
            return false
        }
        let visibleBounds = (surface as? FloatingPanelSurface)?.visibleBodyBoundsForHitTesting
            ?? surface.bounds
        return content.bounds.contains(contentPoint) && !visibleBounds.contains(surfacePoint)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.keyCode == 53,
           floatingSurface != nil,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            if let textView = firstResponder as? NSTextView, textView.hasMarkedText() {
                super.sendEvent(event)
                return
            }
            onFloatingCancel?()
            return
        }
        if event.type == .leftMouseDown,
           let surface = floatingSurface,
           let surfaceWindow = surface.window,
           surfaceWindow === self || (childWindows ?? []).contains(where: { $0 === surfaceWindow }),
           let content = contentView {
            let screenPoint = convertToScreen(
                NSRect(origin: event.locationInWindow, size: .zero)
            ).origin
            let surfaceWindowPoint = surfaceWindow.convertFromScreen(
                NSRect(origin: screenPoint, size: .zero)
            ).origin
            let surfacePoint = surface.convert(surfaceWindowPoint, from: nil)
            let visibleBounds = (surface as? FloatingPanelSurface)?.visibleBodyBoundsForHitTesting
                ?? surface.bounds
            if visibleBounds.contains(surfacePoint),
               let nativeControl = (surface as? FloatingPanelSurface)?.nativeControl(
                   atWindowPoint: surfaceWindowPoint
               ) {
                if let field = nativeControl as? NSTextField, field.isEditable {
                    makeFirstResponder(field)
                    field.selectText(nil)
                    return
                }
                nativeControl.mouseDown(with: event)
                return
            }
            if visibleBounds.contains(surfacePoint) {
                return
            }
            if Self.shouldDismissFloatingClick(
                at: event.locationInWindow,
                content: content,
                surface: surface
            ) {
                onFloatingOutsideMouseDown?()
            }
        }
        super.sendEvent(event)
    }
}
