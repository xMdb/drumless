public struct UTType: Hashable {
    public static let wav = UTType(), audio = UTType(), fileURL = UTType(), data = UTType(), folder = UTType()
    init() {}
    public init?(filenameExtension: String) {}
}
