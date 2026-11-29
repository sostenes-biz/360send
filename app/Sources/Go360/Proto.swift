import Foundation

/// Erro com mensagem pronta para mostrar ao usuário.
struct CameraError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ProtoField {
    let number: Int
    let wire: Int
    let varint: UInt64
    let bytes: [UInt8]

    var string: String { String(decoding: bytes, as: UTF8.self) }
}

/// Mensagem de comando/resposta da câmera (mesmo formato no TCP e no Bluetooth).
struct CameraMessage {
    let code: UInt16
    let seq: UInt32
    let body: [UInt8]
}

/// Caixa mutável para resultados preenchidos dentro de closures.
final class Box<T> {
    var value: T
    init(_ value: T) { self.value = value }
}

/// Espera bloqueante por uma resposta.
final class Waiter {
    let sem = DispatchSemaphore(value: 0)
    var message: CameraMessage?
}

enum Proto {
    static let sync: [UInt8] = [0x06, 0x00, 0x00] + Array("syNceNdinS".utf8)
    static let keepalive: [UInt8] = [0x05, 0x00, 0x00]

    static let cmdGetOptions: UInt16 = 8
    static let cmdGetFileList: UInt16 = 13
    static let cmdOpenCameraWifi: UInt16 = 33
    static let cmdCloseCameraWifi: UInt16 = 34
    static let cmdCheckAuthorization: UInt16 = 39
    static let cmdRequestAuthorization: UInt16 = 86
    static let notifyAuthorizationResult: UInt16 = 8209
    static let optionWifiInfo: UInt8 = 36

    // MARK: protobuf mínimo

    static func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out = [UInt8]()
        while true {
            let b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                out.append(b | 0x80)
            } else {
                out.append(b)
                return out
            }
        }
    }

    static func fieldVarint(_ field: Int, _ value: UInt64) -> [UInt8] {
        return varint(UInt64(field << 3)) + varint(value)
    }

    static func fieldBytes(_ field: Int, _ data: [UInt8]) -> [UInt8] {
        return varint(UInt64((field << 3) | 2)) + varint(UInt64(data.count)) + data
    }

    static func fieldString(_ field: Int, _ text: String) -> [UInt8] {
        return fieldBytes(field, Array(text.utf8))
    }

    static func decode(_ body: [UInt8]) -> [ProtoField] {
        var out = [ProtoField]()
        var i = 0
        let n = body.count

        func readVarint() -> UInt64 {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while i < n {
                let b = body[i]
                i += 1
                if shift < 64 {
                    value |= UInt64(b & 0x7F) << shift
                }
                shift += 7
                if b & 0x80 == 0 { break }
            }
            return value
        }

        while i < n {
            let tag = readVarint()
            let field = Int(truncatingIfNeeded: tag >> 3)
            let wire = Int(tag & 7)
            switch wire {
            case 0:
                let value = readVarint()
                out.append(ProtoField(number: field, wire: 0, varint: value, bytes: []))
            case 2:
                let length = Int(truncatingIfNeeded: readVarint())
                if length < 0 || length > n - i { return out }
                out.append(ProtoField(number: field, wire: 2, varint: 0, bytes: Array(body[i..<(i + length)])))
                i += length
            case 1:
                i += 8
            case 5:
                i += 4
            default:
                return out
            }
        }
        return out
    }

    static func firstVarint(_ body: [UInt8], field: Int) -> UInt64? {
        for f in decode(body) where f.number == field && f.wire == 0 {
            return f.varint
        }
        return nil
    }

    // MARK: enquadramento

    /// Corpo de um comando, sem o prefixo de tamanho.
    static func message(code: UInt16, seq: UInt32, body: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x04, 0x00, 0x00]
        out.append(UInt8(code & 0xFF))
        out.append(UInt8(code >> 8))
        out.append(0x02)
        out.append(UInt8(seq & 0xFF))
        out.append(UInt8((seq >> 8) & 0xFF))
        out.append(UInt8((seq >> 16) & 0xFF))
        out.append(0x80)
        out.append(0x00)
        out.append(0x00)
        out.append(contentsOf: body)
        return out
    }

    /// Prefixo de 4 bytes (little-endian) com o tamanho total, incluindo o prefixo.
    static func frame(_ payload: [UInt8]) -> [UInt8] {
        let total = UInt32(payload.count + 4)
        var out: [UInt8] = [
            UInt8(total & 0xFF),
            UInt8((total >> 8) & 0xFF),
            UInt8((total >> 16) & 0xFF),
            UInt8((total >> 24) & 0xFF)
        ]
        out.append(contentsOf: payload)
        return out
    }

    /// Interpreta um payload (sem o prefixo de tamanho) como comando/resposta.
    static func parse(_ payload: [UInt8]) -> CameraMessage? {
        guard payload.count >= 12, payload[0] == 0x04 else { return nil }
        let code = UInt16(payload[3]) | (UInt16(payload[4]) << 8)
        let seq = UInt32(payload[6]) | (UInt32(payload[7]) << 8) | (UInt32(payload[8]) << 16)
        return CameraMessage(code: code, seq: seq, body: Array(payload[12...]))
    }

    static func isSync(_ payload: [UInt8]) -> Bool {
        guard payload.count >= sync.count else { return false }
        return Array(payload[0..<sync.count]) == sync
    }

    // MARK: Bluetooth (Go2BlePacket)

    static func crc16(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                if crc & 1 == 1 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }

    /// [0xFF, tipo, subtipo, tamanho LE16] + dados + CRC16/MODBUS LE.
    static func blePacket(type: UInt8, subtype: UInt8, data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0xFF, type, subtype, UInt8(data.count & 0xFF), UInt8((data.count >> 8) & 0xFF)]
        out.append(contentsOf: data)
        let crc = crc16(out)
        out.append(UInt8(crc & 0xFF))
        out.append(UInt8(crc >> 8))
        return out
    }

    static func hex(_ bytes: [UInt8], limit: Int = 48) -> String {
        let shown = bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
        return bytes.count > limit ? shown + " …(\(bytes.count) bytes)" : shown
    }
}
