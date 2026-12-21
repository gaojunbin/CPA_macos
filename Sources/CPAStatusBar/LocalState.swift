import SwiftUI

/// Gives a control view state that follows a model value. Lists, pickers and text fields can write
/// their value while SwiftUI updates them, when an observable object must not publish, so the model
/// receives a new value only after the update. The state takes the model's value whenever it changes.
struct LocalState<Value: Equatable, Content: View>: View {
    private let value: Value
    private let commit: (Value) -> Void
    private let content: (Binding<Value>) -> Content
    @State private var state: Value

    init(_ value: Value, commit: @escaping (Value) -> Void, @ViewBuilder content: @escaping (Binding<Value>) -> Content) {
        self.value = value
        self.commit = commit
        self.content = content
        _state = State(initialValue: value)
    }

    var body: some View {
        content($state)
            .onChange(of: state) { if $0 != value { commit($0) } }
            .onChange(of: value) { state = $0 }
    }
}

extension Binding {
    /// Keeps the current selection when a list tries to clear it.
    func keepingSelection<Wrapped>() -> Binding<Wrapped?> where Value == Wrapped? {
        Binding<Wrapped?>(get: { wrappedValue }, set: { if let value = $0 { wrappedValue = value } })
    }
}
