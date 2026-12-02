import SwiftUI
import UIKit
import XCTest
@testable import WiltediOS

/// One element of a hosted SwiftUI view's accessibility tree, in window coordinates.
@MainActor
struct HostedElement {
    let identifier: String?
    let label: String?
    let value: String?
    let traits: UIAccessibilityTraits
    let frame: CGRect
    fileprivate let object: NSObject

    var isButton: Bool { traits.contains(.button) }
    @discardableResult func activate() -> Bool { object.accessibilityActivate() }
    var customActionNames: [String] { (object.accessibilityCustomActions ?? []).map(\.name) }

    /// Runs the named VoiceOver custom action; false when the element has none by that name.
    @discardableResult func perform(customAction name: String) -> Bool {
        guard let action = object.accessibilityCustomActions?.first(where: { $0.name == name }) else { return false }
        if let handler = action.actionHandler { return handler(action) }
        if let target = action.target { _ = (target as AnyObject).perform(action.selector, with: action) }
        return true
    }

    /// What VoiceOver's swipe up and down do to an adjustable element (a slider or scrubber).
    func increment() { object.accessibilityIncrement() }
    func decrement() { object.accessibilityDecrement() }
    var isAdjustable: Bool { traits.contains(.adjustable) }

    var className: String { String(describing: type(of: object)) }
}

/// SwiftUI builds its accessibility tree only while an assistive technology is running, so a hosted test
/// switches on the same automation flag XCUITest does (simulator and test target only).
///
/// The switch takes effect through work queued on the main queue. An async test runs as a main-queue job,
/// so `RunLoop.run` inside it cannot drain that work: until the test yields once, every SwiftUI
/// `ScrollView` hosted afterwards exposes no children, however long it settles. Each hosted-test class
/// therefore calls `prepare()` from its async `setUp`.
enum HostedAccessibility {
    @MainActor static let enabled: Bool = {
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let symbol = dlsym(handle, "_AXSSetAutomationEnabled") else { return false }
        unsafeBitCast(symbol, to: (@convention(c) (Bool) -> Void).self)(true)
        return true
    }()

    @MainActor private(set) static var isPrepared = false

    /// Switches automation on and yields so the main queue applies it before any view is hosted.
    @MainActor static func prepare() async {
        guard !isPrepared else { return }
        _ = enabled
        try? await Task.sleep(nanoseconds: 100_000_000)
        isPrepared = true
    }
}

/// `HostedView.settle` polls this often and returns after this many unchanged polls in a row.
private let hostedSettleSlice: TimeInterval = 0.05
private let hostedStableSlices = 4

/// Hosts a SwiftUI view in a real window on the hosted-test simulator so its layout and accessibility
/// tree are the shipping ones; elements are found by their `accessibilityIdentifier`.
@MainActor
final class HostedView<Content: View> {
    let window: UIWindow
    let controller: UIHostingController<HostedContrastScope<Content>>

    /// - Parameter systemContrast: Pins the resolved platform contrast for a
    ///   deterministic hosted baseline. Pass `nil` when the test is proving
    ///   the real UIKit trait instead.
    init(
        _ content: Content, size: CGSize = CGSize(width: 390, height: 844), dark: Bool = false,
        contentSizeCategory: UIContentSizeCategory? = nil,
        accessibilityContrast: UIAccessibilityContrast? = nil,
        systemContrast: WiltedTheme.Contrast? = .system
    ) {
        if !HostedAccessibility.isPrepared {
            XCTFail("call `await HostedAccessibility.prepare()` in setUp, or ScrollView content is missing from the tree")
        }
        _ = HostedAccessibility.enabled
        controller = UIHostingController(
            rootView: HostedContrastScope(content: content, systemContrast: systemContrast))
        if let contentSizeCategory {
            // UIViewController's trait overrides are the real UIKit category,
            // not only the SwiftUI environment value.
            controller.traitOverrides.preferredContentSizeCategory = contentSizeCategory
        }
        if let accessibilityContrast {
            // The real UIKit Increase Contrast trait, so the SwiftUI
            // environment signal is proved instead of assumed.
            controller.traitOverrides.accessibilityContrast = accessibilityContrast
        }
        window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = controller
        window.makeKeyAndVisible()
        settle()
    }

    deinit {
        let window = window
        Task { @MainActor in window.isHidden = true }
    }

