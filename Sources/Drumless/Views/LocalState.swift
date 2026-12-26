import SwiftUI

/// A tiny observable box used instead of `@State`.
/// In recent SDKs `@State` is a macro whose compiler plugin ships only with full Xcode, so builds with
/// just the Command Line Tools can't expand it. `@StateObject` + `@Published` are plain property
/// wrappers and work everywhere.
final class LocalState<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}

/// Per-window UI state for ContentView.
final class ContentUIState: ObservableObject {
    @Published var dropTargeted = false
    var keyMonitor: Any?
}

/// Fills the available height when the content fits and scrolls when the window is too short.
/// Also keeps the content's own minimum height from ever forcing the window to grow.
@MainActor
struct FillScroll<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        GeometryReader { geo in
            ScrollView(.vertical) {
                content
                    .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}
