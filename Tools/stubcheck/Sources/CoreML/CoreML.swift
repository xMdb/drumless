import Foundation
public enum MLComputeUnits: Int { case cpuOnly, cpuAndGPU, all, cpuAndNeuralEngine }
open class MLModelConfiguration: NSObject { open var computeUnits: MLComputeUnits = .all }
public enum MLMultiArrayDataType: Int { case double, float32, float16, int32 }
open class MLMultiArray: NSObject {
    public init(shape: [NSNumber], dataType: MLMultiArrayDataType) throws {}
    open var count: Int { 0 }
    open var dataType: MLMultiArrayDataType { .float32 }
    public func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer, [Int]) throws -> R) rethrows -> R { fatalError() }
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R { fatalError() }
    open var strides: [NSNumber] { [] }
}
open class MLFeatureValue: NSObject { public init(multiArray: MLMultiArray) {}; open var multiArrayValue: MLMultiArray? { nil } }
public protocol MLFeatureProvider { var featureNames: Set<String> { get }; func featureValue(for featureName: String) -> MLFeatureValue? }
open class MLDictionaryFeatureProvider: NSObject, MLFeatureProvider {
    public init(dictionary: [String: Any]) throws {}
    open var featureNames: Set<String> { [] }
    open func featureValue(for featureName: String) -> MLFeatureValue? { nil }
}
open class MLModel: NSObject {
    public init(contentsOf url: URL, configuration: MLModelConfiguration) throws {}
    open func prediction(from input: MLFeatureProvider) throws -> MLFeatureProvider { fatalError() }
    open class func compileModel(at modelURL: URL) async throws -> URL { modelURL }
}
