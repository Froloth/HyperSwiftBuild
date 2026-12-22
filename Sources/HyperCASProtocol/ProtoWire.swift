// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Foundation

/// Zero-dependency Protobuf binary wire encoder/decoder tailored to Xcode's
/// `compilation_cache_service.cas.v1` and `compilation_cache_service.keyvalue.v1` gRPC contracts.
public enum ProtoWireError: Error, Sendable, CustomStringConvertible {
    case truncatedInput
    case invalidVarint
    case invalidWireType(UInt64)
    case invalidUTF8
    case invalidGRPCFrame

    public var description: String {
        switch self {
        case .truncatedInput: return "Truncated protobuf payload"
        case .invalidVarint: return "Malformed protobuf varint"
        case .invalidWireType(let wt): return "Unsupported protobuf wire type \(wt)"
        case .invalidUTF8: return "Invalid UTF-8 string in protobuf field"
        case .invalidGRPCFrame: return "Malformed gRPC 5-byte length-prefixed frame"
        }
    }
}

public struct ProtoWriter: Sendable {
    public private(set) var bytes: [UInt8] = []

    public init(capacity: Int = 128) {
        bytes.reserveCapacity(capacity)
    }

    public var data: Data {
        Data(bytes)
    }

    public mutating func writeVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            bytes.append(UInt8((v & 0x7f) | 0x80))
            v >>= 7
        }
        bytes.append(UInt8(v))
    }

    public mutating func writeTag(fieldNumber: Int, wireType: UInt64) {
        writeVarint((UInt64(fieldNumber) << 3) | wireType)
    }

    public mutating func writeVarintField(fieldNumber: Int, value: UInt64, omitZero: Bool = true) {
        if omitZero && value == 0 { return }
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(value)
    }

    public mutating func writeBoolField(fieldNumber: Int, value: Bool, omitFalse: Bool = true) {
        if omitFalse && !value { return }
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(value ? 1 : 0)
    }

    public mutating func writeBytesField(fieldNumber: Int, value: Data, omitEmpty: Bool = false) {
        if omitEmpty && value.isEmpty { return }
        writeTag(fieldNumber: fieldNumber, wireType: 2)
        writeVarint(UInt64(value.count))
        bytes.append(contentsOf: value)
    }

    public mutating func writeStringField(fieldNumber: Int, value: String, omitEmpty: Bool = false) {
        let utf8 = Array(value.utf8)
        if omitEmpty && utf8.isEmpty { return }
        writeTag(fieldNumber: fieldNumber, wireType: 2)
        writeVarint(UInt64(utf8.count))
        bytes.append(contentsOf: utf8)
    }

    public mutating func writeMessageField(fieldNumber: Int, encoded: Data) {
        writeTag(fieldNumber: fieldNumber, wireType: 2)
        writeVarint(UInt64(encoded.count))
        bytes.append(contentsOf: encoded)
    }
}

public struct ProtoReader: Sendable {
    private let buffer: Data
    private var offset: Data.Index

    public init(data: Data) {
        self.buffer = data
        self.offset = data.startIndex
    }

    public var isAtEnd: Bool {
        offset >= buffer.endIndex
    }

    public mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < buffer.endIndex {
            let byte = buffer[offset]
            offset += 1
            result |= UInt64(byte & 0x7f) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift >= 64 {
                throw ProtoWireError.invalidVarint
            }
        }
        throw ProtoWireError.truncatedInput
    }

    public mutating func nextTag() throws -> (fieldNumber: Int, wireType: UInt64)? {
        if isAtEnd { return nil }
        let raw = try readVarint()
        let fieldNumber = Int(raw >> 3)
        let wireType = raw & 0x07
        return (fieldNumber, wireType)
    }

    public mutating func readLengthDelimited() throws -> Data {
        let length = Int(try readVarint())
        guard length >= 0, buffer.endIndex - offset >= length else {
            throw ProtoWireError.truncatedInput
        }
        let slice = buffer.subdata(in: offset ..< (offset + length))
        offset += length
        return slice
    }

    public mutating func readString() throws -> String {
        let bytes = try readLengthDelimited()
        guard let str = String(data: bytes, encoding: .utf8) else {
            throw ProtoWireError.invalidUTF8
        }
        return str
    }

    public mutating func skipField(wireType: UInt64) throws {
        switch wireType {
        case 0:
            _ = try readVarint()
        case 1:
            guard buffer.endIndex - offset >= 8 else { throw ProtoWireError.truncatedInput }
            offset += 8
        case 2:
            let len = Int(try readVarint())
            guard len >= 0, buffer.endIndex - offset >= len else { throw ProtoWireError.truncatedInput }
            offset += len
        case 5:
            guard buffer.endIndex - offset >= 4 else { throw ProtoWireError.truncatedInput }
            offset += 4
        default:
            throw ProtoWireError.invalidWireType(wireType)
        }
    }
}

/// Standard 5-byte gRPC unary message framing helper (`[compressed: UInt8, length: UInt32 BE] + payload`).
public enum GRPCFrameCodec {
    public static func pack(_ protobufPayload: Data) -> Data {
        var out = Data(capacity: 5 + protobufPayload.count)
        out.append(0) // uncompressed flag
        var lenBE = UInt32(protobufPayload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(protobufPayload)
        return out
    }

    public static func unpack(_ frameData: Data) throws -> Data {
        guard frameData.count >= 5 else {
            throw ProtoWireError.invalidGRPCFrame
        }
        let base = frameData.startIndex
        let len = (Int(frameData[base + 1]) << 24)
            | (Int(frameData[base + 2]) << 16)
            | (Int(frameData[base + 3]) << 8)
            | Int(frameData[base + 4])
        guard frameData.count >= 5 + len else {
            throw ProtoWireError.truncatedInput
        }
        return frameData.subdata(in: (base + 5) ..< (base + 5 + len))
    }
}
