#include "NFCReader.h"

#include <algorithm>
#include <cstdio>

namespace {
constexpr double kReplyTimeout = 3.0;
constexpr double kOperationPoll = 0.04;
constexpr double kIdlePoll = 0.20;
constexpr int kMaxOperationPolls = 60;
constexpr int kMaxStaleReads = 5;
// Poll rounds without the tag before a half-finished read is given up.
constexpr int kMissingRounds = 2;
// A tag in the field shows up within one or two status polls of a new round.
constexpr int kEmptyPolls = 4;
// The status can keep naming a tag that has left, so look again this often.
constexpr int kHeldPolls = 5;

std::string Format(const char *format, unsigned a, unsigned b = 0, unsigned c = 0) {
    char text[96];
    snprintf(text, sizeof(text), format, a, b, c);
    return text;
}
}  // namespace

void NFCReader::Start() {
    if (active()) return;
    uid_.clear();
    releasedUID_.clear();
    step_ = Step::Header;
    phase_ = Phase::Starting;
    Send(nfc::kStartPolling, nfc::StartPollingPayload());
}

void NFCReader::Stop() {
    if (!active()) return;
    AbandonWrite("Writing was cancelled.");
    phase_ = Phase::Off;
    pending_ = 0;
    if (send) send(nfc::kStopPolling, 0, {});
}

void NFCReader::Write(const Bytes &uid, const Bytes &user) {
    AbandonWrite("Replaced by a newer write.");
    writePending_ = true;
    verifying_ = false;
    writeFilter_ = nfc::TagFilter::Any;
    writeUID_ = uid;
    writeUser_ = user;
    // The tag is usually still on the stick from the read that chose it.
    releasedUID_.clear();
    uid_.clear();
    if (!active()) {
        Start();
    } else if (phase_ != Phase::WaitTag && phase_ != Phase::Starting) {
        Restart(Step::Header);
    }
}

void NFCReader::CancelWrite() {
    // Past staging the tag is being changed, so let that finish and verify.
    if (writePending_ && !verifying_ && phase_ != Phase::Stage && phase_ != Phase::Commit) {
        FinishWrite("Writing was cancelled.");
    }
}

void NFCReader::Send(uint8_t subcommand, const Bytes &payload, uint8_t marker) {
    pending_ = subcommand;
    watchdog_ = true;
    if (send) send(subcommand, marker, payload);
    if (wake) wake(kReplyTimeout);
}

void NFCReader::Schedule(double seconds) {
    pending_ = 0;
    watchdog_ = false;
    if (wake) wake(seconds);
}

void NFCReader::Restart(Step next) {
    step_ = next;
    phase_ = Phase::Stopping;
    Send(nfc::kStopPolling);
}

void NFCReader::OnTimer() {
    if (!active()) return;
    if (watchdog_) {
        Log("nfc.timeout", Format("subcommand=0x%02X", pending_));
        if (pending_ == nfc::kStopPolling) {
            phase_ = Phase::Starting;
            Send(nfc::kStartPolling, nfc::StartPollingPayload());
        } else if (phase_ == Phase::Stage || phase_ == Phase::Commit) {
            FinishWrite("The Joy-Con stopped answering during the write. Write the tag again.");
            Restart(Step::Header);
        } else {
            Restart(Step::Header);
        }
        return;
    }
    if (phase_ == Phase::Starting) {
        Send(nfc::kStartPolling, nfc::StartPollingPayload());
    } else {
        Send(nfc::kGetStatus);
    }
}

