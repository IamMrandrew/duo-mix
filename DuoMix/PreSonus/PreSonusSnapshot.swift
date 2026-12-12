import Foundation
import zlib

enum PreSonusError: LocalizedError {
    case format, snapshot, unsupported, mixConfigurationChanged

    var errorDescription: String? {
        switch self {
        case .format: return "The console sent an unreadable UCNET message."
        case .snapshot: return "The console sent an incomplete channel state. Check its firmware and reconnect."
        case .unsupported: return "The console uses an unsupported state format."
        case .mixConfigurationChanged: return "The console changed its mix setup."
        }
    }
}

struct PreSonusMixBus {
    let mode: Double?
    let link: Double?
    let linkMaster: Double?
    var name: String?
    var username: String?
}

/// The console sends a zlib stream containing a UBJSON parameter tree.
struct PreSonusSnapshot {
    static let maximumSize = 8 * 1024 * 1024
    let channels: [MixerChannel]
    let identity: MixerIdentity
    let buses: [Int: PreSonusMixBus]
    let linkedMixes: [Int: Int]

    static func decode(_ compressed: [UInt8]) throws -> [MixerChannel] {
        try read(compressed).channels
    }

    static func read(_ compressed: [UInt8]) throws -> Self {
        guard !compressed.isEmpty, compressed.count <= maximumSize else { throw PreSonusError.snapshot }
        var capacity = 256 * 1024
        while capacity <= maximumSize {
            var output = [UInt8](repeating: 0, count: capacity)
            var size = uLongf(capacity)
            let status = uncompress(&output, &size, compressed, uLong(compressed.count))
            if status == Z_OK {
                output.removeSubrange(Int(size)..<output.count)
                var reader = UBJSON(bytes: output)
                let tree = try reader.value()
                guard reader.isAtEnd, tree["id"]?.string == "Synchronize",
                      let inputs = tree["children"]?["line"]?["children"]?.object else {
                    throw PreSonusError.snapshot
                }
                let global = tree["children"]?["global"]?["values"]
                let name = displayName(global?["mixer_name"]?.string) ?? displayName(global?["devicename"]?.string)
                let identity = MixerIdentity(name: name ?? "StudioLive", serial: serialNumber(global?["mixer_serial"]?.string))
                let outputs = tree["children"]?["aux"]?["children"]?.object ?? [:]
                var buses = [Int: PreSonusMixBus]()
                for mix in 1...16 {
                    guard let values = outputs["ch\(mix)"]?["values"] else { continue }
                    buses[mix] = PreSonusMixBus(mode: values["busmode"]?.number, link: values["link"]?.number,
                                               linkMaster: values["linkmaster"]?.number,
                                               name: displayName(values["name"]?.string),
                                               username: displayName(values["username"]?.string))
                }
                // Even a six-mix desk advertises aux1…aux32 on its inputs.
                // A linked pair stores its send levels on the master only.
                var auxes = [Int]()
                var linked = [Int: Int]()
                for (mix, bus) in buses where bus.mode == 0 {
                    let partner = mix.isMultiple(of: 2) ? mix - 1 : mix + 1
                    let peer = buses[partner]
                    if bus.link == 0, peer == nil || peer?.link == 0 {
                        auxes.append(mix)
                    } else if partner == mix + 1, bus.link == 1, bus.linkMaster == 1,
                              peer?.mode == 0, peer?.link == 1, peer?.linkMaster == 0 {
                        auxes.append(mix)
                        linked[mix] = partner
                    }
                }
                return Self(channels: try channels(in: inputs, auxes: auxes), identity: identity,
                            buses: buses, linkedMixes: linked)
            }
            guard status == Z_BUF_ERROR else { throw PreSonusError.snapshot }
            capacity *= 2
        }
        throw PreSonusError.snapshot
    }

