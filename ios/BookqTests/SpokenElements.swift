import UIKit
import XCTest

/// What VoiceOver finds in a window.
@MainActor
struct SpokenElement {
    let object: NSObject

    var identifier: String? {
        // SwiftUI's nodes answer without declaring the protocol.
        let getter = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        guard object.responds(to: getter) else { return nil }
        return object.perform(getter)?.takeUnretainedValue() as? String
    }
    var label: String? { object.accessibilityLabel }
    var traits: UIAccessibilityTraits { object.accessibilityTraits }

    static func all(in window: UIWindow) -> [SpokenElement] {
        var found: [SpokenElement] = []
        func walk(_ object: NSObject) {
            if object.isAccessibilityElement {
                found.append(SpokenElement(object: object))
                return
            }
            let elements = object.accessibilityElements as? [NSObject] ?? []
            if !elements.isEmpty {
                elements.forEach(walk)
            } else if let view = object as? UIView {
                view.subviews.filter { !$0.isHidden }.forEach(walk)
            }
        }
        walk(window)
        return found
    }

    /// The first element, or container of others, with this identifier.
    static func named(_ identifier: String, in window: UIWindow) -> SpokenElement? {
        func search(_ object: NSObject) -> SpokenElement? {
            let one = SpokenElement(object: object)
            if one.identifier == identifier { return one }
            let elements = object.accessibilityElements as? [NSObject] ?? []
            let inside = elements.isEmpty ? (object as? UIView)?.subviews.filter { !$0.isHidden } ?? []
                : elements
            return inside.lazy.compactMap(search).first
        }
        return search(window)
    }
}

/// SwiftUI names its buttons and texts to VoiceOver only while something
/// listens. This turns on what UI tests turn on, too: a setting of the
/// device, so `end()` puts it back.
@MainActor
final class SpokenControls {
    private let set: @convention(c) (Int32) -> Void
    private let before: Int32

    init() throws {
        let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
        typealias Get = @convention(c) () -> Int32
        let get = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSAutomationEnabled")), to: Get.self)
        set = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled")),
                            to: (@convention(c) (Int32) -> Void).self)
        before = get()
        set(1)
    }

    func end() { set(before) }

    /// Everything in `window` that a double tap or a swipe up works.
    func controls(in window: UIWindow) -> [SpokenElement] {
        SpokenElement.all(in: window).filter {
            !$0.traits.isDisjoint(with: [.button, .adjustable]) && !$0.traits.contains(.notEnabled)
        }
    }

    /// The scrub with two fingers while VoiceOver is on `element`: up to the
    /// first around it that knows what to do.
    func escape(from element: SpokenElement) {
        let container = NSSelectorFromString("accessibilityContainer")
        var object: NSObject? = element.object
        while let now = object, !now.accessibilityPerformEscape() {
            let holder = now.responds(to: container)
                ? now.perform(container)?.takeUnretainedValue() as? NSObject : nil
            object = holder ?? (now as? UIView)?.superview ?? (now as? UIResponder)?.next
        }
    }

    func use(_ control: SpokenElement) {
        if let slider = control.object as? UISlider {
            // Its own increment does nothing in a test.
            slider.value += (slider.maximumValue - slider.minimumValue) / 10
            slider.sendActions(for: .valueChanged)
        } else if control.traits.contains(.adjustable) {
            control.object.accessibilityIncrement()
        } else {
            _ = control.object.accessibilityActivate()
        }
    }
}
