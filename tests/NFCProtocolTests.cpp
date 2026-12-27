#include "NFCProtocol.h"

#include <cstdlib>
#include <iostream>

using Bytes = std::vector<uint8_t>;

#define CHECK(condition)                                                          \
    do {                                                                          \
        if (!(condition)) {                                                       \
            std::cerr << __FILE__ << ":" << __LINE__ << " failed: " #condition "\n"; \
            std::exit(1);                                                         \
        }                                                                         \
    } while (0)

namespace {
const Bytes kUID{0x04, 0x8A, 0x6D, 0x2A, 0xB7, 0x5D, 0x80};

// A blank tag of the given capability size, `pages` long.
Bytes BlankTag(uint8_t size, size_t pages) {
    Bytes tag(pages * 4, 0);
    tag[0] = kUID[0]; tag[1] = kUID[1]; tag[2] = kUID[2];
    tag[3] = 0x88 ^ kUID[0] ^ kUID[1] ^ kUID[2];
    for (size_t i = 0; i < 4; i++) tag[4 + i] = kUID[3 + i];
    tag[8] = kUID[3] ^ kUID[4] ^ kUID[5] ^ kUID[6];
    tag[9] = 0x48;
    tag[12] = 0xE1; tag[13] = 0x10; tag[14] = size;
    if (pages > 16) tag[(pages - 4) * 4 + 3] = 0xFF;  // AUTH0: no password
    return tag;
}

Bytes ReaderBuffer(const std::vector<nfc::PageRange> &ranges, const Bytes &memory) {
    Bytes out(nfc::kReadPrefixLength, 0);
    out[0] = 0x04; out[4] = 0x01; out[5] = 0x02; out[7] = 0x07;
    std::copy(kUID.begin(), kUID.end(), out.begin() + 8);
    out[51] = static_cast<uint8_t>(ranges.size());
    for (size_t i = 0; i < ranges.size(); i++) {
        out[52 + i * 2] = ranges[i].first;
        out[53 + i * 2] = ranges[i].last;
    }
    out.insert(out.end(), memory.begin(), memory.end());
    return out;
}

// Requests as captured from a console (switch2_controller_research commands.md).
void TestRequestsMatchCaptures() {
    CHECK(nfc::StartPollingPayload() == (Bytes{0x00, 0xE8, 0x03, 0x2C, 0x01}));
    CHECK(nfc::ReadTagPayload(nfc::TagFilter::Ntag215, nfc::RangesForPages(135))
          == (Bytes{0xD0, 0x07, 0, 0, 0, 0, 0, 0, 0, 0x01, 0x03,
                    0x00, 0x3B, 0x3C, 0x77, 0x78, 0x86, 0x00, 0x00}));
    CHECK(nfc::ReadBufferPayload(0x46) == (Bytes{0x46, 0x00}));

    // First 26 bytes of the captured Amiibo write image.
    Bytes user(504, 0);
    user[0] = 0xA5; user[1] = 0xF9; user[2] = 0xA5;
    const Bytes image = nfc::WriteImage(nfc::TagFilter::Ntag215, kUID, user);
    const Bytes header{0xD0, 0x07, 0x04, 0x8A, 0x6D, 0x2A, 0xB7, 0x5D, 0x80, 0x01,
                       0x00, 0x01, 0x04, 0xFF, 0xFF, 0xFF, 0xFF, 0xA5, 0xF9, 0xA5, 0x00};
    CHECK(Bytes(image.begin(), image.begin() + 21) == header);
    CHECK(image[22] == 0x05);
    const auto chunks = nfc::WriteBufferPayloads(image);
    CHECK(chunks[0].size() == 0x50);
    CHECK(chunks[0][0] == 0 && chunks[0][2] == 0x4C && chunks[1][0] == 0x4C);
}

void TestStatus() {
    Bytes data(61, 0);
    const Bytes present{0x09, 0x00, 0x00, 0x00, 0x01, 0x01, 0x02, 0x00, 0x07,
                        0x04, 0x8A, 0x6D, 0x2A, 0xB7, 0x5D, 0x80};
    std::copy(present.begin(), present.end(), data.begin());
    nfc::Status status;
    CHECK(nfc::ParseStatus(data.data(), data.size(), status));
    CHECK(status.state == nfc::kTagPresent && status.protocol == nfc::kT2T);
    CHECK(status.uid == kUID);
    CHECK(!nfc::ParseStatus(data.data(), 12, status));   // UID cut off
    data[8] = 5;
    CHECK(!nfc::ParseStatus(data.data(), data.size(), status));

    const Bytes empty{0x07, 0x41};
    CHECK(nfc::ParseStatus(empty.data(), empty.size(), status));
    CHECK(status.state == nfc::kError && status.detail == nfc::kDetailNoTag);
    CHECK(!nfc::ParseStatus(empty.data(), 1, status));
}

// Eight 70-byte chunks and a 40-byte last one: the framing of a real read.
void TestChunkedRead() {
    const auto ranges = nfc::RangesForPages(135);
    Bytes memory = BlankTag(0x3E, 135);
    memory[200] = 0x5A;
    const Bytes source = ReaderBuffer(ranges, memory);
    CHECK(source.size() == 600);

    Bytes assembled;
    int chunks = 0;
    for (bool last = false; !last; chunks++) {
        const size_t offset = assembled.size();
        const size_t length = std::min<size_t>(70, source.size() - offset);
        Bytes wire{static_cast<uint8_t>(offset + length == source.size()),
                   static_cast<uint8_t>(length), 0};
        wire.insert(wire.end(), source.begin() + offset, source.begin() + offset + length);
        nfc::BufferChunk chunk;
        CHECK(nfc::ParseBufferChunk(wire.data(), wire.size(), chunk));
        CHECK(!nfc::ParseBufferChunk(wire.data(), wire.size() - 1, chunk));
        CHECK(nfc::ParseBufferChunk(wire.data(), wire.size(), chunk));
        assembled.insert(assembled.end(), chunk.data.begin(), chunk.data.end());
        last = chunk.last;
    }
    CHECK(chunks == 9);

    nfc::ReadResult result;
    CHECK(nfc::ParseReadBuffer(assembled, result));
    CHECK(result.memory == memory && result.uid == kUID && result.signature.empty());

    assembled.pop_back();
    CHECK(!nfc::ParseReadBuffer(assembled, result));
    CHECK(!nfc::ParseReadBuffer({}, result));
}

void TestChipSizes() {
    CHECK(nfc::ChipFromHeader(BlankTag(0x12, 45)).pages == 45);
    CHECK(nfc::ChipFromHeader(BlankTag(0x3E, 135)).pages == 135);
    CHECK(nfc::ChipFromHeader(BlankTag(0x6D, 231)).pages == 231);
    CHECK(nfc::ChipFromHeader(BlankTag(0x20, 68)).pages == 68);
    Bytes unformatted = BlankTag(0, 16);
    unformatted[12] = 0;
    CHECK(nfc::ChipFromHeader(unformatted).pages == 16);

    Bytes amiibo = BlankTag(0xFF, 135);
    amiibo[12] = 0xF1; amiibo[15] = 0xEE; amiibo[16] = 0xA5;
    CHECK(nfc::ChipFromHeader(amiibo).pages == 135);
    CHECK(nfc::LooksLikeAmiibo(amiibo) && !nfc::LooksLikeAmiibo(BlankTag(0x3E, 135)));

    const auto big = nfc::RangesForPages(231);
    CHECK(big.size() == 4 && big[3].first == 0xB4 && big[3].last == 0xE6);
    const auto header = nfc::RangesForPages(4);
    CHECK(header.size() == 1 && header[0].last == 3);
    CHECK(nfc::RangesForPages(300).back().last == 239);
}

void TestWriteGuards() {
    const Bytes user(8, 0x11);
    const Bytes good = BlankTag(0x3E, 135);
    CHECK(nfc::WriteBlockedReason(good, kUID, user).empty());
    CHECK(nfc::WriteBlockedReason(BlankTag(0x12, 45), kUID, user).empty());

    Bytes other = kUID;
    other[6] ^= 1;
    CHECK(!nfc::WriteBlockedReason(good, other, user).empty());
    CHECK(!nfc::WriteBlockedReason({}, kUID, user).empty());
    CHECK(!nfc::WriteBlockedReason(good, kUID, {}).empty());
    CHECK(!nfc::WriteBlockedReason(good, kUID, Bytes(7, 0)).empty());
    CHECK(nfc::WriteBlockedReason(good, kUID, Bytes(504, 0)).empty());
    CHECK(!nfc::WriteBlockedReason(good, kUID, Bytes(508, 0)).empty());

    auto blockedAt = [&](size_t index, uint8_t value) {
        Bytes tag = good;
        tag[index] = value;
        return !nfc::WriteBlockedReason(tag, kUID, user).empty();
    };
    CHECK(blockedAt(10, 0x01));       // static lock
    CHECK(blockedAt(15, 0x0F));       // read-only CC
    CHECK(blockedAt(12, 0xF1));       // Amiibo
    CHECK(blockedAt(520, 0x01));      // dynamic lock
    CHECK(blockedAt(527, 0x04));      // password from page 4
}

void TestWriteImageCoversEveryPage() {
    Bytes user(504);
    for (size_t i = 0; i < user.size(); i++) user[i] = static_cast<uint8_t>(i * 7);
    const Bytes image = nfc::WriteImage(nfc::TagFilter::Any, kUID, user);

    Bytes tag(540, 0);
    std::copy(image.begin() + 17, image.begin() + 21, tag.begin() + 16);
    size_t cursor = 22;
    for (int i = 0; i < image[21]; i++) {
        const size_t address = image[cursor] * 4u, length = image[cursor + 1];
        CHECK(address >= 20 && address + length <= 520);
        std::copy(image.begin() + cursor + 2, image.begin() + cursor + 2 + length,
                  tag.begin() + address);
        cursor += 2 + length;
    }
    CHECK(cursor == image.size());
    CHECK(Bytes(tag.begin() + 16, tag.begin() + 520) == user);

    Bytes joined;
    for (const auto &payload : nfc::WriteBufferPayloads(image)) {
        CHECK((payload[0] | payload[1] << 8) == static_cast<int>(joined.size()));
        CHECK(payload[2] == payload.size() - 4);
        joined.insert(joined.end(), payload.begin() + 4, payload.end());
    }
    CHECK(joined == image);
    CHECK(nfc::WriteImage(nfc::TagFilter::Any, kUID, Bytes(4, 1))[21] == 0);
    CHECK(nfc::WriteImage(nfc::TagFilter::Any, kUID, Bytes(3, 1)).empty());
}
}  // namespace

int main() {
    TestRequestsMatchCaptures();
    TestStatus();
    TestChunkedRead();
    TestChipSizes();
    TestWriteGuards();
    TestWriteImageCoversEveryPage();
    std::cout << "NFC protocol tests passed\n";
    return 0;
}
