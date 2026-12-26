// Stress test for the daemon FIFO reader. Build and run (about 25 s):
//
//   swiftc -O -parse-as-library JoyCon2MacApp/DescriptorReader.swift \
//       tests/DescriptorReaderTests.swift -o /tmp/descriptor_reader_tests
//   /tmp/descriptor_reader_tests
//
// Add --legacy to run the FileHandle.availableData reader this replaced. That
// aborts in the "contended" test, where another reader empties the FIFO between
// the wake-up and the read. The app aborted on the same EAGAIN on 2026-12-26.
import Foundation

private var failures = 0
private func check(_ ok: Bool, _ message: String) {
    print("\(ok ? "ok  " : "FAIL") \(message)")
    if !ok { failures += 1 }
}

private let fifoPath = NSTemporaryDirectory() + "descriptor-reader-\(getpid()).fifo"

/// Same flags as DaemonBridge.prepareDaemonStream(at:).
private func openFifo() -> Int32 {
    unlink(fifoPath)
    precondition(mkfifo(fifoPath, 0o600) == 0)
    let descriptor = open(fifoPath, O_RDWR | O_NONBLOCK)
    precondition(descriptor >= 0)
    return descriptor
}

/// Starts either reader; the returned closure stops it.
private func startReader(_ descriptor: Int32, legacy: Bool, queue: DispatchQueue,
                         onData: @escaping (Data) -> Void) -> () -> Void {
    if legacy {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        handle.readabilityHandler = { readable in
            let data = readable.availableData
            queue.async { onData(data) }
        }
        return {
            handle.readabilityHandler = nil
            try? handle.close()
        }
    }
    let reader = DescriptorReader(descriptor: descriptor, queue: queue, onData: onData)
    return { reader.cancel() }
}

private func openDescriptorCount() -> Int {
    (0..<getdtablesize()).lazy.filter { fcntl($0, F_GETFD) != -1 }.count
}

@main
struct DescriptorReaderTests {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        signal(SIGPIPE, SIG_IGN)
        let legacy = CommandLine.arguments.contains("--legacy")
        let queue = DispatchQueue(label: "test.ingest")
        defer { unlink(fifoPath) }

        // Every byte arrives, in order, when nothing competes for the FIFO.
        do {
            var received = Data()
            let stop = startReader(openFifo(), legacy: legacy, queue: queue) { received.append($0) }
            let writer = open(fifoPath, O_WRONLY)
            var sent = Data()
            for index in 0..<50_000 {
                let line = Data("{\"event\":\"state\",\"n\":\(index)}\n".utf8)
                sent.append(line)
                line.withUnsafeBytes { precondition(write(writer, $0.baseAddress, $0.count) == $0.count) }
            }
            let deadline = Date().addingTimeInterval(5)
            while queue.sync(execute: { received.count }) < sent.count && Date() < deadline { usleep(1000) }
            check(queue.sync { received == sent }, "delivers \(sent.count) bytes complete and in order")
            close(writer)
            stop()
        }

        // Open, read and close under load, as daemon restarts do.
        do {
            queue.sync {}
            let before = openDescriptorCount()
            let line = [UInt8](repeating: 0x78, count: 300)
            let deadline = Date().addingTimeInterval(10)
            var cycles = 0
            var lateCallbacks = 0
            var bytes = 0
            while Date() < deadline {
                cycles += 1
                var stopped = false     // touched only on `queue`
                let stop = startReader(openFifo(), legacy: legacy, queue: queue) {
                    if stopped { lateCallbacks += 1 }
                    bytes += $0.count
                }
                let writer = open(fifoPath, O_WRONLY | O_NONBLOCK)
                let finish = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    while finish.wait(timeout: .now()) == .timedOut { _ = write(writer, line, line.count) }
                    finished.signal()
                }
                usleep(UInt32.random(in: 0...2000))
                stop()
                queue.sync { stopped = true }
                finish.signal()
                finished.wait()
                close(writer)
            }
            queue.sync {}
            usleep(100_000)
            check(bytes > 0, "survives \(cycles) open/read/close cycles")
            if !legacy { check(lateCallbacks == 0, "no data after cancel (\(lateCallbacks) late)") }
            check(openDescriptorCount() == before, "leaks no descriptors")
        }

        // Another reader keeps emptying the FIFO between wake-up and read.
        do {
            var bytes = 0
            let stop = startReader(openFifo(), legacy: legacy, queue: queue) { bytes += $0.count }
            let writer = open(fifoPath, O_WRONLY | O_NONBLOCK)
            let rival = open(fifoPath, O_RDONLY | O_NONBLOCK)
            let line = [UInt8](repeating: 0x78, count: 300)
            var running = true
            let lock = NSLock()
            let rivalDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while lock.withLock({ running }) { _ = read(rival, &buffer, buffer.count); usleep(50) }
                rivalDone.signal()
            }
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                for _ in 0..<4 { _ = write(writer, line, line.count) }
                usleep(100)
            }
            lock.withLock { running = false }
            rivalDone.wait()
            let soFar = queue.sync { bytes }
            _ = write(writer, line, line.count)
            usleep(200_000)
            check(queue.sync { bytes } > soFar, "contended: still delivering after a rival reader")
            stop()
            close(writer)
            close(rival)
        }

        // End of file stops the reader instead of spinning.
        if !legacy {
            var ends: [Int32] = [0, 0]
            precondition(pipe(&ends) == 0)
            _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
            var bytes = 0
            let reader = DescriptorReader(descriptor: ends[0], queue: queue) { bytes += $0.count }
            _ = write(ends[1], "abc", 3)
            close(ends[1])
            usleep(200_000)
            check(queue.sync { bytes } == 3 && fcntl(ends[0], F_GETFD) == -1, "end of file closes the descriptor")
            check(!reader.hasUnreadData, "no unread data after end of file")
        }

        print(failures == 0 ? "PASS" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
