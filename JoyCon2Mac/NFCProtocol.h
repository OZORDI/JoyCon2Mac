#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

// Joy-Con 2 NFC, command 0x01. Pure byte handling: no Bluetooth, no timers.
//
// The reader is an NXP PN7160. The controller firmware wraps it in a small
// command set, and most of the payload layouts carried over from the original
// Joy-Con. docs/nfc-protocol.md lists where each layout comes from and which
// parts were checked on real hardware.
namespace nfc {

constexpr uint8_t kCommand = 0x01;

enum Subcommand : uint8_t {
    kStartPolling = 0x03,
    kStopPolling = 0x04,
    kGetStatus = 0x05,
    kReadTag = 0x06,
    kCommitWrite = 0x08,
    kWriteBuffer = 0x14,
    kReadBuffer = 0x15,
};

// Status byte 0. The values match the original Joy-Con's NFC states.
enum State : uint8_t {
    kIdle = 0x00,
    kPolling = 0x01,  // ends in kError/kDetailNoTag after the poll timeout
    kReadDone = 0x04,
    kWriteDone = 0x05,
    kError = 0x07,
    kTagPresent = 0x09,
};

// Status byte 1 while the state is kError and no tag is in the field.
constexpr uint8_t kDetailNoTag = 0x41;

constexpr size_t kReadPrefixLength = 60;
constexpr size_t kPageSize = 4;
// The console never reads past this much buffer for one operation.
constexpr size_t kMaxReadBuffer = 1050;
constexpr size_t kWriteChunkLength = 76;

struct PageRange {
    uint8_t first;
    uint8_t last;
};

// The tag-type byte of the read request.
enum class TagFilter : uint8_t {
    Any = 0x00,
    Ntag215 = 0x01,
};

struct Status {
    uint8_t state = 0;
    uint8_t detail = 0;
    // The PN7160's RF_INTF_ACTIVATED_NTF fields, passed through unchanged.
    uint8_t rfInterface = 0;
    uint8_t protocol = 0;
    uint8_t technology = 0;
    std::vector<uint8_t> uid;
};

struct BufferChunk {
    bool last = false;
    std::vector<uint8_t> data;
};

struct ReadResult {
    std::vector<uint8_t> uid;
    std::vector<uint8_t> signature;  // empty when the tag did not supply one
    std::vector<PageRange> ranges;
    std::vector<uint8_t> memory;
};

struct Chip {
    const char *name;
    uint16_t pages;         // everything readable, configuration included
    uint16_t userPages;     // from page 4
};

// NCI protocol numbers. MIFARE Classic is not in the standard: the Joy-Con 2
// reports 0x90 for it (seen on hardware), and NXP's own documents use 0x80.
enum Protocol : uint8_t {
    kT1T = 0x01,
    kT2T = 0x02,
    kT3T = 0x03,
    kIsoDep = 0x04,
    kNfcDep = 0x05,
    kT5T = 0x06,
    kMifareClassicNXP = 0x80,
    kMifareClassic = 0x90,
};

const char *ProtocolName(uint8_t protocol);

std::vector<uint8_t> StartPollingPayload(uint8_t mode = 0);
std::vector<uint8_t> ReadTagPayload(TagFilter filter,
                                    const std::vector<PageRange> &ranges,
                                    const std::vector<uint8_t> &uid = {});
std::vector<uint8_t> ReadBufferPayload(uint16_t offset);

// These take the bytes after the eight-byte command header.
bool ParseStatus(const uint8_t *data, size_t length, Status &out);
bool ParseBufferChunk(const uint8_t *data, size_t length, BufferChunk &out);
bool ParseReadBuffer(const std::vector<uint8_t> &buffer, ReadResult &out);

// Pages are requested in blocks of at most 60, the size the console uses.
std::vector<PageRange> RangesForPages(uint16_t pages);

// Picks the memory size from pages 0-3. A Type 2 tag that is not NDEF
// formatted reports no size, so it is treated as the smallest one.
Chip ChipFromHeader(const std::vector<uint8_t> &header);
bool HeaderIsConsistent(const std::vector<uint8_t> &header, const std::vector<uint8_t> &uid);

// True for a tag that carries (or once carried) Amiibo data.
bool LooksLikeAmiibo(const std::vector<uint8_t> &memory);

// Writing. `user` is the new content from page 4 onwards.
//
// Page 4 goes out separately: the reader sets it to FF FF FF FF first and to
// its real value last, so an interrupted write never looks like a valid tag.
//
// Returns an empty string when the write is safe, or the reason it is not.
std::string WriteBlockedReason(const std::vector<uint8_t> &memory,
                               const std::vector<uint8_t> &expectedUID,
                               const std::vector<uint8_t> &user);
std::vector<uint8_t> WriteImage(TagFilter filter,
                                const std::vector<uint8_t> &uid,
                                const std::vector<uint8_t> &user);
std::vector<std::vector<uint8_t>> WriteBufferPayloads(const std::vector<uint8_t> &image);

}  // namespace nfc
