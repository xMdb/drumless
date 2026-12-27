@_exported import Foundation
@_exported import AppKit
@_exported import UniformTypeIdentifiers

@_exported import Combine
public typealias CGFloat = Double
public struct CGPoint { public var x: CGFloat = 0; public var y: CGFloat = 0; public init(x: CGFloat, y: CGFloat) { self.x = x; self.y = y } }
public struct CGSize { public var width: CGFloat = 0; public var height: CGFloat = 0 }
public struct CGRect { public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {} }

// MARK: core
public protocol View { associatedtype Body: View; @ViewBuilder @MainActor var body: Body { get } }
extension Never: View { public var body: Never { fatalError() } }
public struct AnyView: View { public init<V: View>(_ v: V) {}; public var body: Never { fatalError() } }
public struct EmptyView: View { public init() {}; public var body: Never { fatalError() } }
public struct TupleView<T>: View { public init(_ v: T) {}; public var body: Never { fatalError() } }
public struct _Cond<A: View, B: View>: View { public var body: Never { fatalError() } }
public struct _Opt<A: View>: View { public var body: Never { fatalError() } }
@resultBuilder public struct ViewBuilder {
    public static func buildExpression<C: View>(_ c: C) -> C { c }
    public static func buildBlock() -> EmptyView { EmptyView() }
    public static func buildBlock<C: View>(_ c: C) -> C { c }
    public static func buildBlock<each C: View>(_ c: repeat each C) -> TupleView<(repeat each C)> { TupleView((repeat each c)) }
    public static func buildIf<C: View>(_ c: C?) -> _Opt<C> { fatalError() }
    public static func buildEither<A: View, B: View>(first: A) -> _Cond<A, B> { fatalError() }
    public static func buildEither<A: View, B: View>(second: B) -> _Cond<A, B> { fatalError() }
    public static func buildLimitedAvailability<C: View>(_ c: C) -> AnyView { AnyView(c) }
}
@propertyWrapper @dynamicMemberLookup public struct Binding<Value> {
    public init(get: @escaping () -> Value, set: @escaping (Value) -> Void) {}
    public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
    public var projectedValue: Binding<Value> { self }
    public subscript<T>(dynamicMember kp: WritableKeyPath<Value, T>) -> Binding<T> { fatalError() }
}
@propertyWrapper public struct EnvironmentObject<O: ObservableObject> {
    public init() {}
    public var wrappedValue: O { fatalError() }
    public var projectedValue: Wrapper { fatalError() }
    @dynamicMemberLookup public struct Wrapper { public subscript<T>(dynamicMember kp: ReferenceWritableKeyPath<O, T>) -> Binding<T> { fatalError() } }
}
@propertyWrapper public struct StateObject<O: ObservableObject> {
    public init(wrappedValue: @autoclosure @escaping () -> O) {}
    public var wrappedValue: O { fatalError() }
    public var projectedValue: EnvironmentObject<O>.Wrapper { fatalError() }
}
@propertyWrapper public struct NSApplicationDelegateAdaptor<D: NSObject> {
    public init(_ t: D.Type) {}
    public var wrappedValue: D { fatalError() }
}

