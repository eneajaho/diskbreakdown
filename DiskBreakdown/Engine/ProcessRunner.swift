import Foundation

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
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return .failure(.couldNotStart(error.localizedDescription)) }
        let pid = process.processIdentifier

        // The callers wait on these threads, often from user-initiated work: same priority, no inversion.
        if let input, let writer = inputPipe?.fileHandleForWriting {
            // Written from another thread so a big input can't block while the program waits for us to read.
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }
        // Read on another thread, in chunks and only up to the cap, so the timeout below still fires when the
        // program hangs with its output open, and a flood of output can't fill the memory.
        let box = OutputBox()
        let reader = out.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            var data = Data()
            var overflow = false
            while let chunk = try? reader.read(upToCount: 64 * 1024), !chunk.isEmpty {
                if overflow { continue } // keep draining so the program isn't stuck on a full pipe
                if data.count + chunk.count > maxOutput {
                    data.append(chunk.prefix(maxOutput - data.count))
                    overflow = true
                    if failOnOverflow { kill(pid, SIGTERM) }
                } else {
                    data.append(chunk)
                }
            }
            box.finish(data: data, overflow: overflow)
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut { kill(pid, SIGKILL) }
            return .failure(.timedOut)
        }
        // A program it started may still hold the output open; don't wait for it for long.
        guard box.done.wait(timeout: .now() + 2) == .success else { return .failure(.timedOut) }
        let (data, overflow) = box.result
        if overflow && failOnOverflow { return .failure(.tooMuchOutput) }
        return .success(Output(status: process.terminationStatus, data: data, truncated: overflow))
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
