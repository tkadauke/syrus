import UIKit
import WebKit

/// Pure policy for the shell's left-edge gesture. Keeping the thresholds here
/// makes the recognizer conservative and independently testable.
struct ChatDrawerEdgeSwipeDecision {
    static let activationWidth: CGFloat = 24
    static let minimumDistance: CGFloat = 72
    static let minimumVelocity: CGFloat = 350

    static func mayBegin(startX: CGFloat, velocity: CGPoint, canNavigateBack: Bool) -> Bool {
        guard !canNavigateBack, startX <= activationWidth, velocity.x > 0 else { return false }
        return abs(velocity.x) > abs(velocity.y) * 1.25
    }

    static func shouldOpen(translation: CGPoint, velocity: CGPoint, webContentAllowsGesture: Bool) -> Bool {
        guard webContentAllowsGesture else { return false }
        guard translation.x >= minimumDistance, velocity.x >= minimumVelocity else { return false }
        return abs(translation.x) > abs(translation.y) * 1.25
    }
}

/// A non-cancelling adapter from an intentional shell gesture to the web UI.
/// The web app remains the sole owner of drawer rendering and behavior.
final class ChatDrawerEdgeSwipe: NSObject, UIGestureRecognizerDelegate {
    private weak var webView: WKWebView?
    private var webContentAllowsGesture = false
    private(set) lazy var recognizer: UIPanGestureRecognizer = {
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        recognizer.delegate = self
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        return recognizer
    }()

    init(webView: WKWebView) {
        self.webView = webView
        super.init()
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let webView, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        return ChatDrawerEdgeSwipeDecision.mayBegin(
            startX: pan.location(in: webView).x,
            velocity: pan.velocity(in: webView),
            canNavigateBack: webView.canGoBack
        )
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let webView else { return }

        switch pan.state {
        case .began:
            webContentAllowsGesture = false
            let point = pan.location(in: webView)
            webView.evaluateJavaScript(Self.webContentAllowsGestureScript(x: point.x, y: point.y)) { [weak self] value, _ in
                self?.webContentAllowsGesture = value as? Bool == true
            }
        case .ended:
            let shouldOpen = ChatDrawerEdgeSwipeDecision.shouldOpen(
                translation: pan.translation(in: webView),
                velocity: pan.velocity(in: webView),
                webContentAllowsGesture: webContentAllowsGesture
            )
            webContentAllowsGesture = false
            if shouldOpen { webView.evaluateJavaScript(Self.openDrawerScript) }
        case .cancelled, .failed:
            webContentAllowsGesture = false
        default:
            break
        }
    }

    private static func webContentAllowsGestureScript(x: CGFloat, y: CGFloat) -> String {
        """
        (() => {
          const element = document.elementFromPoint(\(x), \(y));
          if (!element) return false;
          const interactive = element.closest('input[type="range"], [data-horizontal-gesture], [role="slider"], [role="tablist"], [contenteditable="true"]');
          if (interactive) return false;
          for (let node = element; node && node !== document.documentElement; node = node.parentElement) {
            const style = getComputedStyle(node);
            if ((style.overflowX === 'auto' || style.overflowX === 'scroll') && node.scrollWidth > node.clientWidth) return false;
          }
          return true;
        })()
        """
    }

    private static let openDrawerScript = "window.dispatchEvent(new CustomEvent('syrus:open-chat-drawer'))"
}
