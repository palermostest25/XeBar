import Foundation

/// Typed property list tree. Keeps booleans, integers, reals and data distinct so
/// editing one key cannot change the type of another.
public indirect enum PlistValue: Equatable, Sendable {
    case string(String), bool(Bool), integer(Int64), unsigned(UInt64), real(Double)
    case date(Date), data(Data), array([PlistValue]), dictionary([String: PlistValue])

    public init(data: Data) throws {
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        self = try PlistValue(object: object)
    }

    init(object: Any) throws {
        #if canImport(Darwin)
        if let n = object as? NSNumber, !(object is String) {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue); return }
            if CFNumberIsFloatType(n) { self = .real(n.doubleValue); return }
            if n.compare(NSNumber(value: Int64.max)) == .orderedDescending { self = .unsigned(n.uint64Value) } else { self = .integer(n.int64Value) }
            return
        }
        #else
        if let n = object as? NSNumber {
            let type = String(cString: n.objCType)
            if type == "c" { self = .bool(n.boolValue) } else if type == "d" || type == "f" { self = .real(n.doubleValue) } else { self = .integer(n.int64Value) }
            return
        }
        switch object {
        case let v as Bool: self = .bool(v); return
        case let v as Int: self = .integer(Int64(v)); return
        case let v as Int64: self = .integer(v); return
        case let v as UInt64: self = v > UInt64(Int64.max) ? .unsigned(v) : .integer(Int64(v)); return
        case let v as Double: self = .real(v); return
        default: break
        }
        #endif
        switch object {
        case let v as String: self = .string(v)
        case let v as Data: self = .data(v)
        case let v as Date: self = .date(v)
        case let v as [Any]: self = .array(try v.map(PlistValue.init(object:)))
        case let v as [String: Any]: self = .dictionary(try v.mapValues(PlistValue.init(object:)))
        default: throw XeBarError.invalidPlist("Unsupported value of type \(type(of: object))")
        }
    }

    var object: Any {
        switch self {
        case .string(let v): return v
        case .bool(let v): return v
        case .integer(let v): return NSNumber(value: v)
        case .unsigned(let v): return NSNumber(value: v)
        case .real(let v): return v
        case .date(let v): return v
        case .data(let v): return v
        case .array(let v): return v.map(\.object)
        case .dictionary(let v): return v.mapValues(\.object)
        }
    }

    public func xml() throws -> Data {
        let data = try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
        guard try PlistValue(data: data) == self else { throw XeBarError.invalidPlist("The edited property list did not survive a round trip") }
        return data
    }

    public subscript(key: String) -> PlistValue? {
        get { if case .dictionary(let d) = self { return d[key] } else { return nil } }
        set {
            guard case .dictionary(var d) = self else { return }
            d[key] = newValue
            self = .dictionary(d)
        }
    }

    public subscript(path keys: [String]) -> PlistValue? {
        get { keys.reduce(Optional(self)) { $0?[$1] } }
        set {
            guard let first = keys.first else { if let newValue { self = newValue }; return }
            if keys.count == 1 { self[first] = newValue; return }
            var child = self[first] ?? .dictionary([:])
            child[path: Array(keys.dropFirst())] = newValue
            self[first] = child
        }
    }

    public var string: String? { if case .string(let v) = self { return v } else { return nil } }
    public var bool: Bool? { if case .bool(let v) = self { return v } else { return nil } }
    public var int: Int64? { if case .integer(let v) = self { return v } else { return nil } }
    public var dataValue: Data? { if case .data(let v) = self { return v } else { return nil } }
    public var array: [PlistValue]? { if case .array(let v) = self { return v } else { return nil } }
    public var dictionary: [String: PlistValue]? { if case .dictionary(let v) = self { return v } else { return nil } }
}
