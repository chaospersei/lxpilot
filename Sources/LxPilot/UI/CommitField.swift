import SwiftUI
import LxPilotCore

/// A text field that edits a draft and hands the result over on Return or when focus leaves it.
/// For anything a keystroke is too early for: a value that is written to disk or pushed to the
/// core once it changes, or one that makes no sense half-typed (an address, a list).
struct CommitField<Value: Equatable>: View {
    let placeholder: String
    @Binding var value: Value
    /// How the stored value reads in the field.
    let show: (Value) -> String
    /// What the typed text means. Nil — the text is not a value: the stored one stays and the
    /// field goes back to it.
    let parse: (String) -> Value?
    var axis: Axis = .horizontal
    /// Leaves the text as typed after a commit, so that what was not accepted stays in the field
    /// for the user to fix; otherwise the field is rewritten in the stored value's own form.
    var keepsTypedText = false
    /// Called with the text as it is typed, for a caller that comments on it (marks typos).
    var onDraft: ((String) -> Void)?

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $draft, axis: axis)
            .focused($focused)
            .onSubmit(commit)
            .onChange(of: focused) { _, active in if !active { commit() } }
            .onChange(of: draft) { _, text in onDraft?(text) }
            .onAppear {
                draft = show(value)
                onDraft?(draft)
            }
            .onChange(of: value) { _, new in
                // A change from elsewhere replaces the text; while the field has focus the user's typing wins.
                guard !focused else { return }
                if !keepsTypedText || parse(draft) != new { draft = show(new) }
            }
    }

    private func commit() {
        guard let parsed = parse(draft) else {
            draft = show(value)
            return
        }
        if parsed != value { value = parsed }
    }
}

extension CommitField where Value == [String] {
    /// A comma-separated list.
    init(_ placeholder: String, list: Binding<[String]>) {
        self.init(placeholder: placeholder, value: list, show: { $0.joined(separator: ", ") }, parse: { listEntries($0) })
    }
}
