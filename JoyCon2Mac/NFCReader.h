#pragma once

#include <functional>
#include <string>
#include <vector>

#include "NFCProtocol.h"

// Drives the Joy-Con 2 reader through scan, read and write. It only sees
// command frames and a timer, so the tests can run it against a fake tag.
//
// One request is outstanding at a time. Every request arms a watchdog, so a
// lost reply restarts polling instead of leaving the scan stuck.
class NFCReader {
public:
    using Bytes = std::vector<uint8_t>;

    enum class EventKind {
        Detected,    // a tag arrived; a read follows
        Read,        // memory holds the tag's contents
        Failed,      // the tag could not be read
        Identified,  // a kind of tag whose memory the reader cannot return
        Written,     // written, read back and compared
        WriteFailed,
    };

    struct Event {
        EventKind kind = EventKind::Detected;
        uint8_t protocol = 0;
        uint8_t detail = 0;     // the reader's error code, if it gave one
        bool partial = false;   // only the pages in `memory` were readable
        std::string chip;
        std::string message;
        Bytes uid;
        Bytes memory;
        Bytes signature;
    };

    // Sends command 0x01 with this subcommand, transport marker and payload.
    std::function<void(uint8_t subcommand, uint8_t marker, const Bytes &payload)> send;
    // Calls OnTimer once after this many seconds. Replaces any earlier request.
    std::function<void(double seconds)> wake;
    std::function<void(const Event &)> event;
    std::function<void(const char *phase, const std::string &detail)> log;

    void Start();
    void Stop();
    bool active() const { return phase_ != Phase::Off; }

    // Writes `user` from page 4 of the tag with this UID, once it is presented.
    void Write(const Bytes &uid, const Bytes &user);
    void CancelWrite();

    // `frame` is a whole reply, header included. False if it is not ours.
    bool OnResponse(const uint8_t *frame, size_t length);
    void OnTimer();

private:
    enum class Phase { Off, Starting, WaitTag, AwaitRead, Drain, Stage, Commit, Stopping };
    enum class Step { Header, Full, UserArea, Legacy, PrepareWrite };

    void Send(uint8_t subcommand, const Bytes &payload = {}, uint8_t marker = 0);
    void Schedule(double seconds);
    void Restart(Step next);
    void BeginStep(Step step);
    void HandleStatus(const nfc::Status &status);
    void HandleTag(const nfc::Status &status);
    void StepFailed(uint8_t detail, const char *why);
    void FinishBuffer();
    void Publish(bool partial);
    void AbandonWrite(const char *why);
    void FinishWrite(const std::string &failure, uint8_t detail = 0);
    void ReleaseTag();
    Event MakeEvent(EventKind kind) const;
    void Log(const char *phase, const std::string &detail) const;

    Phase phase_ = Phase::Off;
    Step step_ = Step::Header;
    bool watchdog_ = false;
    uint8_t pending_ = 0;
    int polls_ = 0;
    int staleReads_ = 0;
    int missing_ = 0;
    int emptyPolls_ = 0;
    int heldPolls_ = 0;

    Bytes uid_;
    Bytes releasedUID_;  // already handled; ignored until it leaves the field
    uint8_t protocol_ = 0;
    nfc::Chip chip_{"", 0, 0};
    std::vector<nfc::PageRange> ranges_;
    Bytes buffer_;
    Bytes header_;
    Bytes memory_;
    Bytes signature_;

    bool writePending_ = false;
    bool verifying_ = false;
    nfc::TagFilter writeFilter_ = nfc::TagFilter::Any;
    Bytes writeUID_;
    Bytes writeUser_;
    std::vector<Bytes> writeChunks_;
    size_t nextChunk_ = 0;
};
