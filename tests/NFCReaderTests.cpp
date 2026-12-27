#include "NFCReader.h"

#include <cstdlib>
#include <deque>
#include <iostream>

using Bytes = std::vector<uint8_t>;
using Kind = NFCReader::EventKind;

#define CHECK(condition)                                                          \
    do {                                                                          \
        if (!(condition)) {                                                       \
            std::cerr << __FILE__ << ":" << __LINE__ << " failed: " #condition "\n"; \
            std::exit(1);                                                         \
        }                                                                         \
    } while (0)

namespace {
Bytes MakeTag(uint8_t size, size_t pages, uint8_t serial = 0x80) {
    Bytes tag(pages * 4, 0);
    const Bytes uid{0x04, 0x8A, 0x6D, 0x2A, 0xB7, 0x5D, serial};
    tag[0] = uid[0]; tag[1] = uid[1]; tag[2] = uid[2];
    tag[3] = 0x88 ^ uid[0] ^ uid[1] ^ uid[2];
    for (size_t i = 0; i < 4; i++) tag[4 + i] = uid[3 + i];
    tag[8] = uid[3] ^ uid[4] ^ uid[5] ^ uid[6];
    tag[12] = 0xE1; tag[13] = 0x10; tag[14] = size;
    if (pages > 16) tag[(pages - 4) * 4 + 3] = 0xFF;
    return tag;
}
Bytes UIDOf(const Bytes &tag) {
    return {tag[0], tag[1], tag[2], tag[4], tag[5], tag[6], tag[7]};
}

// A controller with one tag on the stick, answering like the captures.
struct FakeJoyCon {
    NFCReader reader;
    std::vector<NFCReader::Event> events;
    std::deque<Bytes> replies;
    bool timerArmed = false;

    Bytes tag;                    // empty: nothing on the stick
    uint8_t protocol = nfc::kT2T;
    size_t readablePages = 999;   // pages past this fail the read
    bool onlyNtagFilter = false;  // refuses TagFilter::Any
    bool corruptWrites = false;
    int dropReplies = 0;
    std::function<void(uint8_t)> beforeReply;

    uint8_t state = 0, detail = 0;
    Bytes buffer, staged, seenUID;
    int commits = 0, polls = 0;

    FakeJoyCon() {
        reader.send = [this](uint8_t sub, uint8_t, const Bytes &p) { Handle(sub, p); };
        reader.wake = [this](double) { timerArmed = true; };
        reader.event = [this](const NFCReader::Event &e) { events.push_back(e); };
    }

    void Reply(uint8_t sub, const Bytes &data = {}, uint8_t code = 0x01) {
        if (dropReplies > 0) { dropReplies--; return; }
        Bytes frame{0x01, code, 0x00, sub, 0x00, 0xF8, 0x00, 0x00};
        frame.insert(frame.end(), data.begin(), data.end());
        replies.push_back(frame);
    }

    void Handle(uint8_t sub, const Bytes &p) {
        if (beforeReply) beforeReply(sub);
        switch (sub) {
            case nfc::kStartPolling: state = nfc::kPolling; polls = 0; Reply(sub); break;
            case nfc::kStopPolling: state = nfc::kIdle; Reply(sub); break;
            case nfc::kGetStatus: {
                Bytes data(61, 0);
                // As on hardware: polling runs out and stays that way, and a
                // tag that was found stays in the status after it has left.
                if (state == nfc::kPolling) {
                    detail = 0;
                    if (!tag.empty()) {
                        state = nfc::kTagPresent;
                        seenUID = UIDOf(tag);
                    } else if (++polls >= 5) {
                        state = nfc::kError;
                        detail = nfc::kDetailNoTag;
                    }
                }
                data[0] = state; data[1] = detail;
                if (state == nfc::kTagPresent) {
                    const Bytes uid = seenUID;
                    data[4] = 1; data[5] = 1; data[6] = protocol; data[8] = 7;
                    std::copy(uid.begin(), uid.end(), data.begin() + 9);
                }
                Reply(sub, data);
                break;
            }
            case nfc::kReadTag: Read(p); Reply(sub); break;
            case nfc::kReadBuffer: {
                const size_t offset = p[0] | p[1] << 8;
                const size_t length = std::min<size_t>(70, buffer.size() - offset);
                Bytes data{static_cast<uint8_t>(offset + length == buffer.size()),
                           static_cast<uint8_t>(length), 0};
                data.insert(data.end(), buffer.begin() + offset, buffer.begin() + offset + length);
                Reply(sub, data);
                break;
            }
            case nfc::kWriteBuffer: {
                const size_t offset = p[0] | p[1] << 8;
                CHECK(offset == (offset == 0 ? 0 : staged.size()));
                if (offset == 0) staged.clear();
                staged.insert(staged.end(), p.begin() + 4, p.end());
                Reply(sub);
                break;
            }
            case nfc::kCommitWrite: Commit(); Reply(sub); break;
            default: CHECK(false);
        }
    }

