import Foundation
import Synchronization

/// Runs one fixed program without a shell: a timeout (terminate, then kill), a cap on what it may print, stdin
/// from /dev/null unless input is given, and a write end that can't raise SIGPIPE when the program exits early.
/// Used for git and for the one fixed cleanup command.
enum ProcessRunner {
    struct Output: Sendable, Equatable {
        let status: Int32
        let data: Data
        /// More than `maxOutput` bytes came out; `data` holds only the first `maxOutput`.
        var truncated = false
    }

    enum Failure: Error, Sendable, Equatable {
        case couldNotStart(String)
        case timedOut
        /// It printed more than `maxOutput` and `failOnOverflow` was set: it was stopped and nothing is returned.
        case tooMuchOutput
    }

    /// - Parameters:
    ///   - includeErrors: also capture standard error (in the same stream), otherwise it goes to /dev/null.
    ///   - failOnOverflow: true stops the program and fails as soon as it prints more than `maxOutput` (git: a
    ///     half answer must never count as an answer); false keeps it running and keeps only the first bytes.
    static func run(executable: String, arguments: [String], environment: [String: String], cwd: URL? = nil,
                    input: Data? = nil, timeout: TimeInterval, maxOutput: Int,
                    includeErrors: Bool = false, failOnOverflow: Bool = true) -> Result<Output, Failure> {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = cwd }
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = includeErrors ? out : FileHandle.nullDevice
        let inputPipe = input.map { _ in Pipe() }
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        if let writer = inputPipe?.fileHandleForWriting {
            // A program that exits (or is killed at the timeout) before reading all its input would otherwise
            // raise SIGPIPE in DiskBreakdown, and SIGPIPE ends the app. With this the write just fails.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        let finished = DispatchSemaphore(value: 0)
        let life = ProcessLife()
        process.terminationHandler = { _ in
            life.markExited()
            finished.signal()
        }
        do { try process.run() } catch { return .failure(.couldNotStart(error.localizedDescription)) }
        let pid = process.processIdentifier
        // Tells the reading and writing threads to give up: when the program is stopped, or when something it
        // started still holds the pipes open after it exits. They wake every 100 ms to look, close their own end
        // of the pipe and end, so no thread stays blocked behind a program that never lets go.
        let stop = CancelFlag()
        defer { stop.cancel() }

        // The callers wait on these threads, often from user-initiated work: same priority, no inversion.
        if let input, let writer = inputPipe?.fileHandleForWriting {
            // Written from another thread so a big input can't block while the program waits for us to read.
            DispatchQueue.global(qos: .userInitiated).async {
                defer { try? writer.close() }
                writeAll(input, to: writer.fileDescriptor, stop: stop)
            }
        }
        // Read on another thread, in chunks and only up to the cap, so the timeout below still fires when the
        // program hangs with its output open, and a flood of output can't fill the memory.
        let box = OutputBox()
        let reader = out.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            defer { try? reader.close() }
            var data = Data()
            var overflow = false
            readAll(from: reader.fileDescriptor, stop: stop) { chunk in
                if overflow { return } // keep draining so the program isn't stuck on a full pipe
                if data.count + chunk.count > maxOutput {
                    data.append(chunk.prefix(maxOutput - data.count))
                    overflow = true
                    // Only while it still runs: once it exited, its process ID may already be another program's.
                    if failOnOverflow { life.signal(pid, SIGTERM) }
                } else {
                    data.append(chunk)
                }
            }
            box.finish(data: data, overflow: overflow)
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            life.signal(pid, SIGTERM)
            if finished.wait(timeout: .now() + 1) == .timedOut { life.signal(pid, SIGKILL) }
            return .failure(.timedOut)
        }
        // A program it started may still hold the output open; don't wait for it for long.
        guard box.done.wait(timeout: .now() + 2) == .success else { return .failure(.timedOut) }
        let (data, overflow) = box.result
        if overflow && failOnOverflow { return .failure(.tooMuchOutput) }
        return .success(Output(status: process.terminationStatus, data: data, truncated: overflow))
    }

    /// Waits up to 100 ms for `fd` to be ready, so a blocked thread still looks at `stop` regularly.
    /// False when it should give up (stopped, or the pipe failed).
    private static func ready(_ fd: Int32, for events: Int32, stop: CancelFlag) -> Bool? {
        guard !stop.isSet else { return false }
        var request = pollfd(fd: fd, events: Int16(events), revents: 0)
        let found = poll(&request, 1, 100)
        if found < 0 { return errno == EINTR ? nil : false }
        return found == 0 ? nil : true
    }

    /// Reads `fd` until the end, an error or `stop`, handing each chunk to `take`.
    private static func readAll(from fd: Int32, stop: CancelFlag, take: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            guard let ready = ready(fd, for: POLLIN, stop: stop) else { continue }
            guard ready else { return }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }
            if count == 0 { return }
            take(Data(buffer[0..<count]))
        }
    }

    /// Writes all of `data` to `fd` unless the program stops reading (`stop`, or the pipe closes: with
    /// F_SETNOSIGPIPE that is an error, not a signal).
    private static func writeAll(_ data: Data, to fd: Int32, stop: CancelFlag) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                guard let ready = ready(fd, for: POLLOUT, stop: stop) else { continue }
                guard ready else { return }
                let written = write(fd, base + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    return
                }
                offset += written
            }
        }
    }
}

/// Whether the program has exited, and signals sent only while it hasn't. After it exits (and is reaped) its
/// process ID may be given to another program, so a late `kill` could stop something unrelated.
private final class ProcessLife: Sendable {
    private let exited = Mutex(false)

    func markExited() { exited.withLock { $0 = true } }

    func signal(_ pid: pid_t, _ signal: Int32) {
        exited.withLock { gone in if !gone { _ = kill(pid, signal) } }
    }
}

/// Hands the output from the reading thread to the caller; `done` orders the write before the read.
private final class OutputBox: @unchecked Sendable {
    private var data = Data()
    private var overflow = false
    let done = DispatchSemaphore(value: 0)

    func finish(data: Data, overflow: Bool) {
        self.data = data
        self.overflow = overflow
        done.signal()
    }

    var result: (Data, Bool) { (data, overflow) }
}
