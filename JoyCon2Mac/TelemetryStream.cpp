#include "TelemetryStream.h"

#include <cerrno>
#include <fcntl.h>
#include <time.h>
#include <unistd.h>

namespace {
const uint64_t kReopenIntervalNs = 1000000000ULL;
}

TelemetryStream::TelemetryStream(size_t queueLimitBytes) : queueLimitBytes_(queueLimitBytes) {}

TelemetryStream::~TelemetryStream() {
    close();
}

void TelemetryStream::setPath(const std::string& path) {
    std::lock_guard<std::mutex> lock(mutex_);
    path_ = path;
    lastOpenAttemptNs_ = 0;
}

bool TelemetryStream::hasPath() {
    std::lock_guard<std::mutex> lock(mutex_);
    return !path_.empty();
}

bool TelemetryStream::openLocked() {
    if (fd_ >= 0) return true;
    if (path_.empty()) return false;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (lastOpenAttemptNs_ != 0 && now - lastOpenAttemptNs_ < kReopenIntervalNs) return false;
    lastOpenAttemptNs_ = now;
    // O_NONBLOCK: opening a FIFO for writing fails with ENXIO instead of
    // hanging when no reader exists yet, and write() returns EAGAIN instead
    // of parking the calling thread when the pipe is full.
    fd_ = ::open(path_.c_str(), O_WRONLY | O_APPEND | O_CREAT | O_NONBLOCK | O_CLOEXEC, 0600);
    return fd_ >= 0;
}

void TelemetryStream::resetQueueLocked() {
    queue_.clear();
    queueBytes_ = 0;
    headOffset_ = 0;
}

void TelemetryStream::drainLocked() {
    if (!openLocked()) return;
    while (!queue_.empty()) {
        const std::string& front = queue_.front();
        const ssize_t written = ::write(fd_, front.data() + headOffset_, front.size() - headOffset_);
        if (written < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) return;   // reader is behind
            // EPIPE and friends: the reader went away. Drop what we hold and
            // let a later call try to reopen.
            ::close(fd_);
            fd_ = -1;
            droppedLines_ += queue_.size();
            resetQueueLocked();
            return;
        }
        headOffset_ += static_cast<size_t>(written);
        if (headOffset_ >= front.size()) {
            queueBytes_ -= front.size();
            queue_.pop_front();
            headOffset_ = 0;
        }
    }
}

void TelemetryStream::emit(const std::string& line, bool droppable) {
    std::lock_guard<std::mutex> lock(mutex_);
    drainLocked();
    if (droppable && !queue_.empty()) {
        droppedLines_++;
        return;
    }
    const size_t needed = line.size() + 1;
    // Shed the oldest queued lines, but never the front one once part of it
    // is already in the pipe, or the reader would see a spliced line.
    while (queueBytes_ + needed > queueLimitBytes_) {
        const size_t firstRemovable = headOffset_ > 0 ? 1 : 0;
        if (queue_.size() <= firstRemovable) break;
        queueBytes_ -= queue_[firstRemovable].size();
        queue_.erase(queue_.begin() + static_cast<std::ptrdiff_t>(firstRemovable));
        droppedLines_++;
    }
    if (queueBytes_ + needed > queueLimitBytes_) {
        droppedLines_++;
        return;
    }
    queue_.emplace_back(line + "\n");
    queueBytes_ += needed;
    drainLocked();
}

void TelemetryStream::flush() {
    std::lock_guard<std::mutex> lock(mutex_);
    drainLocked();
}

void TelemetryStream::close() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (fd_ >= 0) {
        ::close(fd_);
        fd_ = -1;
    }
    resetQueueLocked();
}

uint64_t TelemetryStream::droppedLines() {
    std::lock_guard<std::mutex> lock(mutex_);
    return droppedLines_;
}

size_t TelemetryStream::queuedBytes() {
    std::lock_guard<std::mutex> lock(mutex_);
    return queueBytes_;
}
