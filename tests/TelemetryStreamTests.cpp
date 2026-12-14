// Exercises TelemetryStream against a real FIFO whose reader is stalled, which
// is the situation that used to freeze controller input.

#include "TelemetryStream.h"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fcntl.h>
#include <iostream>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace {

int failures = 0;

void Expect(bool condition, const std::string& message) {
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        ++failures;
    }
}

std::string MakeFifo() {
    char directory[] = "/tmp/joycon2mac-telemetry-XXXXXX";
    if (!mkdtemp(directory)) {
        std::perror("mkdtemp");
        std::exit(2);
    }
    const std::string path = std::string(directory) + "/stream.fifo";
    if (mkfifo(path.c_str(), 0600) != 0) {
        std::perror("mkfifo");
        std::exit(2);
    }
    return path;
}

std::string ReadAvailable(int fd) {
    std::string out;
    char buffer[65536];
    for (;;) {
        const ssize_t n = read(fd, buffer, sizeof(buffer));
        if (n <= 0) break;
        out.append(buffer, static_cast<size_t>(n));
    }
    return out;
}

std::vector<std::string> SplitLines(const std::string& text, bool& endsWithNewline) {
    std::vector<std::string> lines;
    size_t start = 0;
    for (;;) {
        const size_t end = text.find('\n', start);
        if (end == std::string::npos) break;
        lines.push_back(text.substr(start, end - start));
        start = end + 1;
    }
    endsWithNewline = (start == text.size());
    return lines;
}

std::string StateLine(int index) {
    return "{\"event\":\"state\",\"n\":" + std::to_string(index) + ",\"pad\":\"" + std::string(600, 's') + "\"}";
}

std::string EventLine(int index) {
    return "{\"event\":\"daemon\",\"n\":" + std::to_string(index) + ",\"pad\":\"" + std::string(900, 'e') + "\"}";
}

bool LineIsWhole(const std::string& line) {
    return line.size() > 2 && line.front() == '{' && line.back() == '}' &&
           (line.find(std::string(600, 's')) != std::string::npos ||
            line.find(std::string(900, 'e')) != std::string::npos);
}

void TestStalledReaderNeverBlocksAndLinesStayWhole() {
    const std::string path = MakeFifo();
    // Same as the GUI: hold the FIFO open read/write, non-blocking, and then
    // simply do not read.
    const int reader = open(path.c_str(), O_RDWR | O_NONBLOCK);
    Expect(reader >= 0, "reader opens the FIFO");

    TelemetryStream stream(64 * 1024);
    stream.setPath(path);

    const auto start = std::chrono::steady_clock::now();
    for (int i = 0; i < 20000; ++i) {
        stream.emit(StateLine(i), /*droppable=*/true);
        if (i % 50 == 0) {
            stream.emit(EventLine(i), /*droppable=*/false);
        }
    }
    const double seconds =
        std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();

    // ~12 MB offered to a pipe nobody is reading. A blocking writer would
    // still be parked on the first full pipe.
    Expect(seconds < 5.0, "emitting to a stalled reader returns promptly");
    Expect(stream.droppedLines() > 0, "lines are dropped rather than queued without limit");
    Expect(stream.queuedBytes() <= 64 * 1024, "the queue respects its byte limit");

    // Reader wakes up and drains, as the GUI does when it leaves App Nap.
    std::string received;
    for (int round = 0; round < 200; ++round) {
        received += ReadAvailable(reader);
        stream.flush();
        if (stream.queuedBytes() == 0) {
            received += ReadAvailable(reader);
            break;
        }
    }
    Expect(stream.queuedBytes() == 0, "the queue drains once the reader catches up");

    bool endsWithNewline = false;
    const std::vector<std::string> lines = SplitLines(received, endsWithNewline);
    Expect(endsWithNewline, "output ends on a line boundary");
    Expect(!lines.empty(), "the reader receives lines");
    bool allWhole = true;
    for (const std::string& line : lines) {
        if (!LineIsWhole(line)) {
            allWhole = false;
            break;
        }
    }
    Expect(allWhole, "no line is truncated or spliced into another");

    // Fresh output flows again straight away.
    stream.emit(EventLine(424242), /*droppable=*/false);
    const std::string tail = ReadAvailable(reader);
    Expect(tail.find("\"n\":424242") != std::string::npos, "new lines arrive after recovery");

    close(reader);
    unlink(path.c_str());
}

void TestNoReaderDoesNotBlockOrCrash() {
    const std::string path = MakeFifo();
    TelemetryStream stream;
    stream.setPath(path);

    const auto start = std::chrono::steady_clock::now();
    for (int i = 0; i < 1000; ++i) {
        stream.emit(EventLine(i), /*droppable=*/false);
    }
    const double seconds =
        std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
    // A blocking open() on a FIFO with no reader would hang here forever.
    Expect(seconds < 5.0, "emitting with no reader attached returns promptly");
    unlink(path.c_str());
}

void TestReaderGoingAwayIsSurvivable() {
    const std::string path = MakeFifo();
    int reader = open(path.c_str(), O_RDWR | O_NONBLOCK);
    TelemetryStream stream;
    stream.setPath(path);
    stream.emit(EventLine(1), /*droppable=*/false);
    Expect(ReadAvailable(reader).find("\"n\":1,") != std::string::npos, "line delivered while reader is present");

    close(reader);
    for (int i = 0; i < 2000; ++i) {
        stream.emit(StateLine(i), /*droppable=*/true);   // EPIPE path; must not raise or hang
    }
    Expect(true, "survived the reader closing");
    unlink(path.c_str());
}

} // namespace

int main() {
    signal(SIGPIPE, SIG_IGN);   // the daemon does the same
    TestStalledReaderNeverBlocksAndLinesStayWhole();
    TestNoReaderDoesNotBlockOrCrash();
    TestReaderGoingAwayIsSurvivable();

    if (failures != 0) {
        std::cerr << failures << " telemetry stream test(s) failed\n";
        return 1;
    }
    std::cout << "All telemetry stream tests passed\n";
    return 0;
}
