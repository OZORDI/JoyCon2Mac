#include "NFCProtocol.h"

#include <algorithm>

namespace nfc {

namespace {
constexpr uint16_t kOperationTimeoutMs = 2000;
constexpr uint16_t kPollTimeoutMs = 1000;
constexpr uint16_t kPollIntervalMs = 300;
constexpr uint8_t kPagesPerRange = 60;
constexpr size_t kMaxRanges = 4;
// Nintendo replaces the NDEF magic number (0xE1) in the capability container.
constexpr uint8_t kAmiiboMagic = 0xF1;

void AppendU16(std::vector<uint8_t> &out, uint16_t value) {
    out.push_back(static_cast<uint8_t>(value & 0xFF));
    out.push_back(static_cast<uint8_t>(value >> 8));
}

void AppendUID(std::vector<uint8_t> &out, const std::vector<uint8_t> &uid) {
    for (size_t i = 0; i < 7; i++) {
        out.push_back(i < uid.size() ? uid[i] : 0);
    }
}

bool AllZero(const uint8_t *data, size_t length) {
    return std::all_of(data, data + length, [](uint8_t b) { return b == 0; });
}
}  // namespace

const char *ProtocolName(uint8_t protocol) {
    switch (protocol) {
        case kT1T: return "Type 1 (Topaz)";
        case kT2T: return "Type 2 (NTAG / Ultralight)";
        case kT3T: return "Type 3 (FeliCa)";
        case kIsoDep: return "ISO 14443-4 (payment, transit or ID card)";
        case kNfcDep: return "NFC peer device";
        case kT5T: return "Type 5 (ISO 15693)";
        case kMifareClassicNXP:
        case kMifareClassic: return "MIFARE Classic";
        default: return "Unknown";
    }
}

std::vector<uint8_t> StartPollingPayload(uint8_t mode) {
    std::vector<uint8_t> out{mode};
    AppendU16(out, kPollTimeoutMs);
    AppendU16(out, kPollIntervalMs);
    return out;
}

std::vector<uint8_t> ReadTagPayload(TagFilter filter,
                                    const std::vector<PageRange> &ranges,
                                    const std::vector<uint8_t> &uid) {
    std::vector<uint8_t> out;
    AppendU16(out, kOperationTimeoutMs);
    AppendUID(out, uid);
    out.push_back(static_cast<uint8_t>(filter));
    const size_t count = std::min(ranges.size(), kMaxRanges);
    out.push_back(static_cast<uint8_t>(count));
    for (size_t i = 0; i < kMaxRanges; i++) {
        out.push_back(i < count ? ranges[i].first : 0);
        out.push_back(i < count ? ranges[i].last : 0);
    }
    return out;
}

std::vector<uint8_t> ReadBufferPayload(uint16_t offset) {
    std::vector<uint8_t> out;
    AppendU16(out, offset);
    return out;
}

bool ParseStatus(const uint8_t *data, size_t length, Status &out) {
    out = Status{};
    if (!data || length < 2) return false;
    out.state = data[0];
    out.detail = data[1];
    if (out.state != kTagPresent) return true;
    if (length < 9) return false;
    out.rfInterface = data[5];
    out.protocol = data[6];
    out.technology = data[7];
    const size_t uidLength = data[8];
    if ((uidLength != 4 && uidLength != 7 && uidLength != 8 && uidLength != 10)
        || 9 + uidLength > length || AllZero(data + 9, uidLength)) {
        return false;
    }
    out.uid.assign(data + 9, data + 9 + uidLength);
    return true;
}

bool ParseBufferChunk(const uint8_t *data, size_t length, BufferChunk &out) {
    out = BufferChunk{};
    if (!data || length < 3) return false;
    const size_t chunkLength = data[1] | (static_cast<size_t>(data[2]) << 8);
    // Notifications can be padded, so extra bytes are fine. Missing ones are not.
    if (chunkLength == 0 || 3 + chunkLength > length) return false;
    out.last = data[0] != 0;
    out.data.assign(data + 3, data + 3 + chunkLength);
    return true;
}

bool ParseReadBuffer(const std::vector<uint8_t> &buffer, ReadResult &out) {
    out = ReadResult{};
    if (buffer.size() < kReadPrefixLength || buffer[0] != kReadDone) return false;

    const size_t uidLength = std::min<size_t>(buffer[7], 10);
    out.uid.assign(buffer.begin() + 8, buffer.begin() + 8 + uidLength);
    if (!AllZero(buffer.data() + 19, 32)) {
        out.signature.assign(buffer.begin() + 19, buffer.begin() + 51);
    }

    const size_t count = buffer[51];
    if (count == 0 || count > kMaxRanges) return false;
    size_t expected = 0;
    for (size_t i = 0; i < count; i++) {
        const PageRange range{buffer[52 + i * 2], buffer[53 + i * 2]};
        if (range.last < range.first) return false;
        expected += (static_cast<size_t>(range.last) - range.first + 1) * kPageSize;
        out.ranges.push_back(range);
    }
    if (buffer.size() < kReadPrefixLength + expected) return false;
    out.memory.assign(buffer.begin() + kReadPrefixLength,
                      buffer.begin() + static_cast<long>(kReadPrefixLength + expected));
    return true;
}

std::vector<PageRange> RangesForPages(uint16_t pages) {
    std::vector<PageRange> out;
    const uint16_t limit = std::min<uint16_t>(pages, kPagesPerRange * kMaxRanges);
    for (uint16_t first = 0; first < limit; first += kPagesPerRange) {
        const uint16_t last = std::min<uint16_t>(limit, first + kPagesPerRange) - 1;
        out.push_back({static_cast<uint8_t>(first), static_cast<uint8_t>(last)});
    }
    return out;
}

Chip ChipFromHeader(const std::vector<uint8_t> &header) {
    if (header.size() >= 16 && header[12] == kAmiiboMagic) return {"NTAG215 (Amiibo)", 135, 126};
    if (header.size() >= 16 && header[12] == 0xE1) {
        // Capability container byte 2: data area size in units of 8 bytes.
        switch (header[14]) {
            case 0x06: return {"MIFARE Ultralight", 16, 12};
            case 0x12: return {"NTAG213", 45, 36};
            case 0x3E: return {"NTAG215", 135, 126};
            case 0x6D: return {"NTAG216", 231, 222};
            default: {
                // Unlisted size: read the data area it declares and no more,
                // because pages past the end make the whole read fail.
                const uint16_t user = std::min<uint16_t>(header[14] * 2, 236);
                return {"Type 2 tag", static_cast<uint16_t>(4 + user), user};
            }
        }
    }
    return {"Type 2 tag (not NDEF formatted)", 16, 12};
}

bool HeaderIsConsistent(const std::vector<uint8_t> &header, const std::vector<uint8_t> &uid) {
    if (header.size() < 10 || uid.size() != 7) return false;
    const bool uidMatches = std::equal(uid.begin(), uid.begin() + 3, header.begin())
        && std::equal(uid.begin() + 3, uid.end(), header.begin() + 4);
    const uint8_t bcc0 = 0x88 ^ header[0] ^ header[1] ^ header[2];
    const uint8_t bcc1 = header[4] ^ header[5] ^ header[6] ^ header[7];
    return uidMatches && header[3] == bcc0 && header[8] == bcc1;
}

bool LooksLikeAmiibo(const std::vector<uint8_t> &memory) {
    // CC of an NTAG215 as Nintendo writes it, and the 0xA5 marker in page 4.
    return memory.size() >= 540 && memory[12] == kAmiiboMagic && memory[13] == 0x10
        && memory[14] == 0xFF && memory[16] == 0xA5;
}

std::string WriteBlockedReason(const std::vector<uint8_t> &memory,
                               const std::vector<uint8_t> &expectedUID,
                               const std::vector<uint8_t> &user) {
    if (memory.size() < 16 || !HeaderIsConsistent(memory, expectedUID)) {
        return "The tag on the reader is not the one you chose.";
    }
    if (memory[12] == kAmiiboMagic) {
        return "This is an Amiibo. Writing to it would destroy it.";
    }
    if (memory[12] != 0xE1) return "This tag is not NDEF formatted.";
    if ((memory[15] & 0x0F) != 0) return "This tag is marked read-only.";
    if (memory[10] != 0 || memory[11] != 0) return "This tag is locked.";

    const Chip chip = ChipFromHeader(memory);
    const size_t userBytes = chip.userPages * kPageSize;
    if (user.empty() || user.size() % kPageSize != 0) return "The data is not a whole number of pages.";
    if (user.size() > userBytes) return "The data does not fit on this tag.";

    // The page after the user area holds the dynamic lock bits, and AUTH0 in
    // the page after that says where password protection starts.
    const size_t lockOffset = 16 + userBytes;
    if (memory.size() >= lockOffset + 8 && chip.userPages > 12) {
        if (!AllZero(memory.data() + lockOffset, 3)) return "Part of this tag is locked.";
        const uint8_t auth0 = memory[lockOffset + 7];
        if (auth0 < 4 + user.size() / kPageSize) return "This tag is password protected.";
    }
    return "";
}

std::vector<uint8_t> WriteImage(TagFilter filter,
                                const std::vector<uint8_t> &uid,
                                const std::vector<uint8_t> &user) {
    std::vector<uint8_t> out;
    if (user.size() < kPageSize || user.size() % kPageSize != 0) return out;

    AppendU16(out, kOperationTimeoutMs);
    AppendUID(out, uid);
    out.push_back(static_cast<uint8_t>(filter));
    // One guarded page (4): its value during the write, then its final value.
    out.insert(out.end(), {0x00, 0x01, 0x04, 0xFF, 0xFF, 0xFF, 0xFF});
    out.insert(out.end(), user.begin(), user.begin() + kPageSize);

    const size_t countIndex = out.size();
    out.push_back(0);
    constexpr size_t kMaxRecord = 0xF0;
    for (size_t offset = kPageSize; offset < user.size();) {
        const size_t length = std::min(kMaxRecord, user.size() - offset);
        out.push_back(static_cast<uint8_t>(4 + offset / kPageSize));
        out.push_back(static_cast<uint8_t>(length));
        out.insert(out.end(), user.begin() + static_cast<long>(offset),
                   user.begin() + static_cast<long>(offset + length));
        out[countIndex]++;
        offset += length;
    }
    return out;
}

std::vector<std::vector<uint8_t>> WriteBufferPayloads(const std::vector<uint8_t> &image) {
    std::vector<std::vector<uint8_t>> out;
    for (size_t offset = 0; offset < image.size(); offset += kWriteChunkLength) {
        const size_t length = std::min(kWriteChunkLength, image.size() - offset);
        std::vector<uint8_t> payload;
        AppendU16(payload, static_cast<uint16_t>(offset));
        AppendU16(payload, static_cast<uint16_t>(length));
        payload.insert(payload.end(), image.begin() + static_cast<long>(offset),
                       image.begin() + static_cast<long>(offset + length));
        out.push_back(std::move(payload));
    }
    return out;
}

}  // namespace nfc