    void Read(const Bytes &p) {
        const bool any = p[9] == 0;
        state = nfc::kError;
        detail = 0x48;
        if (tag.empty()) { detail = nfc::kDetailNoTag; return; }
        if (any && onlyNtagFilter) return;
        Bytes out(nfc::kReadPrefixLength, 0);
        const Bytes uid = UIDOf(tag);
        out[0] = 0x04; out[4] = 1; out[5] = 2; out[7] = 7;
        std::copy(uid.begin(), uid.end(), out.begin() + 8);
        std::copy(p.begin() + 10, p.begin() + 19, out.begin() + 51);
        for (int i = 0; i < p[10]; i++) {
            const size_t first = p[11 + i * 2], last = p[12 + i * 2];
            if (last >= readablePages || (last + 1) * 4 > tag.size()) return;
            out.insert(out.end(), tag.begin() + first * 4, tag.begin() + (last + 1) * 4);
        }
        buffer = out;
        state = nfc::kReadDone;
        detail = 0;
    }

    void Commit() {
        commits++;
        if (tag.empty()) { state = nfc::kError; detail = nfc::kDetailNoTag; return; }
        const Bytes uid = UIDOf(tag);
        CHECK(std::equal(uid.begin(), uid.end(), staged.begin() + 2));
        std::copy(staged.begin() + 17, staged.begin() + 21, tag.begin() + 16);
        size_t cursor = 22;
        for (int i = 0; i < staged[21]; i++) {
            std::copy(staged.begin() + cursor + 2, staged.begin() + cursor + 2 + staged[cursor + 1],
                      tag.begin() + staged[cursor] * 4);
            cursor += 2 + staged[cursor + 1];
        }
        if (corruptWrites) tag[20] ^= 1;
        state = nfc::kWriteDone;
        detail = 0;
    }

    void Run(int steps) {
        for (int i = 0; i < steps; i++) {
            if (!replies.empty()) {
                const Bytes frame = replies.front();
                replies.pop_front();
                reader.OnResponse(frame.data(), frame.size());
            } else if (timerArmed) {
                timerArmed = false;
                reader.OnTimer();
            } else {
                CHECK(!reader.active());  // stuck: nothing would ever happen again
                return;
            }
        }
    }

