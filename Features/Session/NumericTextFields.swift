import SwiftUI

/// Numeric text field for integers (e.g., reps)
struct IntTextField: View {
    let placeholder: String
    @Binding var value: Int

    var body: some View {
        TextField(
            placeholder,
            text: Binding<String>(
                get: {
                    // Show empty when value == 0 so you can easily type over it
                    value == 0 ? "" : String(value)
                },
                set: { newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespaces)

                    if trimmed.isEmpty {
                        value = 0
                    } else if let intValue = Int(trimmed) {
                        value = intValue
                    }
                    // If it's not a valid int, ignore and let user fix it
                }
            )
        )
        .keyboardType(.numberPad)
        .textFieldStyle(.roundedBorder)
    }
}

/// Numeric text field for doubles (e.g., load)
struct DoubleTextField: View {
    @Environment(\.loadUnit) private var unit
    let placeholder: String
    /// A stored (lb) load; the field shows and takes text in the lifter's unit.
    @Binding var value: Double

    var body: some View {
        TextField(
            placeholder,
            text: Binding<String>(
                get: {
                    // Show empty when value == 0 so you can easily type over it
                    value == 0 ? "" : LoadFormatter(unit: unit).number(value)
                },
                set: { newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespaces)

                    if trimmed.isEmpty {
                        value = 0
                    } else if let stored = LoadInput.storedLb(from: trimmed, unit: unit, currentStoredLb: value) {
                        value = stored   // nil: unreadable, or the text the value already shows (no write)
                    }
                    // If it's not a valid Double, ignore and let user fix it
                }
            )
        )
        .keyboardType(.decimalPad)
        .textFieldStyle(.roundedBorder)
    }
}

/// Replace-on-first-input. What a numeric field held when it got the keyboard, until the first thing that happens to it.
struct FreshFocus: Equatable {
    /// The text at focus; nil once the field is no longer freshly focused.
    private(set) var held: String?

    var isFresh: Bool { held != nil }
    mutating func focused(holding text: String) { held = text }
    /// A second tap (the lifter is placing the cursor) or focus lost.
    mutating func end() { held = nil }

    /// The first edit since focus, `text` being what the field reads after it. Returns what it should read instead, or nil to leave it.
    /// The old value with one run of characters put into it, wherever the cursor was, is what the lifter typed to replace it: only
    /// that run stays. Anything else (a replaced selection, a deletion, a paste of something else) is left as it is. Every edit ends
    /// the freshness.
    mutating func edited(to text: String) -> String? {
        defer { held = nil }
        guard let held, !held.isEmpty, text.count > held.count else { return nil }
        // Where the run starts: as near the end as the old value's opening characters allow, so a run that could be read two ways
        // (a pasted "12" into "12") is the one at the end.
        let start = zip(held, text).prefix(while: ==).count
        let run = text.count - held.count
        guard held.dropFirst(start) == text.dropFirst(start + run) else { return nil }
        return String(text.dropFirst(start).prefix(run))
    }
}

/// One watcher for every numeric field. UIKit says "editing began" inside the tap itself, before any keystroke can be handled, so
/// the rule does not depend on when the selection below lands.
@MainActor
final class NumericFieldInput: NSObject, UIGestureRecognizerDelegate {
    static let shared = NumericFieldInput()

    private var fresh = FreshFocus()
    private weak var field: UITextField?
    private var tap: UITapGestureRecognizer?

    private override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(began(_:)), name: UITextField.textDidBeginEditingNotification, object: nil)
        center.addObserver(self, selector: #selector(changed(_:)), name: UITextField.textDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(ended(_:)), name: UITextField.textDidEndEditingNotification, object: nil)
    }

    @objc private func began(_ note: Notification) {
        guard let f = note.object as? UITextField, f.keyboardType == .decimalPad || f.keyboardType == .numberPad else { return }
        forget()
        field = f
        fresh.focused(holding: f.text ?? "")
        // Added now, so the tap that focused the field is not one it hears: the next one is.
        let t = UITapGestureRecognizer(target: self, action: #selector(tappedAgain))
        t.cancelsTouchesInView = false
        t.delegate = self
        f.addGestureRecognizer(t)
        tap = t
        // The visual cue, after the tap has placed its cursor. Not once something has happened: it would select what was just typed.
        DispatchQueue.main.async { [weak self, weak f] in
            guard let self, let f, self.field === f, self.fresh.isFresh else { return }
            f.selectAll(nil)
        }
    }

    @objc private func changed(_ note: Notification) {
        guard let f = note.object as? UITextField, f === field, let text = fresh.edited(to: f.text ?? "") else { return }
        // Through the field's own input, so the screen's binding hears it as typing.
        f.selectedTextRange = f.textRange(from: f.beginningOfDocument, to: f.endOfDocument)
        f.insertText(text)
    }

    @objc private func ended(_ note: Notification) {
        if let f = note.object as? UITextField, f === field { forget() }
    }

    @objc private func tappedAgain() { fresh.end() }

    private func forget() {
        fresh.end()
        if let tap { tap.view?.removeGestureRecognizer(tap) }
        tap = nil
        field = nil
    }

    nonisolated func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// A filled numeric field, on any screen: what is typed first replaces what it held (`FreshFocus`), and the tap that gives it
/// the keyboard selects its text to show that. A second tap places the cursor, and typing then adds to the value.
private struct SelectsAllOnFocus: ViewModifier {
    func body(content: Content) -> some View {
        content.onAppear { _ = NumericFieldInput.shared }
    }
}

extension View {
    func selectsAllOnFocus() -> some View { modifier(SelectsAllOnFocus()) }
}