    /// Lets layout, `onAppear` and queued state updates run. Returns early once the hosted view has
    /// not changed for `stableSlices` consecutive run-loop slices, and never later than `seconds`, the
    /// old fixed wait, so the worst case is unchanged. "Changed" means any change to the rendered
    /// layers (frame, opacity, contents, as the animation shows them) or to the accessibility tree
    /// (identifier, label, value, traits, frame), so a running animation or a state update that still
    /// lands keeps the wait going. Pass an explicit `seconds` as the cap for a slower view.
    func settle(_ seconds: TimeInterval = 0.4) {
        window.layoutIfNeeded()
        let deadline = Date().addingTimeInterval(seconds)
        var previous = renderSignature()
        var stable = 0
        while Date() < deadline {
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(hostedSettleSlice)))
            window.layoutIfNeeded()
            let current = renderSignature()
            stable = current == previous ? stable + 1 : 0
            previous = current
            if stable >= hostedStableSlices { break }
        }
        window.layoutIfNeeded()
    }

    /// The old behaviour: spin the run loop for the whole duration with no early exit. For a call site
    /// that must outwait a view with no visible change in between (a delayed task, a timer).
    func settleFixed(_ seconds: TimeInterval = 0.4) {
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        window.layoutIfNeeded()
    }

    /// A hash of everything a test can observe: the presentation-layer tree and the accessibility tree.
    private func renderSignature() -> Int {
        var hasher = Hasher()
        func visit(_ layer: CALayer) {
            let shown = layer.presentation() ?? layer
            hasher.combine(shown.frame.minX); hasher.combine(shown.frame.minY)
            hasher.combine(shown.bounds.width); hasher.combine(shown.bounds.height)
            hasher.combine(shown.opacity); hasher.combine(shown.isHidden)
            if let contents = layer.contents { hasher.combine(ObjectIdentifier(contents as AnyObject)) }
            hasher.combine(layer.sublayers?.count ?? 0)
            layer.sublayers?.forEach(visit)
        }
        visit(window.layer)
        for element in elements() {
            hasher.combine(element.identifier); hasher.combine(element.label); hasher.combine(element.value)
            hasher.combine(element.traits.rawValue)
            hasher.combine(element.frame.minX); hasher.combine(element.frame.minY)
            hasher.combine(element.frame.width); hasher.combine(element.frame.height)
        }
        return hasher.finalize()
    }

    /// Scrolls the largest hosted list to its end so lazy rows enter the accessibility tree.
    @discardableResult
    func scrollToBottom() -> Bool {
        var candidates: [UIScrollView] = []
        func visit(_ view: UIView) {
            if let scrollView = view as? UIScrollView { candidates.append(scrollView) }
            view.subviews.forEach(visit)
        }
        visit(window)
        guard let scrollView = candidates.max(by: { $0.contentSize.height < $1.contentSize.height }) else {
            return false
        }
        let bottom = max(
            -scrollView.adjustedContentInset.top,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        scrollView.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        settle()
        return true
    }

    private static func identifier(of node: NSObject) -> String? {
        if let id = (node as? UIAccessibilityIdentification)?.accessibilityIdentifier, !id.isEmpty { return id }
        return node.responds(to: Selector(("accessibilityIdentifier")))
            ? node.value(forKey: "accessibilityIdentifier") as? String : nil
    }

    /// Every accessibility element under the window, depth first.
    func elements() -> [HostedElement] {
        var found: [HostedElement] = []
        func visit(_ node: NSObject) {
            if node.isAccessibilityElement {
                found.append(HostedElement(
                    identifier: Self.identifier(of: node),
                    label: node.accessibilityLabel, value: node.accessibilityValue as? String,
                    traits: node.accessibilityTraits,
                    frame: node.accessibilityFrame, object: node))
            }
            if let children = node.accessibilityElements as? [NSObject] {
                children.forEach(visit)
            } else if node.accessibilityElementCount() != NSNotFound, node.accessibilityElementCount() > 0 {
                for index in 0..<node.accessibilityElementCount() {
                    if let child = node.accessibilityElement(at: index) as? NSObject { visit(child) }
                }
            } else if let view = node as? UIView {
                view.subviews.forEach(visit)
            }
        }
        visit(window)
        return found
    }

    func element(_ identifier: String) -> HostedElement? { elements().first { $0.identifier == identifier } }
}

/// Keeps a hosted baseline independent of the simulator's Increase Contrast
/// setting unless a test deliberately releases the real signal.
struct HostedContrastScope<Content: View>: View {
    let content: Content
    let systemContrast: WiltedTheme.Contrast?

    @ViewBuilder var body: some View {
        if let systemContrast {
            content.environment(\.wiltedSystemContrast, systemContrast)
        } else {
            content
        }
    }
}
