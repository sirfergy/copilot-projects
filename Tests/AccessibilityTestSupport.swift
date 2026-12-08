import AppKit
import XCTest

extension XCTestCase {
    /// Tells the app that an assistive client is there, which is when a hosted view has accessibility
    /// elements, and returns the call that puts back what the app was told before.
    @available(*, deprecated, message: "sets an attribute of the app with AppKit's older accessibility calls")
    @MainActor
    func assistiveClient() -> () -> Void {
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let before = NSApp.accessibilityAttributeValue(attribute)
        NSApp.accessibilitySetValue(true, forAttribute: attribute)
        return { NSApp.accessibilitySetValue(before, forAttribute: attribute) }
    }

    /// What an accessibility element answers when asked by name: a hosted view's elements do not adopt
    /// the accessibility protocol.
    func accessibilityAnswer(_ element: AnyObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    /// The first accessibility element under `root` with `label`.
    func accessibilityElement(under root: AnyObject, labelled label: String) -> AnyObject? {
        if accessibilityAnswer(root, "accessibilityLabel") as? String == label { return root }
        for child in accessibilityAnswer(root, "accessibilityChildren") as? [AnyObject] ?? [] {
            if let found = accessibilityElement(under: child, labelled: label) { return found }
        }
        return nil
    }

    /// What an assistive client is given under `root`, in its order: the label of each element that has
    /// no elements of its own, or its value.
    func accessibilityTexts(under root: AnyObject) -> [String] {
        let children = accessibilityAnswer(root, "accessibilityChildren") as? [AnyObject] ?? []
        guard children.isEmpty else { return children.flatMap(accessibilityTexts) }
        let text = accessibilityAnswer(root, "accessibilityLabel") ?? accessibilityAnswer(root, "accessibilityValue")
        return [text as? String].compactMap { $0 }
    }
}
