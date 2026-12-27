// Tag model and NDEF tests. Build and run:
//
//   swiftc -parse-as-library JoyCon2MacApp/NFCTag.swift tests/NFCTagTests.swift \
//       -o /tmp/nfc_tag_tests && /tmp/nfc_tag_tests
import Foundation

private var failures = 0
private func check(_ ok: Bool, _ message: String) {
    if !ok { print("FAIL \(message)"); failures += 1 }
}

private func tag(size: UInt8 = 0x3E, data: [UInt8], state: NFCTag.State = .read) -> NFCTag {
    var memory = [UInt8](repeating: 0, count: 540)
    memory.replaceSubrange(0..<9, with: [0x04, 0x8A, 0x6D, 0x6B, 0x2A, 0xB7, 0x5D, 0x80, 0x40])
    memory.replaceSubrange(12..<16, with: [0xE1, 0x10, size, 0x00])
    memory.replaceSubrange(16..<16 + data.count, with: data)
    return NFCTag(uid: "048A6D2AB75D80", protocolCode: 2, chip: "NTAG215", state: state,
                  message: "", memory: Data(memory))
}

@main
struct NFCTagTests {
    static func main() {
        // Everything we write decodes back to itself, in whole pages.
        let long = String(repeating: "Joy-Con ", count: 45)
        for content in [NDEF.Content.link("https://www.example.com/a?b=c"), .link("https://example.com"),
                        .link("tel:+15550100"), .link("spotify:track:1"), .text("Grüße 🎮"), .text(long)] {
            let data = NDEF.tagData(for: content)
            let expected: NFCDecodedRecord
            switch content {
            case .link(let value): expected = NFCDecodedRecord(label: "Link", value: value)
            case .text(let value): expected = NFCDecodedRecord(label: "Text", value: value)
            }
            check(data.count % 4 == 0, "whole pages: \(content)")
            check(tag(data: data).records == [expected], "round trip: \(content)")
        }
        check(NDEF.tagData(for: .link("https://www.a.b"))[4...6] == [4, 0x55, 2], "uses the longest prefix")

        // Two records, after a lock-control TLV as on factory NTAGs. The old
        // decoder dropped every record but the first.
        let two: [UInt8] = [0x01, 0x03, 0xA0, 0x0C, 0x34, 0x03, 0x11,
                            0x91, 0x01, 0x04, 0x55, 0x04, 0x61, 0x2E, 0x62,
                            0x51, 0x01, 0x05, 0x54, 0x02, 0x65, 0x6E, 0x68, 0x69, 0xFE]
        check(tag(data: two).records.map(\.value) == ["https://a.b", "hi"], "two records")

        // Damaged or empty tags must not decode to anything, or crash.
        check(tag(data: [0x03, 0x00, 0xFE]).records.isEmpty, "blank tag")
        for cut in 0..<two.count {
            _ = NDEF.message(in: Array(two[0..<cut]))
            _ = NDEF.decode(Array(two[7...].prefix(cut)))
        }
        check(NDEF.message(in: [0x03, 0xFF, 0x01]) == nil, "cut length")
        check(NFCTag.records(in: Data([1, 2, 3])).isEmpty, "short memory")
        for _ in 0..<5000 {
            let noise = (0..<64).map { _ in UInt8.random(in: 0...255) }
            _ = tag(data: noise).records
            _ = NDEF.decode(noise)
        }

        let wifi: [UInt8] = [0x10, 0x0E, 0x00, 0x08, 0x10, 0x45, 0x00, 0x04, 0x48, 0x6F, 0x6D, 0x65]
        let mime = Array("application/vnd.wfa.wsc".utf8)
        check(NDEF.decode([0xD2, UInt8(mime.count), UInt8(wifi.count)] + mime + wifi)
              == [NFCDecodedRecord(label: "Wi-Fi", value: "Home")], "Wi-Fi name")

        // Write guards.
        check(tag(data: []).writeBlockedReason == nil, "blank tag is writable")
        check(tag(data: [], state: .partial).writeBlockedReason != nil, "partial read is not")
        var locked = tag(data: [])
        locked.memory[10] = 1
        check(locked.writeBlockedReason != nil, "locked tag is not")

        var amiibo = tag(data: [0xA5])
        amiibo.memory.replaceSubrange(12..<16, with: [0xF1, 0x10, 0xFF, 0xEE])
        amiibo.memory.replaceSubrange(84..<92, with: [0x01, 0x00, 0x00, 0x00, 0x03, 0x53, 0x09, 0x02])
        check(amiibo.isAmiibo && amiibo.writeBlockedReason != nil, "Amiibo is protected")
        check(amiibo.amiiboID == "01000000-03530902" && amiibo.amiiboKind == "Figure", "Amiibo identity")

        // Cards the reader only identifies.
        let card = NFCTag(uid: "11223344", protocolCode: 0x90, chip: "MIFARE Classic", state: .identified, message: "")
        check(card.formattedUID == "11:22:33:44" && card.manufacturer == nil && !card.hasRandomUID, "4-byte UID")
        check(card.records.isEmpty && card.pageDump.isEmpty && card.writeBlockedReason != nil, "no memory")
        let phone = NFCTag(uid: "08A1B2C3", protocolCode: 4, chip: "", state: .identified, message: "")
        check(phone.hasRandomUID && phone.typeName == "Phone, bank or ID card", "random UID")
        let transit = NFCTag(uid: "04112233445566", protocolCode: 4, chip: "", state: .identified, message: "")
        check(transit.typeName == "Transit, bank or ID card" && transit.usualUse!.contains("DESFire"), "NXP smart card")
        check(tag(data: []).manufacturer == "NXP", "manufacturer")

        check(NDEF.normalizedLink(" example.com/x ") == "https://example.com/x", "adds https")
        check(NDEF.normalizedLink("mailto:a@b.c") == "mailto:a@b.c", "keeps schemes")
        check(NDEF.normalizedLink("localhost.dev:80") == "https://localhost.dev:80", "host with a port")
        check(NDEF.normalizedLink("two words") == nil && NDEF.normalizedLink("word") == nil, "not links")

        print(failures == 0 ? "NFC tag tests passed" : "\(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