bool NFCReader::OnResponse(const uint8_t *frame, size_t length) {
    if (!active() || !frame || length < 8 || frame[0] != nfc::kCommand) return false;
    const uint8_t subcommand = frame[3];
    if (subcommand != pending_) return true;  // a late reply to a dropped request

    const bool accepted = frame[1] == 0x01;
    const uint8_t *data = frame + 8;
    const size_t dataLength = length - 8;
    if (!accepted) {
        Log("nfc.refused", Format("subcommand=0x%02X code=0x%02X", subcommand, frame[1]));
    }

    switch (subcommand) {
        case nfc::kStartPolling:
            if (!accepted) {
                Schedule(0.5);
                break;
            }
            phase_ = Phase::WaitTag;
            emptyPolls_ = 0;
            heldPolls_ = 0;
            Schedule(kOperationPoll);
            break;

        case nfc::kStopPolling:
            phase_ = Phase::Starting;
            Schedule(0.05);
            break;

        case nfc::kGetStatus: {
            nfc::Status status;
            if (!nfc::ParseStatus(data, dataLength, status)) {
                Schedule(kIdlePoll);
                break;
            }
            HandleStatus(status);
            break;
        }

        case nfc::kReadTag:
            if (!accepted) {
                StepFailed(0, "read refused");
                break;
            }
            phase_ = Phase::AwaitRead;
            polls_ = 0;
            Schedule(kOperationPoll);
            break;

        case nfc::kReadBuffer: {
            nfc::BufferChunk chunk;
            if (!accepted || !nfc::ParseBufferChunk(data, dataLength, chunk)) {
                StepFailed(0, "bad buffer chunk");
                break;
            }
            buffer_.insert(buffer_.end(), chunk.data.begin(), chunk.data.end());
            if (chunk.last || buffer_.size() >= nfc::kMaxReadBuffer) {
                FinishBuffer();
            } else {
                Send(nfc::kReadBuffer,
                     nfc::ReadBufferPayload(static_cast<uint16_t>(buffer_.size())), 1);
            }
            break;
        }

        case nfc::kWriteBuffer:
            if (!accepted) {
                // Nothing has reached the tag yet: staging fills a buffer.
                FinishWrite("The Joy-Con refused the data.");
                ReleaseTag();
                break;
            }
            if (nextChunk_ < writeChunks_.size()) {
                Send(nfc::kWriteBuffer, writeChunks_[nextChunk_++]);
            } else {
                Send(nfc::kCommitWrite);
            }
            break;

        case nfc::kCommitWrite:
            if (!accepted) {
                FinishWrite("The Joy-Con refused to write this tag.");
                ReleaseTag();
                break;
            }
            phase_ = Phase::Commit;
            polls_ = 0;
            Schedule(kOperationPoll);
            break;

        default:
            break;
    }
    return true;
}

void NFCReader::HandleStatus(const nfc::Status &status) {
    if (phase_ == Phase::WaitTag) {
        if (status.state == nfc::kTagPresent) {
            HandleTag(status);
        } else if (status.state == nfc::kError) {
            if (status.detail == nfc::kDetailNoTag) {
                releasedUID_.clear();
                // Between two steps of one read a tag can be briefly unseen.
                if (!uid_.empty() && ++missing_ >= kMissingRounds) {
                    if (verifying_) {
                        FinishWrite("The tag moved away before the write could be checked. Scan it again.");
                    } else {
                        Event e = MakeEvent(EventKind::Failed);
                        e.detail = status.detail;
                        e.message = "The tag moved away. Hold it still on the stick.";
                        if (event) event(e);
                    }
                    uid_.clear();
                    step_ = Step::Header;
                }
            } else {
                Log("nfc.pollError", Format("detail=0x%02X", status.detail));
            }
            // Either way this round is over; the reader is no longer looking.
            Restart(step_);
        } else {
            if (++emptyPolls_ >= kEmptyPolls) releasedUID_.clear();
            Schedule(kIdlePoll);
        }
        return;
    }

    if (phase_ == Phase::AwaitRead) {
        if (status.state == nfc::kReadDone) {
            phase_ = Phase::Drain;
            buffer_.clear();
            Send(nfc::kReadBuffer, nfc::ReadBufferPayload(0), 1);
        } else if (status.state == nfc::kError) {
            StepFailed(status.detail, "read error");
        } else if (++polls_ > kMaxOperationPolls) {
            StepFailed(0, "read timed out");
        } else {
            Schedule(kOperationPoll);
        }
        return;
    }

    if (phase_ == Phase::Commit) {
        if (status.state == nfc::kWriteDone) {
            verifying_ = true;
            Restart(Step::Header);
        } else if (status.state == nfc::kError) {
            FinishWrite("The write did not finish. Write the tag again before using it.", status.detail);
            ReleaseTag();
        } else if (++polls_ > kMaxOperationPolls) {
            FinishWrite("The write timed out. Write the tag again before using it.");
            ReleaseTag();
        } else {
            Schedule(kOperationPoll);
        }
        return;
    }
    Schedule(kIdlePoll);
}

