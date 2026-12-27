@_exported import Foundation
@_exported import UniformTypeIdentifiers
open class NSImage: NSObject { public init?(data: Data) { super.init() } }
public typealias pid_t_ = Int32
open class NSRunningApplication: NSObject {
    open class func runningApplications(withBundleIdentifier: String) -> [NSRunningApplication] { [] }
    open var processIdentifier: Int32 { 0 }
}
open class NSWorkspace: NSObject {
    public static let shared = NSWorkspace()
    open func urlForApplication(withBundleIdentifier: String) -> URL? { nil }
    open class OpenConfiguration: NSObject { open var activates = true; open var addsToRecentItems = true }
    open func openApplication(at url: URL, configuration: OpenConfiguration) async throws -> NSRunningApplication { NSRunningApplication() }
    @discardableResult open func open(_ url: URL) -> Bool { true }
    open func activateFileViewerSelecting(_ urls: [URL]) {}
}
open class NSAppleEventDescriptor: NSObject {
    open var numberOfItems: Int { 0 }
    open func atIndex(_ index: Int) -> NSAppleEventDescriptor? { nil }
    open var stringValue: String? { nil }
    open var doubleValue: Double { 0 }
    open var int32Value: Int32 { 0 }
    open var fileURLValue: URL? { nil }
    open var data: Data { Data() }
}
open class NSAppleScript: NSObject {
    public init?(source: String) { super.init() }
    open func executeAndReturnError(_ errorInfo: AutoreleasingUnsafeMutablePointer<NSDictionary?>?) -> NSAppleEventDescriptor { NSAppleEventDescriptor() }
    open func compileAndReturnError(_ errorInfo: AutoreleasingUnsafeMutablePointer<NSDictionary?>?) -> Bool { true }
    public static let errorNumber = "NSAppleScriptErrorNumber"
    public static let errorMessage = "NSAppleScriptErrorMessage"
}
public struct AutoreleasingUnsafeMutablePointer<T> { }
open class NSApplication: NSObject { public struct ModalResponse: Equatable { public static let OK = ModalResponse() } }
open class NSSavePanel: NSObject {
    open var title = ""
    open var prompt = ""
    open var allowedContentTypes: [UTType] = []
    open var nameFieldStringValue = ""
    open var url: URL? { nil }
    open func runModal() -> NSApplication.ModalResponse { .OK }
}
extension NSObject {
    public func value(forKey key: String) -> Any? { nil }
}
public struct Selector { public init(_ s: String) {} }
public func NSSelectorFromString(_ s: String) -> Selector { Selector(s) }
open class NSResponder: NSObject {}
open class NSTextView: NSResponder {}
open class NSWindow: NSObject { open var firstResponder: NSResponder? { nil } }
public struct NSEventModifierFlags: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let command = NSEventModifierFlags(rawValue: 1), control = NSEventModifierFlags(rawValue: 2), option = NSEventModifierFlags(rawValue: 4), shift = NSEventModifierFlags(rawValue: 8), deviceIndependentFlagsMask = NSEventModifierFlags(rawValue: 0xffff) }
open class NSEvent: NSObject {
    public typealias ModifierFlags = NSEventModifierFlags
    public struct EventTypeMask: OptionSet { public let rawValue: UInt64; public init(rawValue: UInt64) { self.rawValue = rawValue }; public static let keyDown = EventTypeMask(rawValue: 1) }
    open var keyCode: UInt16 { 0 }
    open var modifierFlags: NSEventModifierFlags { [] }
    open var charactersIgnoringModifiers: String? { nil }
    open var timestamp: TimeInterval { 0 }
    open var isARepeat: Bool { false }
    open class func addLocalMonitorForEvents(matching: EventTypeMask, handler: @escaping (NSEvent) -> NSEvent?) -> Any? { nil }
    open class func removeMonitor(_ m: Any) {}
}
public enum NSApplicationActivationPolicy { case regular }
public protocol NSApplicationDelegate: AnyObject {}
extension NSApplication {
    open var keyWindow: NSWindow? { nil }
    public func setActivationPolicy(_ p: NSApplicationActivationPolicy) -> Bool { true }
    public func activate(ignoringOtherApps: Bool) {}
}
nonisolated(unsafe) public var NSApp: NSApplication! = NSApplication()
open class NSOpenPanel: NSSavePanel {
    open var allowsMultipleSelection = false; open var canChooseDirectories = false; open var canChooseFiles = true; open var message = ""
    open var urls: [URL] { [] }
}
extension NSSavePanel { }
open class NSItemProvider: NSObject { public func loadObject<T>(ofClass: T.Type, completionHandler: @escaping (T?, Error?) -> Void) -> Progress { Progress(totalUnitCount: 1) } }