    int Count(Kind kind) const {
        int count = 0;
        for (const auto &e : events) count += e.kind == kind;
        return count;
    }
    const NFCReader::Event &Last(Kind kind) const {
        for (auto it = events.rbegin(); it != events.rend(); ++it) if (it->kind == kind) return *it;
        CHECK(false);
        std::abort();
    }
};

void TestReadsEveryNtagSize() {
    for (auto [size, pages, name] : {std::tuple{0x12, 45, "NTAG213"}, {0x3E, 135, "NTAG215"},
                                     {0x6D, 231, "NTAG216"}, {0x06, 16, "MIFARE Ultralight"}}) {
        FakeJoyCon joycon;
        joycon.tag = MakeTag(static_cast<uint8_t>(size), pages);
        joycon.reader.Start();
        joycon.Run(200);
        CHECK(joycon.Count(Kind::Detected) == 1 && joycon.Count(Kind::Read) == 1);
        const auto &e = joycon.Last(Kind::Read);
        CHECK(e.memory == joycon.tag && e.chip == name && !e.partial);
    }
}

void TestReadsAgainOnlyAfterRemoval() {
    FakeJoyCon joycon;
    const Bytes tag = MakeTag(0x12, 45);
    joycon.reader.Start();
    joycon.Run(50);
    CHECK(joycon.events.empty());
    joycon.tag = tag;
    joycon.Run(300);
    CHECK(joycon.Count(Kind::Read) == 1);
    joycon.tag.clear();
    joycon.Run(50);
    joycon.tag = tag;
    joycon.Run(200);
    CHECK(joycon.Count(Kind::Read) == 2);
    joycon.tag = MakeTag(0x12, 45, 0x81);  // swapped without a gap
    joycon.Run(200);
    CHECK(joycon.Count(Kind::Read) == 3 && joycon.Count(Kind::Failed) == 0);
    joycon.Run(400);  // left lying on the stick
    CHECK(joycon.Count(Kind::Read) == 3);
    joycon.reader.Stop();
    joycon.Run(20);
    CHECK(!joycon.reader.active());
}

void TestFallbacks() {
    FakeJoyCon protectedConfig;
    protectedConfig.tag = MakeTag(0x12, 45);
    protectedConfig.readablePages = 41;
    protectedConfig.reader.Start();
    protectedConfig.Run(200);
    CHECK(protectedConfig.Last(Kind::Read).partial);
    CHECK(protectedConfig.Last(Kind::Read).memory.size() == 160);

    FakeJoyCon amiiboOnly;
    amiiboOnly.tag = MakeTag(0x3E, 135);
    amiiboOnly.onlyNtagFilter = true;
    amiiboOnly.reader.Start();
    amiiboOnly.Run(200);
    CHECK(amiiboOnly.Last(Kind::Read).memory == amiiboOnly.tag);

    FakeJoyCon unreadable;
    unreadable.tag = MakeTag(0x12, 45);
    unreadable.readablePages = 0;
    unreadable.reader.Start();
    unreadable.Run(400);
    CHECK(unreadable.Count(Kind::Failed) == 1 && unreadable.Last(Kind::Failed).detail == 0x48);

    FakeJoyCon felica;
    felica.tag = MakeTag(0, 16);
    felica.protocol = nfc::kT3T;
    felica.reader.Start();
    felica.Run(200);
    CHECK(felica.Count(Kind::Identified) == 1 && felica.Count(Kind::Read) == 0);

    // The status a Joy-Con 2 (R) gave for a MIFARE Classic card, UID changed.
    NFCReader reader;
    std::vector<NFCReader::Event> events;
    int reads = 0;
    reader.event = [&](const NFCReader::Event &e) { events.push_back(e); };
    reader.send = [&](uint8_t sub, uint8_t, const Bytes &) { reads += sub == nfc::kReadTag; };
    reader.Start();
    const Bytes started{0x01, 0x01, 0x00, 0x03, 0x10, 0x78, 0x00, 0x00};
    reader.OnResponse(started.data(), started.size());
    reader.OnTimer();
    Bytes classic{0x01, 0x01, 0x00, 0x05, 0x10, 0x78, 0x00, 0x00,
                  0x09, 0x00, 0x00, 0x00, 0x01, 0x01, 0x90, 0x00, 0x04, 0x11, 0x22, 0x33, 0x44};
    classic.resize(69, 0);
    reader.OnResponse(classic.data(), classic.size());
    CHECK(events.size() == 2 && events[1].kind == Kind::Identified && reads == 0);
    CHECK(events[1].chip == "MIFARE Classic" && events[1].uid == (Bytes{0x11, 0x22, 0x33, 0x44}));
}

void TestLostRepliesRecover() {
    FakeJoyCon joycon;
    joycon.tag = MakeTag(0x3E, 135);
    joycon.reader.Start();
    joycon.Run(12);
    joycon.dropReplies = 3;
    joycon.Run(400);
    CHECK(joycon.Count(Kind::Read) == 1);

    FakeJoyCon moved;
    moved.tag = MakeTag(0x3E, 135);
    int reads = 0;
    moved.beforeReply = [&](uint8_t sub) {
        if (sub == nfc::kReadTag && ++reads == 2) moved.tag.clear();
    };
    moved.reader.Start();
    moved.Run(400);
    CHECK(moved.Count(Kind::Failed) == 1 && moved.Count(Kind::Read) == 0);
}

void TestWrite() {
    Bytes user(48);
    for (size_t i = 0; i < user.size(); i++) user[i] = static_cast<uint8_t>(i + 1);

    FakeJoyCon joycon;
    joycon.tag = MakeTag(0x3E, 135);
    const Bytes uid = UIDOf(joycon.tag);
    joycon.reader.Start();
    joycon.Run(200);
    joycon.reader.Write(uid, user);
    joycon.Run(400);
    CHECK(joycon.commits == 1 && joycon.Count(Kind::Written) == 1);
    CHECK(Bytes(joycon.tag.begin() + 16, joycon.tag.begin() + 64) == user);
    CHECK(joycon.Last(Kind::Read).memory == joycon.tag);  // the read-back is shown

    FakeJoyCon fallback;
    fallback.tag = MakeTag(0x3E, 135);
    fallback.beforeReply = [&](uint8_t) {};
    fallback.reader.Write(uid, user);  // starts the reader itself
    fallback.Run(400);
    CHECK(fallback.commits == 1 && fallback.Count(Kind::Written) == 1);

    FakeJoyCon corrupt;
    corrupt.tag = MakeTag(0x3E, 135);
    corrupt.corruptWrites = true;
    corrupt.reader.Write(uid, user);
    corrupt.Run(400);
    CHECK(corrupt.Count(Kind::Written) == 0 && corrupt.Count(Kind::WriteFailed) == 1);
}

void TestWriteNeverTouchesTheWrongTag() {
    const Bytes user(8, 0x22);
    auto attempt = [&](Bytes tag, const Bytes &uid) {
        FakeJoyCon joycon;
        joycon.tag = tag;
        joycon.reader.Write(uid, user);
        joycon.Run(400);
        CHECK(joycon.commits == 0 && joycon.tag == tag);
        CHECK(joycon.Count(Kind::WriteFailed) == 1);
    };
    const Bytes good = MakeTag(0x3E, 135);
    attempt(MakeTag(0x3E, 135, 0x81), UIDOf(good));
    Bytes locked = good;
    locked[10] = 1;
    attempt(locked, UIDOf(good));
    Bytes amiibo = good;
    amiibo[12] = 0xF1; amiibo[14] = 0xFF; amiibo[15] = 0xEE; amiibo[16] = 0xA5;
    attempt(amiibo, UIDOf(good));

    // Cancelled while waiting for the tag.
    FakeJoyCon cancelled;
    cancelled.reader.Write(UIDOf(good), user);
    cancelled.Run(40);
    cancelled.reader.CancelWrite();
    cancelled.tag = good;
    cancelled.Run(300);
    CHECK(cancelled.commits == 0 && cancelled.Count(Kind::WriteFailed) == 1);

    // Stopping once the write has been sent must not call it cancelled.
    FakeJoyCon stopped;
    stopped.tag = good;
    stopped.reader.Write(UIDOf(good), user);
    for (int i = 0; i < 400 && stopped.commits == 0; i++) stopped.Run(1);
    CHECK(stopped.commits == 1);
    stopped.reader.Stop();
    CHECK(stopped.Last(Kind::WriteFailed).message.find("Scan the tag again") != std::string::npos);

    // Pulled away at the moment of the write.
    FakeJoyCon pulled;
    pulled.tag = good;
    pulled.beforeReply = [&](uint8_t sub) { if (sub == nfc::kCommitWrite) pulled.tag.clear(); };
    pulled.reader.Write(UIDOf(good), user);
    pulled.Run(400);
    CHECK(pulled.Count(Kind::WriteFailed) == 1 && pulled.Count(Kind::Written) == 0);
}
}  // namespace

int main() {
    TestReadsEveryNtagSize();
    TestReadsAgainOnlyAfterRemoval();
    TestFallbacks();
    TestLostRepliesRecover();
    TestWrite();
    TestWriteNeverTouchesTheWrongTag();
    std::cout << "NFC reader tests passed\n";
    return 0;
}
