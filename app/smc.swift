// Owl Cleaner — SMC (System Management Controller) access layer.
//
// Battery charge control has no public API on macOS. Every tool that does it
// — AlDente, the `battery` CLI, smcFanControl — talks to the AppleSMC IOKit
// user client directly, using an undocumented struct-based protocol and
// four-character-code keys that Apple has never published. This file is that
// layer: everything above it is ordinary Swift.
//
// Reads are unprivileged. Writes require root, which is why the enforcement
// side of this feature has to live in a LaunchDaemon rather than in the app.

import Foundation
import IOKit

// The SMC protocol multiplexes everything through one IOKit selector
// (kSMCHandleYPCEvent = 2); the actual operation goes in the `data8` field.
private let kSMCHandleYPCEvent: UInt32 = 2
private let kSMCReadKey: UInt8 = 5
private let kSMCWriteKey: UInt8 = 6
private let kSMCGetKeyFromIndex: UInt8 = 8
private let kSMCGetKeyInfo: UInt8 = 9

// The wire struct. Layout must match the SMC's expectation byte-for-byte —
// SMC.open() asserts the total size to catch any Swift layout drift, since a
// mismatch here fails in confusing ways rather than cleanly.
struct SMCParamStruct {
    struct Version {
        var major: UInt8 = 0
        var minor: UInt8 = 0
        var build: UInt8 = 0
        var reserved: UInt8 = 0
        var release: UInt16 = 0
    }
    struct PLimitData {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }
    struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }

    var key: UInt32 = 0
    var vers = Version()
    var pLimitData = PLimitData()
    var keyInfo = KeyInfo()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
         0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

enum SMCError: Error, CustomStringConvertible {
    case driverNotFound
    case openFailed(kern_return_t)
    case notOpen
    case keyNotFound(String)
    case callFailed(String, kern_return_t)
    case smcError(String, UInt8)
    case notPermitted(String)
    case layoutMismatch(Int)

    var description: String {
        switch self {
        case .driverNotFound: return "AppleSMC service not found"
        case .openFailed(let r): return "IOServiceOpen failed (0x\(String(r, radix: 16)))"
        case .notOpen: return "SMC connection not open"
        case .keyNotFound(let k): return "key \(k) not present on this Mac"
        case .callFailed(let k, let r): return "SMC call for \(k) failed (0x\(String(r, radix: 16)))"
        case .smcError(let k, let c): return "SMC rejected \(k) (result 0x\(String(c, radix: 16)))"
        case .notPermitted(let k): return "writing \(k) requires root"
        case .layoutMismatch(let n): return "SMCParamStruct is \(n) bytes, expected 80"
        }
    }
}

// A decoded SMC key: its declared type (a four-char code like "ui8 ", "flag",
// "hex_") and its raw payload.
struct SMCValue {
    let key: String
    let type: String
    let bytes: [UInt8]

    // Most battery-control keys are single-byte flags or small unsigned ints,
    // so this covers nearly every read we care about.
    var uint: UInt32 {
        var v: UInt32 = 0
        for b in bytes.prefix(4) { v = v << 8 | UInt32(b) }
        return v
    }
    var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }
}

final class SMC {
    private var connection: io_connect_t = 0

    static func fourCC(_ s: String) -> UInt32 {
        var v: UInt32 = 0
        for ch in s.utf8.prefix(4) { v = v << 8 | UInt32(ch) }
        return v
    }

    static func string(from code: UInt32) -> String {
        let chars = [UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
                     UInt8((code >> 8) & 0xff), UInt8(code & 0xff)]
        return String(bytes: chars, encoding: .ascii) ?? ""
    }

    func open() throws {
        let size = MemoryLayout<SMCParamStruct>.stride
        guard size == 80 else { throw SMCError.layoutMismatch(size) }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw SMCError.driverNotFound }
        defer { IOObjectRelease(service) }

        let result = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard result == kIOReturnSuccess else { throw SMCError.openFailed(result) }
    }

    func close() {
        if connection != 0 { IOServiceClose(connection); connection = 0 }
    }

    private func call(_ input: inout SMCParamStruct) throws -> SMCParamStruct {
        guard connection != 0 else { throw SMCError.notOpen }
        var output = SMCParamStruct()
        var outSize = MemoryLayout<SMCParamStruct>.stride
        let result = IOConnectCallStructMethod(connection, kSMCHandleYPCEvent,
                                               &input, MemoryLayout<SMCParamStruct>.stride,
                                               &output, &outSize)
        guard result == kIOReturnSuccess else {
            throw SMCError.callFailed(SMC.string(from: input.key), result)
        }
        return output
    }

    // Every read/write has to be preceded by a key-info lookup: the SMC needs
    // to be told the exact payload size, and it varies per key.
    private func keyInfo(_ key: String) throws -> SMCParamStruct.KeyInfo {
        var input = SMCParamStruct()
        input.key = SMC.fourCC(key)
        input.data8 = kSMCGetKeyInfo
        let out = try call(&input)
        // 0x84 is the SMC's "no such key" result — the normal outcome when
        // probing a key this hardware generation simply doesn't implement.
        if out.result == 0x84 { throw SMCError.keyNotFound(key) }
        guard out.result == 0 else { throw SMCError.smcError(key, out.result) }
        return out.keyInfo
    }

    // Enumerating the key table is how we tell "this hardware has no such
    // key" apart from "we guessed the wrong name" — the SMC returns the same
    // not-found result for both. "#KEY" holds the table size.
    func keyCount() throws -> UInt32 {
        try read("#KEY").uint
    }

    func key(at index: UInt32) throws -> String {
        var input = SMCParamStruct()
        input.data8 = kSMCGetKeyFromIndex
        input.data32 = index
        let out = try call(&input)
        guard out.result == 0 else { throw SMCError.smcError("#index \(index)", out.result) }
        return SMC.string(from: out.key)
    }

    func allKeys() throws -> [String] {
        let count = try keyCount()
        var keys: [String] = []
        keys.reserveCapacity(Int(count))
        for i in 0..<count {
            if let k = try? key(at: i), !k.isEmpty { keys.append(k) }
        }
        return keys
    }

    func read(_ key: String) throws -> SMCValue {
        let info = try keyInfo(key)
        var input = SMCParamStruct()
        input.key = SMC.fourCC(key)
        input.keyInfo = info
        input.data8 = kSMCReadKey
        let out = try call(&input)
        if out.result == 0x84 { throw SMCError.keyNotFound(key) }
        guard out.result == 0 else { throw SMCError.smcError(key, out.result) }

        var raw = out.bytes
        let all = withUnsafeBytes(of: &raw) { Array($0) }
        return SMCValue(key: key,
                        type: SMC.string(from: info.dataType),
                        bytes: Array(all.prefix(Int(info.dataSize))))
    }

    func write(_ key: String, _ payload: [UInt8]) throws {
        let info = try keyInfo(key)
        var input = SMCParamStruct()
        input.key = SMC.fourCC(key)
        input.keyInfo = info
        input.data8 = kSMCWriteKey

        withUnsafeMutableBytes(of: &input.bytes) { buf in
            for (i, b) in payload.prefix(Int(info.dataSize)).enumerated() { buf[i] = b }
        }

        let out = try call(&input)
        // 0x85 comes back when the caller lacks the privilege to write.
        if out.result == 0x85 { throw SMCError.notPermitted(key) }
        guard out.result == 0 else { throw SMCError.smcError(key, out.result) }
    }
}
