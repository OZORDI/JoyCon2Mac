import Foundation

struct NFCDecodedRecord: Identifiable, Equatable {
    var id: String { "\(label)\u{1f}\(value)" }
    var label: String
    var value: String
}

enum NFCWriteState: Equatable {
    case idle
    case waiting(uid: String)
    case done(uid: String)
    case failed(uid: String, message: String)
}

/// One tag the right Joy-Con has seen. `memory` starts at page 0.
struct NFCTag: Identifiable, Equatable {
    enum State: String {
        case reading, read, partial, identified, failed
    }

    var id: String { uid }
    let uid: String
    var protocolCode: Int
    var chip: String
    var state: State
    var message: String
    var memory: Data
    var signature: Data
    var firstSeen: Date
    var lastSeen: Date
    var scanCount: Int
    private(set) var records: [NFCDecodedRecord] = []

    init(uid: String, protocolCode: Int, chip: String, state: State, message: String,
         memory: Data = Data(), signature: Data = Data(), seen: Date = Date()) {
        self.uid = uid
        self.protocolCode = protocolCode
        self.chip = chip
        self.state = state
        self.message = message
        self.memory = memory
        self.signature = signature
        firstSeen = seen
        lastSeen = seen
        scanCount = 1
        records = NFCTag.records(in: memory)
    }

    mutating func update(from other: NFCTag) {
        protocolCode = other.protocolCode
        lastSeen = other.lastSeen
        state = other.state
        message = other.message
        if other.state == .reading {
            scanCount += 1
            return  // keep showing the last contents until the new read is in
        }
        if !other.chip.isEmpty { chip = other.chip }
        memory = other.memory
        signature = other.signature
        records = other.records
    }

    /// Scanning ended before the read did.
    mutating func abandonRead() {
        guard state == .reading else { return }
        state = .failed
        message = "Scanning stopped before the tag was read."
    }

    // MARK: Identity

    /// The chip when the reader could tell, else the kind of card.
    var typeName: String {
        if isAmiibo { return "Amiibo" }
        if protocolCode == 0x02 && !chip.isEmpty { return chip }
        switch protocolCode {
        case 0x01: return "Topaz tag"
        case 0x02: return "NTAG or Ultralight tag"
        case 0x03: return "FeliCa card"
        case 0x04: return hasRandomUID ? "Phone, bank or ID card" : "Transit, bank or ID card"
        case 0x05: return "NFC device"
        case 0x06: return "ISO 15693 tag"
        case 0x80, 0x90: return "MIFARE Classic card"
        default: return "Unknown tag"
        }
    }

    var standard: String {
        switch protocolCode {
        case 0x01: return "NFC Forum Type 1"
        case 0x02: return "NFC Forum Type 2 (ISO 14443-3A)"
        case 0x03: return "NFC Forum Type 3 (JIS X 6319-4)"
        case 0x04: return "ISO 14443-4"
        case 0x05: return "NFC-DEP (ISO 18092)"
        case 0x06: return "NFC Forum Type 5 (ISO 15693)"
        case 0x80, 0x90: return "MIFARE Classic (ISO 14443-3A)"
        default: return String(format: "Protocol 0x%02X", protocolCode)
        }
    }

    /// Where such a card is usually found, for those that are only identified.
    var usualUse: String? {
        switch protocolCode {
        case 0x04:
            // The reader leaves out the SAK and ATS that would name the chip.
            return manufacturer == "NXP"
                ? "Transit and access cards with an NXP chip are often MIFARE DESFire, but the Joy-Con does not report enough to be sure. Add a name to tell it apart."
                : "The Joy-Con does not report enough to say which. Add a name to tell it apart."
        case 0x80, 0x90: return "Door, hotel and older transit cards often use this kind. Its memory is protected with keys."
        case 0x03: return "Transit cards in Japan use this kind."
        default: return nil
        }
    }

    /// "04:8A:6D…", the way phones and other readers print it.
    var formattedUID: String { NFCTag.hex(uidBytes, separator: ":") }