extension NSApplication { public var currentEvent: NSEvent? { nil } }
open class DistributedNotificationCenter: NotificationCenter, @unchecked Sendable {
    open class func `default`() -> DistributedNotificationCenter { DistributedNotificationCenter() }
}
extension URL {
    public struct BookmarkCreationOptions: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue } }
    public struct BookmarkResolutionOptions: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue }; public static let withoutUI = BookmarkResolutionOptions(rawValue: 1) }
    public func bookmarkData(options: BookmarkCreationOptions = [], includingResourceValuesForKeys: Set<URLResourceKey>?, relativeTo: URL?) throws -> Data { Data() }
    public init(resolvingBookmarkData data: Data, options: BookmarkResolutionOptions = [], relativeTo: URL?, bookmarkDataIsStale: inout Bool) throws { self.init(fileURLWithPath: "/") }
}
public let F_RDAHEAD: Int32 = 45
open class NSColor: NSObject {
    public static let controlAccentColor = NSColor(), labelColor = NSColor(), secondaryLabelColor = NSColor(), white = NSColor()
    public override init() { super.init() }
    public init(srgbRed: Double, green: Double, blue: Double, alpha: Double) { super.init() }
    open func withAlphaComponent(_ a: Double) -> NSColor { self }
    open func setFill() {}
    open func setStroke() {}
}
open class NSFont: NSObject {
    public struct Weight { public static let heavy = Weight(), semibold = Weight(), bold = Weight(), medium = Weight(), regular = Weight() }
    open class func systemFont(ofSize: Double, weight: Weight) -> NSFont { NSFont() }
    open class func monospacedDigitSystemFont(ofSize: Double, weight: Weight) -> NSFont { NSFont() }
}
open class NSBezierPath: NSObject {
    public init(roundedRect: NSRect, xRadius: Double, yRadius: Double) { super.init() }
    open var lineWidth: Double = 1
    open func fill() {}
    open func stroke() {}
}
public enum NSAccessibilityRole { case button }
open class NSView: NSResponder {
    public init(frame: NSRect) { super.init() }
    public required init?(coder: NSCoder) { nil }
    public convenience override init() { self.init(frame: .zero) }
    open var bounds: NSRect { .zero }
    open var needsDisplay = false
    open var acceptsFirstResponder: Bool { true }
    open func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
    open var intrinsicContentSize: NSSize { .zero }
    open func mouseDown(with event: NSEvent) {}
    open func draw(_ dirtyRect: NSRect) {}
    open func accessibilityPerformPress() -> Bool { false }
    open func setAccessibilityElement(_ b: Bool) {}
    open func setAccessibilityRole(_ r: NSAccessibilityRole) {}
    open func setAccessibilityLabel(_ s: String?) {}
}
extension NSString {
    public func size(withAttributes: [NSAttributedString.Key: Any]?) -> NSSize { .zero }
    public func draw(in: NSRect, withAttributes: [NSAttributedString.Key: Any]?) {}
}
extension NSAttributedString.Key {
    public static let font = NSAttributedString.Key("NSFont"), foregroundColor = NSAttributedString.Key("NSColor"), paragraphStyle = NSAttributedString.Key("NSParagraphStyle")
}
open class NSMutableParagraphStyle: NSObject { open var alignment: NSTextAlignment = .natural }
public enum NSTextAlignment { case natural, center, left, right }
extension ProcessInfo {
    public struct ActivityOptions: OptionSet { public let rawValue: UInt64; public init(rawValue: UInt64) { self.rawValue = rawValue }
        public static let idleSystemSleepDisabled = ActivityOptions(rawValue: 1), userInitiated = ActivityOptions(rawValue: 2) }
    public func beginActivity(options: ActivityOptions, reason: String) -> NSObjectProtocol { NSObject() }
    public func endActivity(_ activity: NSObjectProtocol) {}
}
