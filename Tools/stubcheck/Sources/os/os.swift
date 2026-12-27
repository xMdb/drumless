public struct os_unfair_lock { public init() {} }
public func os_unfair_lock_lock(_ l: UnsafeMutablePointer<os_unfair_lock>) {}
public func os_unfair_lock_unlock(_ l: UnsafeMutablePointer<os_unfair_lock>) {}
public func os_unfair_lock_trylock(_ l: UnsafeMutablePointer<os_unfair_lock>) -> Bool { true }