    var uidBytes: [UInt8] {
        let digits = uid.compactMap(\.hexDigitValue)
        return stride(from: 0, to: digits.count - 1, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
    }

    /// ISO 14443-3 reserves four-byte IDs starting with 08 for random ones.
    /// Phones and many bank cards make up a new one on every tap.
    var hasRandomUID: Bool { uidBytes.count == 4 && uidBytes[0] == 0x08 }

    /// Only longer UIDs name their manufacturer (ISO/IEC 7816-6).
    var manufacturer: String? {
        guard uidBytes.count >= 7 else { return nil }
        return [0x02: "STMicroelectronics", 0x04: "NXP", 0x05: "Infineon", 0x07: "Texas Instruments"][uidBytes[0]]
    }

    // MARK: Type 2 memory

    private var bytes: [UInt8] { [UInt8](memory) }

    var isAmiibo: Bool {
        let b = bytes
        return b.count >= 540 && b[12] == 0xF1 && b[13] == 0x10 && b[16] == 0xA5
    }

    var isNDEFFormatted: Bool { memory.count >= 16 && bytes[12] == 0xE1 }

    /// Bytes available for data, from the capability container.
    var capacity: Int? { isNDEFFormatted ? Int(bytes[14]) * 8 : nil }

    /// Pages 21 and 22 of an Amiibo are not encrypted and say which one it is.
    var amiiboID: String? {
        guard isAmiibo else { return nil }
        let id = Array(bytes[84..<92])
        return NFCTag.hex(Array(id[0..<4]), separator: "") + "-" + NFCTag.hex(Array(id[4..<8]), separator: "")
    }

    var amiiboKind: String? {
        guard isAmiibo else { return nil }
        return [0: "Figure", 1: "Card", 2: "Yarn", 3: "Band"][bytes[87]] ?? "Unknown kind"
    }

    /// Why this tag cannot be written, or nil. The daemon checks again, on the
    /// tag itself, before it writes.
    var writeBlockedReason: String? {
        guard state == .read else { return "Only a fully read NTAG or Ultralight tag can be written." }
        if isAmiibo || (memory.count >= 16 && bytes[12] == 0xF1) { return "Writing to an Amiibo would destroy it." }
        guard isNDEFFormatted else { return "This tag is not NDEF formatted." }
        let b = bytes
        if b[15] & 0x0F != 0 { return "This tag is read-only." }
        if b[10] != 0 || b[11] != 0 { return "This tag is locked." }
        return nil
    }

    static func records(in memory: Data) -> [NFCDecodedRecord] {
        let b = [UInt8](memory)
        guard b.count > 16, b[12] == 0xE1 else { return [] }
        guard let message = NDEF.message(in: Array(b[16...])) else { return [] }
        return NDEF.decode(message)
    }

    static func hex(_ bytes: [UInt8], separator: String) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: separator)
    }

    /// "04  03 1A D1 01  ...." one line per page.
    var pageDump: String {
        let b = bytes
        return stride(from: 0, to: b.count, by: 4).map { start in
            let page = Array(b[start..<min(start + 4, b.count)])
            let text = String(page.map { (0x20...0x7E).contains($0) ? Character(UnicodeScalar($0)) : "." })
            return String(format: "%03d  ", start / 4) + NFCTag.hex(page, separator: " ") + "  " + text
        }.joined(separator: "\n")
    }
}

/// NFC Data Exchange Format, as stored on Type 2 tags.
enum NDEF {
    private static let uriPrefixes = [
        "", "http://www.", "https://www.", "http://", "https://",
        "tel:", "mailto:", "ftp://anonymous:anonymous@", "ftp://ftp.",
        "ftps://", "sftp://", "smb://", "nfs://", "ftp://",
        "dav://", "news:", "telnet://", "imap:", "rtsp://", "urn:",
        "pop:", "sip:", "sips:", "tftp:", "btspp://", "btl2cap://",
        "btgoep://", "tcpobex://", "irdaobex://", "file://",
        "urn:epc:id:", "urn:epc:tag:", "urn:epc:pat:",
        "urn:epc:raw:", "urn:epc:", "urn:nfc:"
    ]

    // MARK: Reading

    /// Finds the NDEF message in a Type 2 tag's data area (page 4 onwards).
    static func message(in area: [UInt8]) -> [UInt8]? {
        var index = 0
        while index < area.count {
            let type = area[index]
            index += 1
            if type == 0x00 { continue }
            guard type != 0xFE, index < area.count else { return nil }
            var length = Int(area[index])
            index += 1
            if length == 0xFF {
                guard index + 2 <= area.count else { return nil }
                length = Int(area[index]) << 8 | Int(area[index + 1])
                index += 2
            }
            guard index + length <= area.count else { return nil }
            if type == 0x03 { return Array(area[index..<index + length]) }
            index += length
        }
        return nil
    }

    static func decode(_ bytes: [UInt8]) -> [NFCDecodedRecord] {
        var index = 0
        var out: [NFCDecodedRecord] = []
        func take(_ count: Int) -> [UInt8]? {
            guard count >= 0, count <= bytes.count - index else { return nil }
            defer { index += count }
            return Array(bytes[index..<index + count])
        }

        while let header = take(1)?.first {
            guard let typeLength = take(1)?.first else { break }
            let isShort = header & 0x10 != 0
            guard let lengthBytes = take(isShort ? 1 : 4) else { break }
            let payloadLength = lengthBytes.reduce(0) { $0 << 8 | Int($1) }
            var idLength = 0
            if header & 0x08 != 0 {
                guard let value = take(1)?.first else { break }
                idLength = Int(value)
            }
            guard let type = take(Int(typeLength)), take(idLength) != nil,
                  let payload = take(payloadLength) else { break }
            out.append(contentsOf: record(tnf: header & 0x07, type: type, payload: payload))
            if header & 0x40 != 0 { break }
        }
        return out
    }

