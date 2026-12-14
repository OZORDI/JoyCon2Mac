#ifndef TELEMETRY_STREAM_H
#define TELEMETRY_STREAM_H

#include <cstddef>
#include <cstdint>
#include <deque>
#include <mutex>
#include <string>

// Line-oriented output to the GUI that never blocks the caller.
//
// The destination is a FIFO whose reader (the GUI) is free to fall behind:
// App Nap, a busy main thread, a debugger. The daemon's input path writes to
// it on every packet, so a blocking write there froze controller input for as
// long as the reader was stalled. This class opens the destination
// non-blocking and keeps a small bounded queue instead.
//
//  - `droppable` lines are high-rate snapshots (controller state). If the
//    reader is behind they are discarded rather than queued: a stale snapshot
//    is worthless and the next one is 33 ms away.
//  - Other lines (status, NFC, errors) are queued up to the byte limit; past
//    that the oldest are shed.
//  - A line is never split or interleaved: once part of a line is in the pipe
//    the rest of it goes next, whatever else is queued or dropped.
//
// Thread-safe.
class TelemetryStream {
public:
    explicit TelemetryStream(size_t queueLimitBytes = 512 * 1024);
    ~TelemetryStream();

    TelemetryStream(const TelemetryStream&) = delete;
    TelemetryStream& operator=(const TelemetryStream&) = delete;

    void setPath(const std::string& path);
    bool hasPath();

    // Queues `line` (a newline is appended) and writes whatever the
    // destination will take right now.
    void emit(const std::string& line, bool droppable);
    // Writes whatever the destination will take right now.
    void flush();
    void close();

    uint64_t droppedLines();
    size_t queuedBytes();

private:
    bool openLocked();
    void drainLocked();
    void resetQueueLocked();

    std::mutex mutex_;
    std::string path_;
    int fd_ = -1;
    std::deque<std::string> queue_;   // complete lines, '\n' included
    size_t queueBytes_ = 0;
    size_t headOffset_ = 0;           // bytes of queue_.front() already written
    size_t queueLimitBytes_;
    uint64_t droppedLines_ = 0;
    uint64_t lastOpenAttemptNs_ = 0;
};

#endif // TELEMETRY_STREAM_H