// MARK: values
public struct Color: View, ShapeStyle, Equatable, Sendable {
    public init(red: Double, green: Double, blue: Double, opacity: Double = 1) {}
    public init(_ space: RGBColorSpace, red: Double, green: Double, blue: Double, opacity: Double = 1) {}
    public init(white: Double, opacity: Double = 1) {}
    public static let white = Color(white: 1), black = Color(white: 0), green = Color(white: 0), yellow = Color(white: 0), red = Color(white: 0), gray = Color(white: 0), secondary = Color(white: 0), orange = Color(white: 0)
    public func opacity(_ o: Double) -> Color { self }
    public var body: Never { fatalError() }
}
public protocol ShapeStyle {}
public struct HierarchicalShapeStyle: ShapeStyle { }
extension ShapeStyle where Self == HierarchicalShapeStyle { public static var secondary: HierarchicalShapeStyle { .init() } }
extension ShapeStyle where Self == Color { public static var green: Color { .white }; public static var red: Color { .white }; public static var yellow: Color { .white }; public static var white: Color { .white } }
public struct UnitPoint { public static let leading = UnitPoint(), trailing = UnitPoint(), topLeading = UnitPoint(), bottomTrailing = UnitPoint() }
public struct LinearGradient: ShapeStyle, View { public init(colors: [Color], startPoint: UnitPoint, endPoint: UnitPoint) {}; public var body: Never { fatalError() } }
public struct Font: Sendable {
    public enum Weight { case regular, medium, semibold, bold, heavy }
    public enum Design { case `default`, rounded, monospaced }
    public static func system(size: CGFloat, weight: Weight = .regular, design: Design = .default) -> Font { Font() }
    public static let title = Font(), title2 = Font(), title3 = Font(), headline = Font(), callout = Font(), caption = Font(), caption2 = Font(), body = Font()
    public func monospacedDigit() -> Font { self }
    public func bold() -> Font { self }
    public func weight(_ w: Weight) -> Font { self }
}
public struct Alignment { public static let center = Alignment(), leading = Alignment(), trailing = Alignment(), topLeading = Alignment(), top = Alignment(), bottomLeading = Alignment() }
public enum HorizontalAlignment { case leading, center, trailing }
public enum VerticalAlignment { case top, center, bottom }
public enum ColorScheme { case dark, light }
public enum ContentMode { case fit, fill }
public enum ControlSize { case small, regular, large }
public enum TextCase { case uppercase, lowercase }
public enum TextAlignment { case leading, center, trailing }
public struct Edge { public struct Set: OptionSet { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }; public static let all = Set(rawValue: 15), horizontal = Set(rawValue: 3), vertical = Set(rawValue: 12), top = Set(rawValue: 4), bottom = Set(rawValue: 8), leading = Set(rawValue: 1), trailing = Set(rawValue: 2) } }
public struct Animation: Sendable {
    public static func easeOut(duration: Double) -> Animation { Animation() }
    public static func timingCurve(_ a: Double, _ b: Double, _ c: Double, _ d: Double, duration: Double = 0.35) -> Animation { Animation() }
}
public enum AccessibilityChildBehavior { case combine, ignore, contain }
public enum RGBColorSpace { case sRGB, displayP3 }
public protocol ButtonStyle {
    associatedtype Body: View
    typealias Configuration = ButtonStyleConfiguration
    @ViewBuilder @MainActor func makeBody(configuration: Configuration) -> Body
}
public struct ButtonStyleConfiguration {
    public struct Label: View { public var body: Never { fatalError() } }
    public let label = Label()
    public let isPressed = false
}
public struct KeyEquivalent: ExpressibleByExtendedGraphemeClusterLiteral { public init(extendedGraphemeClusterLiteral: Character) {}; public static let space = KeyEquivalent(extendedGraphemeClusterLiteral: " ") }
public struct EventModifiers: OptionSet { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }; public static let command = EventModifiers(rawValue: 1), shift = EventModifiers(rawValue: 2), option = EventModifiers(rawValue: 4) }
public enum ButtonRole { case cancel, destructive }