    static func displayName(_ raw: String?) -> String? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, name.utf8.count <= 256,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return name
    }

    private static func serialNumber(_ raw: String?) -> String? {
        // The recorded 16R reports an ASCII serial containing letters and digits.
        // Uninitialized values such as "00000000" or "N/A" cannot identify a desk.
        guard let serial = displayName(raw), serial.utf8.count <= 128,
              serial.contains(where: \.isNumber),
              serial.contains(where: { $0 != "0" && $0 != "-" }),
              serial.allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLetter || $0 == "-") }) else {
            return nil
        }
        return serial
    }

    private static func channels(in inputs: [String: UBValue], auxes: [Int]) throws -> [MixerChannel] {
        var result = [MixerChannel]()
        for id in 1...32 {
            guard let input = inputs["ch\(id)"] else { continue }
            guard let fields = input["values"],
                  let level = fields["volume"]?.number, (0...1).contains(level),
                  let mute = fields["mute"]?.number, mute == 0 || mute == 1 else {
                throw PreSonusError.snapshot
            }
            let label = [fields["username"]?.string, fields["name"]?.string]
                .compactMap { $0 }.first { !$0.isEmpty } ?? "Ch. \(id)"
            var channel = MixerChannel(id: id, name: label, level: level, isMuted: mute == 1)
            for mix in auxes {
                if let send = fields["aux\(mix)"]?.number, (0...1).contains(send) {
                    channel.sends[mix] = send
                }
            }
            result.append(channel)
        }
        guard !result.isEmpty else { throw PreSonusError.snapshot }
        return result
    }
}

private enum UBValue {
    case dictionary([String: UBValue]), numberValue(Double), text(String), other

    var object: [String: UBValue]? {
        if case .dictionary(let object) = self { return object }
        return nil
    }

    subscript(key: String) -> UBValue? { object?[key] }

    var string: String? {
        if case .text(let string) = self { return string }
        return nil
    }

    var number: Double? {
        if case .numberValue(let number) = self { return number }
        return nil
    }
}

// Only objects, text, and numbers need storage. Arrays contain parameter metadata.
private struct UBJSON {
    let bytes: [UInt8]
    private(set) var cursor = 0
    private var nodes = 0
    var isAtEnd: Bool { cursor == bytes.count }

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func value(depth: Int = 0) throws -> UBValue {
        guard depth < 64, nodes < 500_000 else { throw PreSonusError.snapshot }
        nodes += 1
        let tag = try next()
        switch tag {
        case 123: // {
            var fields = [String: UBValue]()
            while try peek() != 125 {
                let key = try text()
                fields[key] = try value(depth: depth + 1)
            }
            cursor += 1
            return .dictionary(fields)
        case 91: // [
            while try peek() != 93 { _ = try value(depth: depth + 1) }
            cursor += 1
            return .other
        case 83, 72: return .text(try text()) // S, H
        case 67: return .text(String(decoding: [try next()], as: UTF8.self)) // C
        case 100: return .numberValue(Double(Float(bitPattern: UInt32(try unsigned(4))))) // d
        case 68: return .numberValue(Double(bitPattern: try unsigned(8))) // D
        case 84: return .numberValue(1) // T
        case 70: return .numberValue(0) // F
        case 90: return .other // Z
        default: return .numberValue(Double(try integer(tag)))
        }
    }

    private mutating func text() throws -> String {
        let tag = try next()
        let length = try integer(tag)
        guard length >= 0, length <= Int64(bytes.count - cursor) else { throw PreSonusError.snapshot }
        let end = cursor + Int(length)
        defer { cursor = end }
        return String(decoding: bytes[cursor..<end], as: UTF8.self)
    }

    private mutating func integer(_ tag: UInt8) throws -> Int64 {
        switch tag {
        case 105: return Int64(Int8(bitPattern: try next()))
        case 85: return Int64(try next())
        case 73: return Int64(Int16(bitPattern: UInt16(try unsigned(2))))
        case 108: return Int64(Int32(bitPattern: UInt32(try unsigned(4))))
        case 76: return Int64(bitPattern: try unsigned(8))
        default: throw PreSonusError.unsupported
        }
    }

    private mutating func unsigned(_ count: Int) throws -> UInt64 {
        guard bytes.count - cursor >= count else { throw PreSonusError.snapshot }
        let end = cursor + count
        defer { cursor = end }
        return bytes[cursor..<end].reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private func peek() throws -> UInt8 {
        guard cursor < bytes.count else { throw PreSonusError.snapshot }
        return bytes[cursor]
    }

    private mutating func next() throws -> UInt8 {
        let byte = try peek()
        cursor += 1
        return byte
    }
}
