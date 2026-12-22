import SwiftUI

/// Gives views a copy of a model value that they can change while SwiftUI updates them. Lists write
/// their selection during an update, when an observable object must not publish, so the model gets
/// the copy's value once the update is over. The copy takes every value the model gets from elsewhere
/// but ignores the model catching up with the copy, which can arrive after the copy changed again.
struct LocalState<Model: ObservableObject, Value: Equatable, Content: View>: View {
    @ObservedObject private var model: Model
    private let keyPath: ReferenceWritableKeyPath<Model, Value>
    private let content: (Binding<Value>) -> Content
    @State private var copy: Value
    /// The model value the copy last matched.
    @State private var synced: Value

    init(
        _ model: Model,
        _ keyPath: ReferenceWritableKeyPath<Model, Value>,
        @ViewBuilder content: @escaping (Binding<Value>) -> Content
    ) {
        _model = ObservedObject(wrappedValue: model)
        self.keyPath = keyPath
        self.content = content
        _copy = State(initialValue: model[keyPath: keyPath])
        _synced = State(initialValue: model[keyPath: keyPath])
    }

    var body: some View {
        content($copy)
            .onChange(of: copy) { _ in send() }
            .onChange(of: model[keyPath: keyPath]) { _ in receive() }
    }

    private func send() {
        if model[keyPath: keyPath] != copy { model[keyPath: keyPath] = copy }
        synced = copy
    }

    /// Reads the model rather than the value that triggered the change, which can be stale.
    private func receive() {
        let value = model[keyPath: keyPath]
        guard value != synced else { return }
        synced = value
        copy = value
    }
}