void NFCReader::HandleTag(const nfc::Status &status) {
    missing_ = 0;
    if (status.uid == releasedUID_) {
        if (++heldPolls_ >= kHeldPolls) {
            Restart(Step::Header);
        } else {
            Schedule(kIdlePoll);
        }
        return;
    }
    releasedUID_.clear();
    if (status.uid != uid_) {
        if (verifying_) {
            FinishWrite("A different tag was presented before the write could be checked.");
        }
        uid_ = status.uid;
        protocol_ = status.protocol;
        step_ = Step::Header;
        chip_ = {"", 0, 0};
        header_.clear();
        memory_.clear();
        signature_.clear();
        Log("nfc.tagDetected", Format("protocol=0x%02X technology=0x%02X interface=0x%02X",
                                      status.protocol, status.technology, status.rfInterface));
        Event e = MakeEvent(EventKind::Detected);
        e.message = "Tag detected; reading";
        if (event) event(e);
    }
    if (protocol_ != nfc::kT2T) {
        if (writePending_) FinishWrite("Only NTAG and Ultralight tags can be written.");
        Event e = MakeEvent(EventKind::Identified);
        e.chip = nfc::ProtocolName(protocol_);
        e.message = "The Joy-Con can identify this card but not read its memory.";
        if (event) event(e);
        ReleaseTag();
        return;
    }
    BeginStep(step_);
}

void NFCReader::BeginStep(Step step) {
    step_ = step;
    nfc::TagFilter filter = nfc::TagFilter::Any;
    Bytes uid;
    switch (step) {
        case Step::Header:
            ranges_ = nfc::RangesForPages(4);
            break;
        case Step::Full:
            ranges_ = nfc::RangesForPages(chip_.pages);
            break;
        case Step::UserArea:
            ranges_ = nfc::RangesForPages(static_cast<uint16_t>(4 + chip_.userPages));
            break;
        case Step::Legacy:
            // Exactly what a console sends for an Amiibo.
            ranges_ = nfc::RangesForPages(135);
            filter = nfc::TagFilter::Ntag215;
            break;
        case Step::PrepareWrite:
            // Naming the UID selects the tag for writing.
            ranges_ = {{3, 3}};
            filter = writeFilter_;
            uid = uid_;
            break;
    }
    staleReads_ = 0;
    Send(nfc::kReadTag, nfc::ReadTagPayload(filter, ranges_, uid));
}

void NFCReader::StepFailed(uint8_t detail, const char *why) {
    Log("nfc.stepFailed", std::string(why) + Format(" step=%u detail=0x%02X",
                                                    static_cast<unsigned>(step_), detail));
    switch (step_) {
        case Step::Header:
            Restart(Step::Legacy);
            return;
        case Step::Full:
            // Password-protected configuration pages fail the whole request.
            Restart(Step::UserArea);
            return;
        case Step::UserArea:
            memory_ = header_;
            Publish(true);
            return;
        case Step::PrepareWrite:
            if (writeFilter_ == nfc::TagFilter::Any) {
                writeFilter_ = nfc::TagFilter::Ntag215;
                Restart(Step::PrepareWrite);
                return;
            }
            FinishWrite("The Joy-Con could not select this tag for writing.", detail);
            ReleaseTag();
            return;
        case Step::Legacy: {
            if (verifying_) {
                FinishWrite("The tag could not be read back after writing.", detail);
            } else if (writePending_) {
                FinishWrite("The tag could not be read, so nothing was written.", detail);
            }
            Event e = MakeEvent(EventKind::Failed);
            e.detail = detail;
            e.message = "The tag was detected but could not be read. Hold it still on the stick.";
            if (event) event(e);
            ReleaseTag();
            return;
        }
    }
}

