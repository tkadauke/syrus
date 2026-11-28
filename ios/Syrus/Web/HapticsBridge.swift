import CoreFoundation
import UIKit
import WebKit

protocol HapticFeedbackProducing {
    func selection()
    func commit()
}

struct SystemHapticFeedback: HapticFeedbackProducing {
    func selection() {
        let generator = UISelectionFeedbackGenerator()
        generator.prepare()
        generator.selectionChanged()
    }

    func commit() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred(intensity: 0.85)
    }
}

/// Turns validated, signed drag positions into restrained feedback. A skipped
/// throttled bucket is consumed rather than replayed later, preventing a fast
/// finger from creating a backlog of clicks.
final class HapticQuantizer {
    private let feedback: HapticFeedbackProducing
    private let now: () -> TimeInterval
    private let minimumInterval: TimeInterval
    private let reduceMotion: () -> Bool
    private var gestureID: String?
    private var increment = 24.0
    private var bucket = 0
    private var lastFeedbackAt: TimeInterval?

    init(
        feedback: HapticFeedbackProducing,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        minimumInterval: TimeInterval = 0.045,
        reduceMotion: @escaping () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    ) {
        self.feedback = feedback
        self.now = now
        self.minimumInterval = minimumInterval
        self.reduceMotion = reduceMotion
    }

    func begin(id: String, increment: Double) {
        gestureID = id
        self.increment = increment
        bucket = 0
        lastFeedbackAt = nil
    }

    func move(id: String, distance: Double) {
        guard gestureID == id else { return }
        let nextBucket = Int(distance / increment)
        guard nextBucket != bucket else { return }
        bucket = nextBucket
        guard !reduceMotion() else { return }
        let timestamp = now()
        guard lastFeedbackAt.map({ timestamp - $0 >= minimumInterval }) ?? true else { return }
        lastFeedbackAt = timestamp
        feedback.selection()
    }

    func commit(id: String) {
        guard gestureID == id else { return }
        reset()
        feedback.commit()
    }

    func cancel(id: String) {
        guard gestureID == id else { return }
        reset()
    }

    private func reset() {
        gestureID = nil
        bucket = 0
        lastFeedbackAt = nil
    }
}

/// The sole JavaScript-to-native haptics surface. Messages are deliberately
/// small and closed: unknown fields, malformed identifiers, non-finite numbers,
/// and unsupported actions are rejected before reaching the quantizer.
final class HapticsBridge: NSObject, WKScriptMessageHandler {
    static let messageName = "syrusHaptics"

    private let quantizer: HapticQuantizer
    private let allowedID = try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]{1,64}$")

    init(quantizer: HapticQuantizer = HapticQuantizer(feedback: SystemHapticFeedback())) {
        self.quantizer = quantizer
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.messageName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String,
              let id = validID(body["gestureId"])
        else { return }

        switch type {
        case "begin":
            guard hasExactly(body, keys: ["type", "gestureId", "increment"]),
                  let increment = finiteDouble(body["increment"]),
                  (12...96).contains(increment)
            else { return }
            quantizer.begin(id: id, increment: increment)
        case "move":
            guard hasExactly(body, keys: ["type", "gestureId", "distance"]),
                  let distance = finiteDouble(body["distance"]),
                  abs(distance) <= 1_000
            else { return }
            quantizer.move(id: id, distance: distance)
        case "commit":
            guard hasExactly(body, keys: ["type", "gestureId"]) else { return }
            quantizer.commit(id: id)
        case "cancel":
            guard hasExactly(body, keys: ["type", "gestureId"]) else { return }
            quantizer.cancel(id: id)
        default:
            return
        }
    }

    private func validID(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let range = NSRange(value.startIndex..., in: value)
        return allowedID.firstMatch(in: value, range: range)?.range == range ? value : nil
    }

    private func finiteDouble(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    private func hasExactly(_ body: [String: Any], keys: Set<String>) -> Bool {
        Set(body.keys) == keys
    }
}
