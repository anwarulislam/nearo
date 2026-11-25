import AppKit
import ApplicationServices

/// Watches the identity and role of the focused control, never its contents.
final class RemoteTextFocus {
    private let system = AXUIElementCreateSystemWide()
    private var previous: AXUIElement?
    private(set) var token = ""
    var onChange: ((String) -> Void)?
    private var timer: Timer?
    private var mouseMonitor: Any?
    private var localMonitor: Any?

    func start() {
        guard timer == nil else { return }
        let clicked: (NSEvent) -> Void = { [weak self] event in
            guard let self, let point = event.cgEvent?.location else { return }
            let clickToken = self.token
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, self.timer != nil else { return }
                self.refresh(click: clickToken == self.token ? point : nil)
            }
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: clicked)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { event in
            clicked(event)
            return event
        }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        mouseMonitor = nil
        localMonitor = nil
    }

    private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private func elementAttribute(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(element, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func editable(_ element: AXUIElement) -> Bool {
        guard let role = attribute(element, kAXRoleAttribute) as? String else { return false }
        if attribute(element, kAXEnabledAttribute) as? Bool == false { return false }
        if let editable = attribute(element, "AXEditable") as? Bool { return editable }
        switch role {
        case kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole:
            return true
        default:
            return false
        }
    }

    func refresh(click: CGPoint? = nil) {
        let focused = elementAttribute(system, kAXFocusedUIElementAttribute)
        let field = focused.flatMap { editable($0) ? $0 : nil }
        let repeatedClick = click.flatMap { point in field.map { hitField($0, point) } } ?? false
        if let field, let previous, CFEqual(field, previous), !repeatedClick { return }
        if field == nil && previous == nil { return }
        previous = field
        token = field == nil ? "" : UUID().uuidString
        onChange?(token)
    }

    private func hitField(_ field: AXUIElement, _ point: CGPoint) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success else { return false }
        for _ in 0..<12 {
            guard let element = hit else { break }
            if CFEqual(element, field) { return true }
            hit = elementAttribute(element, kAXParentAttribute)
        }
        return false
    }
}