void NFCReader::FinishBuffer() {
    nfc::ReadResult result;
    const bool parsed = nfc::ParseReadBuffer(buffer_, result);
    const bool matches = parsed && result.uid == uid_ && result.ranges.size() == ranges_.size()
        && std::equal(ranges_.begin(), ranges_.end(), result.ranges.begin(),
                      [](nfc::PageRange a, nfc::PageRange b) {
                          return a.first == b.first && a.last == b.last;
                      });
    if (!matches) {
        // The buffer can still hold the previous operation's answer.
        if (++staleReads_ <= kMaxStaleReads) {
            phase_ = Phase::AwaitRead;
            Schedule(kOperationPoll);
        } else {
            StepFailed(0, parsed ? "answer for another request" : "malformed answer");
        }
        return;
    }
    if (!result.signature.empty()) signature_ = result.signature;

    switch (step_) {
        case Step::Header:
            header_ = result.memory;
            chip_ = nfc::ChipFromHeader(header_);
            BeginStep(Step::Full);
            return;
        case Step::PrepareWrite: {
            writeChunks_ = nfc::WriteBufferPayloads(
                nfc::WriteImage(writeFilter_, uid_, writeUser_));
            nextChunk_ = 0;
            phase_ = Phase::Stage;
            Send(nfc::kWriteBuffer, writeChunks_[nextChunk_++]);
            return;
        }
        case Step::Legacy:
            chip_ = nfc::ChipFromHeader(result.memory);
            memory_ = result.memory;
            Publish(false);
            return;
        case Step::Full:
        case Step::UserArea:
            memory_ = result.memory;
            Publish(step_ == Step::UserArea);
            return;
    }
}

void NFCReader::Publish(bool partial) {
    if (verifying_) {
        const bool same = memory_.size() >= 16 + writeUser_.size()
            && std::equal(writeUser_.begin(), writeUser_.end(), memory_.begin() + 16);
        FinishWrite(same ? "" : "The tag does not match what was written. Write it again.");
    } else if (writePending_) {
        const std::string blocked = partial
            ? "Part of this tag is protected."
            : nfc::WriteBlockedReason(memory_, writeUID_, writeUser_);
        if (blocked.empty()) {
            BeginStep(Step::PrepareWrite);
            return;
        }
        FinishWrite(blocked);
    }
    Event e = MakeEvent(EventKind::Read);
    e.partial = partial;
    e.message = partial ? "Read; some pages are protected" : "Read complete";
    if (event) event(e);
    ReleaseTag();
}

void NFCReader::AbandonWrite(const char *why) {
    if (!writePending_) return;
    // From here on the tag may already hold some or all of the new data.
    const bool committed = pending_ == nfc::kCommitWrite || phase_ == Phase::Commit || verifying_;
    FinishWrite(committed ? "Stopped before the write could be checked. Scan the tag again." : why);
}

void NFCReader::FinishWrite(const std::string &failure, uint8_t detail) {
    Event e = MakeEvent(failure.empty() ? EventKind::Written : EventKind::WriteFailed);
    e.uid = writeUID_;
    e.detail = detail;
    e.message = failure.empty() ? "Written and checked" : failure;
    writePending_ = false;
    verifying_ = false;
    writeUID_.clear();
    writeUser_.clear();
    writeChunks_.clear();
    if (event) event(e);
}

void NFCReader::ReleaseTag() {
    releasedUID_ = uid_;
    uid_.clear();
    Restart(Step::Header);
}

NFCReader::Event NFCReader::MakeEvent(EventKind kind) const {
    Event e;
    e.kind = kind;
    e.protocol = protocol_;
    e.chip = chip_.name;
    e.uid = uid_;
    e.memory = memory_;
    e.signature = signature_;
    return e;
}

void NFCReader::Log(const char *phase, const std::string &detail) const {
    if (log) log(phase, detail);
}
