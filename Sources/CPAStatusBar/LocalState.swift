import SwiftUI

/// Gives views state that follows a model value. Lists write their selection while SwiftUI updates
/// them, when an observable object must not publish, so the model receives a new value only after the
/// update. The state takes the model's value whenever the model changes it.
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