// MARK: views
public struct Text: View {
    public init(_ s: String) {}
    public init(_ k: LocalizedStringKey) {}
    public var body: Never { fatalError() }
    public func font(_ f: Font?) -> Text { self }
    public func monospacedDigit() -> Text { self }
}
public struct LocalizedStringKey: ExpressibleByStringInterpolation { public init(stringLiteral: String) {}; public init(stringInterpolation: DefaultStringInterpolation) {} }
public struct Image: View {
    public init(systemName: String) {}
    public init(nsImage: NSImage) {}
    public func resizable() -> Image { self }
    public var body: Never { fatalError() }
}
public struct Spacer: View { public init(minLength: CGFloat? = nil) {}; public var body: Never { fatalError() } }
public struct Divider: View { public init() {}; public var body: Never { fatalError() } }
public struct VStack<C: View>: View { public init(alignment: HorizontalAlignment = .center, spacing: CGFloat? = nil, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct HStack<C: View>: View { public init(alignment: VerticalAlignment = .center, spacing: CGFloat? = nil, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct ZStack<C: View>: View { public init(alignment: Alignment = .center, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct Group<C: View>: View { public init(@ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct GeometryProxy { public var size: CGSize { CGSize() } }
public struct AxisSet: OptionSet { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }; public static let vertical = AxisSet(rawValue: 1); public static let horizontal = AxisSet(rawValue: 2) }
public struct ScrollView<C: View>: View { public init(_ axes: AxisSet = .vertical, showsIndicators: Bool = true, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct ScrollBounceBehavior { public static let automatic = ScrollBounceBehavior(); public static let always = ScrollBounceBehavior(); public static let basedOnSize = ScrollBounceBehavior() }
extension View { public func scrollBounceBehavior(_ b: ScrollBounceBehavior, axes: AxisSet = [.vertical]) -> some View { self } }
public struct GeometryReader<C: View>: View { public init(@ViewBuilder content: @escaping (GeometryProxy) -> C) {}; public var body: Never { fatalError() } }
public struct Grid<C: View>: View { public init(alignment: Alignment = .center, horizontalSpacing: CGFloat? = nil, verticalSpacing: CGFloat? = nil, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct GridRow<C: View>: View { public init(@ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct Button<L: View>: View {
    public init(action: @escaping @MainActor () -> Void, @ViewBuilder label: () -> L) {}
    public var body: Never { fatalError() }
}
extension Button where L == Text {
    public init(_ title: LocalizedStringKey, action: @escaping @MainActor () -> Void) {}
    public init<S: StringProtocol>(_ title: S, action: @escaping @MainActor () -> Void) {}
    public init(_ title: LocalizedStringKey, role: ButtonRole?, action: @escaping @MainActor () -> Void) {}
}
public struct Label<T: View, I: View>: View { public var body: Never { fatalError() } }
extension Label where T == Text, I == Image { public init(_ title: LocalizedStringKey, systemImage: String) {}; public init<S: StringProtocol>(_ title: S, systemImage: String) {} }
public struct Toggle<L: View>: View { public init(isOn: Binding<Bool>, @ViewBuilder label: () -> L) {}; public var body: Never { fatalError() } }
extension Toggle where L == Text { public init(_ t: LocalizedStringKey, isOn: Binding<Bool>) {}; public init<S: StringProtocol>(_ t: S, isOn: Binding<Bool>) {} }
public struct Slider: View {
    public init(value: Binding<Double>, in range: ClosedRange<Double>) {}
    public init(value: Binding<Double>, in range: ClosedRange<Double>, step: Double) {}
    public var body: Never { fatalError() }
}
public struct Picker<L: View, Sel: Hashable, C: View>: View { public var body: Never { fatalError() } }
extension Picker where L == Text { public init(_ t: LocalizedStringKey, selection: Binding<Sel>, @ViewBuilder content: () -> C) {} }
public struct ForEach<D: RandomAccessCollection, ID: Hashable, C: View>: View {
    public init(_ data: D, id: KeyPath<D.Element, ID>, @ViewBuilder content: @escaping (D.Element) -> C) {}
    public var body: Never { fatalError() }
}
extension ForEach where D.Element: Identifiable, ID == D.Element.ID { public init(_ data: D, @ViewBuilder content: @escaping (D.Element) -> C) {} }
extension ForEach where D == Range<Int>, ID == Int { public init(_ data: Range<Int>, @ViewBuilder content: @escaping (Int) -> C) {} }
public struct List<Sel: Hashable, C: View>: View {
    public init<D: RandomAccessCollection, RC: View>(_ data: D, selection: Binding<Sel?>, @ViewBuilder rowContent: @escaping (D.Element) -> RC) where D.Element: Identifiable, C == ForEach<D, D.Element.ID, RC> {}
    public var body: Never { fatalError() }
}
public struct TextField<L: View>: View { public var body: Never { fatalError() } }
extension TextField where L == Text { public init(_ t: LocalizedStringKey, text: Binding<String>) {} }
public struct ProgressView: View { public init() {}; public init(value: Double) {}; public var body: Never { fatalError() } }
public struct Menu<L: View, C: View>: View { public init(@ViewBuilder content: () -> C, @ViewBuilder label: () -> L) {}; public var body: Never { fatalError() } }
public struct Form<C: View>: View { public init(@ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct Section<C: View>: View { public init<S: StringProtocol>(_ t: S, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct NavigationSplitView<S: View, D: View>: View { public init(@ViewBuilder sidebar: () -> S, @ViewBuilder detail: () -> D) {}; public var body: Never { fatalError() } }
public protocol Shape: View {}
extension Shape {
    public func fill<S: ShapeStyle>(_ s: S) -> some View { self }
    public func stroke<S: ShapeStyle>(_ s: S, lineWidth: CGFloat = 1) -> some View { self }
}
public struct RoundedRectangle: Shape { public init(cornerRadius: CGFloat) {}; public var body: Never { fatalError() } }
public struct Rectangle: Shape { public init() {}; public var body: Never { fatalError() } }
public struct Circle: Shape { public init() {}; public var body: Never { fatalError() } }
public struct Capsule: Shape { public init() {}; public var body: Never { fatalError() } }
public struct Path { public init() {}; public init(_ r: CGRect) {}; public mutating func addRect(_ r: CGRect) {} }
public struct GraphicsContext { public enum Shading { case color(Color) }; public func fill(_ p: Path, with: Shading) {} }
public struct Canvas: View { public init(renderer: @escaping (inout GraphicsContext, CGSize) -> Void) {}; public var body: Never { fatalError() } }
public struct DragGesture: Gesture {
    public struct Value { public var location: CGPoint { CGPoint(x: 0, y: 0) }; public var startLocation: CGPoint { CGPoint(x: 0, y: 0) }; public var translation: CGSize { CGSize(width: 0, height: 0) } }
    public init(minimumDistance: CGFloat = 10) {}
    public func onChanged(_ f: @escaping (Value) -> Void) -> DragGesture { self }
    public func onEnded(_ f: @escaping (Value) -> Void) -> DragGesture { self }
}
public protocol Gesture {}
public enum HoverPhase { case active(CGPoint), ended }
public struct ButtonStyleToken { public static let plain = ButtonStyleToken(), borderedProminent = ButtonStyleToken(), bordered = ButtonStyleToken(), borderless = ButtonStyleToken() }
public struct ToggleStyleToken { public static let button = ToggleStyleToken(), checkbox = ToggleStyleToken(), `switch` = ToggleStyleToken() }
public struct PickerStyleToken { public static let segmented = PickerStyleToken(), menu = PickerStyleToken() }
public struct TextFieldStyleToken { public static let plain = TextFieldStyleToken(), roundedBorder = TextFieldStyleToken() }
public struct ListStyleToken { public static let sidebar = ListStyleToken() }
public struct ProgressStyleToken { public static let linear = ProgressStyleToken() }
public struct FormStyleToken { public static let grouped = FormStyleToken() }

extension View {
    public func frame(width: CGFloat? = nil, height: CGFloat? = nil, alignment: Alignment = .center) -> some View { self }
    public func frame(minWidth: CGFloat? = nil, idealWidth: CGFloat? = nil, maxWidth: CGFloat? = nil, minHeight: CGFloat? = nil, idealHeight: CGFloat? = nil, maxHeight: CGFloat? = nil, alignment: Alignment = .center) -> some View { self }
    public func padding(_ length: CGFloat) -> some View { self }
    public func padding(_ edges: Edge.Set = .all, _ length: CGFloat? = nil) -> some View { self }
    public func background<V: View>(_ v: V) -> some View { self }
    public func overlay<V: View>(_ v: V) -> some View { self }
    public func overlay<V: View>(alignment: Alignment = .center, @ViewBuilder content: () -> V) -> some View { self }
    public func font(_ f: Font?) -> some View { self }
    public func foregroundStyle<S: ShapeStyle>(_ s: S) -> some View { self }
    public func lineLimit(_ n: Int?) -> some View { self }
    public func help(_ t: LocalizedStringKey) -> some View { self }
    public func id<ID: Hashable>(_ id: ID) -> some View { self }
    public func help<S: StringProtocol>(_ t: S) -> some View { self }
    public func buttonStyle(_ s: ButtonStyleToken) -> some View { self }
    public func buttonStyle<S: ButtonStyle>(_ s: S) -> some View { self }
    public func tracking(_ t: CGFloat) -> some View { self }
    public func lineSpacing(_ t: CGFloat) -> some View { self }
    public func layoutPriority(_ p: Double) -> some View { self }
    public func gridCellColumns(_ n: Int) -> some View { self }
    public func accessibilityLabel(_ t: LocalizedStringKey) -> some View { self }
    public func accessibilityLabel<S: StringProtocol>(_ t: S) -> some View { self }
    public func accessibilityHidden(_ h: Bool) -> some View { self }
    public func accessibilityElement(children: AccessibilityChildBehavior = .ignore) -> some View { self }
    public func controlSize(_ c: ControlSize) -> some View { self }
    public func toggleStyle(_ s: ToggleStyleToken) -> some View { self }
    public func pickerStyle(_ s: PickerStyleToken) -> some View { self }
    public func textFieldStyle(_ s: TextFieldStyleToken) -> some View { self }
    public func listStyle(_ s: ListStyleToken) -> some View { self }
    public func progressViewStyle(_ s: ProgressStyleToken) -> some View { self }
    public func formStyle(_ s: FormStyleToken) -> some View { self }
    public func labelsHidden() -> some View { self }
    public func tint(_ c: Color?) -> some View { self }
    public func disabled(_ d: Bool) -> some View { self }
    public func onChange<V: Equatable>(of v: V, initial: Bool = false, _ action: @escaping (V, V) -> Void) -> some View { self }
    public func alert<A: View, M: View>(_ title: LocalizedStringKey, isPresented: Binding<Bool>, @ViewBuilder actions: () -> A, @ViewBuilder message: () -> M) -> some View { self }
    public func onDrop(of types: [UTType], isTargeted: Binding<Bool>?, perform: @escaping ([NSItemProvider]) -> Bool) -> some View { self }
    public func onAppear(perform: (() -> Void)? = nil) -> some View { self }
    public func onDisappear(perform: (() -> Void)? = nil) -> some View { self }
    public func navigationSplitViewColumnWidth(min: CGFloat? = nil, ideal: CGFloat, max: CGFloat? = nil) -> some View { self }
    public func gesture<G: Gesture>(_ g: G) -> some View { self }
    public func contentShape<S: Shape>(_ s: S) -> some View { self }
    public func onContinuousHover(perform: @escaping (HoverPhase) -> Void) -> some View { self }
    public func clipShape<S: Shape>(_ s: S) -> some View { self }
    public func shadow(color: Color = .black, radius: CGFloat, x: CGFloat = 0, y: CGFloat = 0) -> some View { self }
    public func animation<V: Equatable>(_ a: Animation?, value: V) -> some View { self }
    public func onSubmit(_ action: @escaping () -> Void) -> some View { self }
    public func textCase(_ c: TextCase?) -> some View { self }
    public func monospacedDigit() -> some View { self }
    public func multilineTextAlignment(_ a: TextAlignment) -> some View { self }
    public func fixedSize(horizontal: Bool, vertical: Bool) -> some View { self }
    public func allowsHitTesting(_ b: Bool) -> some View { self }
    public func offset(x: CGFloat = 0, y: CGFloat = 0) -> some View { self }
    public func preferredColorScheme(_ c: ColorScheme?) -> some View { self }
    public func environmentObject<O: ObservableObject>(_ o: O) -> some View { self }
    public func keyboardShortcut(_ k: KeyEquivalent, modifiers: EventModifiers = .command) -> some View { self }
    public func aspectRatio(contentMode: ContentMode) -> some View { self }
    public func tag<T: Hashable>(_ t: T) -> some View { self }
    public func opacity(_ o: Double) -> some View { self }
}
extension View where Self: Equatable { public func equatable() -> some View { self } }

// MARK: scenes
public protocol Scene { associatedtype Body: Scene; @SceneBuilder @MainActor var body: Body { get } }
extension Never: Scene {}
@resultBuilder public struct SceneBuilder { public static func buildBlock<S: Scene>(_ s: S) -> S { s }; public static func buildBlock<each S: Scene>(_ s: repeat each S) -> _TupleScene { _TupleScene() } }
public struct _TupleScene: Scene { public var body: Never { fatalError() } }
public protocol App { associatedtype Body: Scene; @SceneBuilder @MainActor var body: Body { get }; init() }
public struct WindowGroup<C: View>: Scene { public init<S: StringProtocol>(_ t: S, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct Settings<C: View>: Scene { public init(@ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public protocol Commands {}
@resultBuilder public struct CommandsBuilder { public static func buildBlock<each C: Commands>(_ c: repeat each C) -> _TupleCommands { _TupleCommands() } }
public struct _TupleCommands: Commands {}
public struct CommandGroupPlacement { public static let newItem = CommandGroupPlacement() }
public struct CommandGroup<C: View>: Commands { public init(replacing: CommandGroupPlacement, @ViewBuilder addition: () -> C) {}; public init(after: CommandGroupPlacement, @ViewBuilder addition: () -> C) {} }
public struct CommandMenu<C: View>: Commands { public init<S: StringProtocol>(_ t: S, @ViewBuilder content: () -> C) {} }
extension Scene {
    public func defaultSize(width: CGFloat, height: CGFloat) -> some Scene { self }
    public func commands<C: Commands>(@CommandsBuilder content: () -> C) -> some Scene { self }
}

// MARK: additions for folders, tap pad, settings
public extension ControlSize { static var mini: ControlSize { .small } }
@propertyWrapper public struct ObservedObject<O: ObservableObject> {
    public var wrappedValue: O
    public init(wrappedValue: O) { self.wrappedValue = wrappedValue }
    public var projectedValue: EnvironmentObject<O>.Wrapper { fatalError() }
}
public struct SecureField<L: View>: View {
    public init<S: StringProtocol>(_ title: S, text: Binding<String>) where L == Text { }
    public var body: Never { fatalError() }
}
public struct Link<L: View>: View {
    public init<S: StringProtocol>(_ title: S, destination: URL) where L == Text { }
    public var body: Never { fatalError() }
}
public struct OutlineGroup<D: RandomAccessCollection, C: View>: View where D.Element: Identifiable {
    public init(_ data: D, children: KeyPath<D.Element, D?>, @ViewBuilder content: @escaping (D.Element) -> C) { }
    public var body: Never { fatalError() }
}
public extension View {
    func onTapGesture(count: Int = 1, perform: @escaping () -> Void) -> some View { self }
}
public extension Section {
    init<H: View>(@ViewBuilder content: () -> C, @ViewBuilder header: () -> H) { self.init("", content: content) }
}
public struct NSViewRepresentableContext<R> { }
@MainActor public protocol NSViewRepresentable: View where Body == Never {
    associatedtype NSViewType: NSView
    typealias Context = NSViewRepresentableContext<Self>
    func makeNSView(context: Context) -> NSViewType
    func updateNSView(_ nsView: NSViewType, context: Context)
}
public extension NSViewRepresentable { var body: Never { fatalError() } }

extension Never: Hashable {}
extension List where Sel == Never {
    public init(@ViewBuilder content: () -> C) {}
    public init<D: RandomAccessCollection, ID: Hashable, RC: View>(_ data: D, id: KeyPath<D.Element, ID>, @ViewBuilder rowContent: @escaping (D.Element) -> RC) where C == ForEach<D, ID, RC> {}
}
public struct MenuStyleToken { public static let button = MenuStyleToken() }
public extension View { func menuStyle(_ s: MenuStyleToken) -> some View { self } }
public extension View { func fixedSize() -> some View { self } }
public extension Text { enum TruncationMode { case head, middle, tail } }
public extension View { func truncationMode(_ m: Text.TruncationMode) -> some View { self } }
extension List where Sel == Never {
    public init<D: RandomAccessCollection, RC: View>(_ data: D, @ViewBuilder rowContent: @escaping (D.Element) -> RC) where D.Element: Identifiable, C == ForEach<D, D.Element.ID, RC> {}
}

// MARK: additions for the song map, practice and settings views
// State is a macro in the macOS 27 SDK, and its plugin ships only with full Xcode: with the
// Command Line Tools the app wouldn't build. Use @StateObject with LocalState instead.
@available(*, unavailable, message: "State needs a macro plugin the Command Line Tools lack; use @StateObject with LocalState")
@propertyWrapper public struct State<Value> {
    public init(wrappedValue: Value) {}
    public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
    public var projectedValue: Binding<Value> { fatalError() }
}
public struct DismissAction { public func callAsFunction() {} }
public struct EnvironmentValues { public var dismiss: DismissAction { DismissAction() }; public var openWindow: OpenWindowAction { OpenWindowAction() }; public var isEnabled: Bool { true } }
public struct OpenWindowAction { public func callAsFunction(id: String) {} }
@propertyWrapper public struct Environment<Value> {
    public init(_ kp: KeyPath<EnvironmentValues, Value>) {}
    public var wrappedValue: Value { fatalError() }
}
public struct GroupBox<L: View, C: View>: View {
    public init<S: StringProtocol>(_ t: S, @ViewBuilder content: () -> C) where L == Text {}
    public var body: Never { fatalError() }
}
public extension View {
    func sheet<C: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> C) -> some View { self }
    func keyboardShortcut(_ k: KeyboardShortcut) -> some View { self }
}
public struct KeyboardShortcut { public static let cancelAction = KeyboardShortcut(), defaultAction = KeyboardShortcut() }
public extension ShapeStyle where Self == Color {
    static var black: Color { Color(white: 0) }
}
public struct Window<C: View>: Scene { public init<S: StringProtocol>(_ t: S, id: String, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct TabView<C: View>: View { public init(@ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public extension View { func tabItem<V: View>(@ViewBuilder _ label: () -> V) -> some View { self } }
public extension KeyEquivalent { static let rightArrow = KeyEquivalent(extendedGraphemeClusterLiteral: ">"), leftArrow = KeyEquivalent(extendedGraphemeClusterLiteral: "<") }
public extension CommandGroupPlacement { static let windowArrangement = CommandGroupPlacement.newItem }
public extension View { func contextMenu<M: View>(@ViewBuilder menuItems: () -> M) -> some View { self } }