    private static func record(tnf: UInt8, type: [UInt8], payload: [UInt8]) -> [NFCDecodedRecord] {
        let typeName = String(decoding: type, as: UTF8.self)
        switch (tnf, typeName) {
        case (0, _):
            return []
        case (1, "U"):
            guard let code = payload.first else { return [] }
            let prefix = Int(code) < uriPrefixes.count ? uriPrefixes[Int(code)] : ""
            return [NFCDecodedRecord(label: "Link", value: prefix + String(decoding: payload.dropFirst(), as: UTF8.self))]
        case (1, "T"):
            guard let status = payload.first else { return [] }
            let text = payload.dropFirst(1 + Int(status & 0x3F))
            let encoding: String.Encoding = status & 0x80 != 0 ? .utf16 : .utf8
            guard let value = String(bytes: text, encoding: encoding) else { return [] }
            return [NFCDecodedRecord(label: "Text", value: value)]
        case (1, "Sp"):
            return decode(payload)
        case (2, "application/vnd.wfa.wsc"):
            return [NFCDecodedRecord(label: "Wi-Fi", value: wifiName(payload) ?? "Network settings")]
        case (2, _):
            if typeName.hasPrefix("text/"), let value = String(bytes: payload, encoding: .utf8) {
                return [NFCDecodedRecord(label: typeName.contains("vcard") ? "Contact" : "Text", value: value)]
            }
            return [NFCDecodedRecord(label: typeName, value: "\(payload.count) bytes")]
        case (3, _):
            return [NFCDecodedRecord(label: "Link", value: typeName)]
        case (4, "android.com:pkg"):
            return [NFCDecodedRecord(label: "Android app", value: String(decoding: payload, as: UTF8.self))]
        default:
            return [NFCDecodedRecord(label: typeName.isEmpty ? "Data" : typeName, value: "\(payload.count) bytes")]
        }
    }

    /// The network name (attribute 0x1045) from a Wi-Fi Simple Configuration
    /// record, which nests it in a credential (0x100E).
    private static func wifiName(_ bytes: [UInt8]) -> String? {
        var index = 0
        while index + 4 <= bytes.count {
            let id = Int(bytes[index]) << 8 | Int(bytes[index + 1])
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            index += 4
            guard index + length <= bytes.count else { return nil }
            let value = Array(bytes[index..<index + length])
            if id == 0x1045 { return String(decoding: value, as: UTF8.self) }
            if id == 0x100E { return wifiName(value) }
            index += length
        }
        return nil
    }

    // MARK: Writing

    enum Content: Equatable {
        case link(String)
        case text(String)
    }

    /// Bytes for page 4 onwards: one record, its terminator, whole pages.
    static func tagData(for content: Content) -> [UInt8] {
        let type: UInt8
        let payload: [UInt8]
        switch content {
        case .link(let link):
            // The longest matching prefix saves the most room.
            let code = uriPrefixes.indices.dropFirst()
                .filter { link.hasPrefix(uriPrefixes[$0]) }
                .max { uriPrefixes[$0].count < uriPrefixes[$1].count } ?? 0
            type = 0x55
            payload = [UInt8(code)] + Array(link.utf8.dropFirst(uriPrefixes[code].utf8.count))
        case .text(let text):
            type = 0x54
            payload = [0x02] + Array("en".utf8) + Array(text.utf8)
        }

        var message: [UInt8]
        if payload.count <= 0xFF {
            message = [0xD1, 0x01, UInt8(payload.count), type]
        } else {
            message = [0xC1, 0x01, 0, 0, UInt8(payload.count >> 8 & 0xFF), UInt8(payload.count & 0xFF), type]
        }
        message += payload

        var out: [UInt8] = message.count < 0xFF
            ? [0x03, UInt8(message.count)]
            : [0x03, 0xFF, UInt8(message.count >> 8 & 0xFF), UInt8(message.count & 0xFF)]
        out += message
        out.append(0xFE)
        while out.count % 4 != 0 { out.append(0) }
        return out
    }

    /// A link as typed. Adds https:// when the scheme is missing.
    static func normalizedLink(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if let scheme = URL(string: trimmed)?.scheme, trimmed.hasPrefix("\(scheme):"), !scheme.contains(".") {
            return trimmed
        }
        return trimmed.contains(".") ? "https://" + trimmed : nil
    }
}
