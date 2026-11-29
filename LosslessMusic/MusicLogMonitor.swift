import Foundation

/// Streams live Apple Music system logs while catching up on the last 15 minutes of history.
/// Live entries are buffered during catch-up, then merged and deduplicated with history before firing `onReady`.
@MainActor
final class MusicLogMonitor {
    var onEntry: ((MusicLogEntry, Bool) -> Void)?
    var onReady: (([MusicLogEntry]) -> Void)?
    var onError: ((String) -> Void)?

    private final class Session {
        let process = Process()
        let historical: Bool
        var readers: [LogPipeReader] = []
        var stdoutEnded = false
        var stderrEnded = false
        var status: Int32?
        var summary = StdoutSummary()
        var stderr: [String] = []

        init(historical: Bool) { self.historical = historical }
    }

    private var sessions: [UUID: Session] = [:]
    private var buffered: [MusicLogEntry] = []
    private var catchingUp = true
    // Incremented on every stop/restart to discard late callbacks from superseded subprocesses.
    private var generation = 0

    private static let predicate = """
        process == "Music" AND (
        eventMessage CONTAINS "fasb_log:" OR
        (eventMessage CONTAINS "fpfs_ReportAudioPlaybackThroughFigLog:" AND
         eventMessage CONTAINS "[Rendition Lossless]" AND
         (eventMessage CONTAINS "[AudioFormat qlac " OR eventMessage CONTAINS "[AudioFormat alac ")) OR
        eventMessage CONTAINS "AVPlayer [itemDidBecomeCurrent]" OR
        eventMessage CONTAINS "Received player event: playbackDidStart:" OR
        eventMessage CONTAINS "Received player event: playbackDidStop:" OR
        eventMessage CONTAINS "Received player event: currentItemWillChange:" OR
        eventMessage CONTAINS "removed all player items" OR
        eventMessage CONTAINS "PlayerController state did change:")
        """

    func start(processID: Int32) {
        stop()
        catchingUp = true
        let token = generation
        MusicDiagnostics.log("MONITOR_START", "Music pid=\(processID); start live stream and 15m history catch-up")
        let predicate = Self.predicate + " AND processID == \(processID)"
        launch(["stream", "--style", "ndjson", "--level", "debug", "--predicate", predicate],
               historical: false, token: token)
        launch(["show", "--last", "15m", "--style", "ndjson", "--info", "--debug", "--no-pager",
                "--predicate", predicate], historical: true, token: token)
    }

    func stop() {
        if !sessions.isEmpty { MusicDiagnostics.log("MONITOR_STOP", "Stop log processes and pipe readers") }
        generation += 1
        for session in sessions.values {
            session.process.terminationHandler = nil
            if session.process.isRunning { session.process.terminate() }
            for reader in session.readers { reader.stop() }
        }
        sessions.removeAll()
        buffered.removeAll()
    }

    private func launch(_ arguments: [String], historical: Bool, token: Int) {
        guard token == generation else { return }
        let id = UUID()
        let session = Session(historical: historical)
        let output = Pipe()
        let errors = Pipe()
        let process = session.process
        process.executableURL = URL(filePath: "/usr/bin/log")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        sessions[id] = session
        let stdoutParser = StdoutParser(historical: historical)
        let stderrCollector = StderrCollector(historical: historical)
        do {
            let stdoutReader = try LogPipeReader(handle: output.fileHandleForReading, onLine: { [weak self] line in
                guard let entry = stdoutParser.consume(line) else { return }
                DispatchQueue.main.async { [weak self] in
                    self?.receiveLive(entry, token: token)
                }
            }, onEnd: { [weak self] error in
                let summary = stdoutParser.finish()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, let session = self.sessions[id] else { return }
                    if let error {
                        MusicDiagnostics.log("PIPE_READ_FAILED", error)
                        self.onError?(String(localized: "Read failed"))
                        return
                    }
                    session.summary = summary
                    session.stdoutEnded = true
                    self.finishIfReady(id: id)
                }
            })
            let stderrReader = try LogPipeReader(handle: errors.fileHandleForReading, onLine: { line in
                stderrCollector.consume(line)
            }, onEnd: { [weak self] error in
                let stderrLines = stderrCollector.finish()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, let session = self.sessions[id] else { return }
                    if let error {
                        MusicDiagnostics.log("PIPE_READ_FAILED", error)
                        self.onError?(String(localized: "Read failed"))
                        return
                    }
                    session.stderr = stderrLines
                    session.stderrEnded = true
                    self.finishIfReady(id: id)
                }
            })
            session.readers = [stdoutReader, stderrReader]
            process.terminationHandler = { [weak self] process in
                let status = process.terminationStatus
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, let session = self.sessions[id] else { return }
                    session.status = status
                    self.finishIfReady(id: id)
                }
            }
            try process.run()
            try? output.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
            MusicDiagnostics.log(historical ? "HISTORY_BEGIN" : "STREAM_BEGIN", "log subprocess pid=\(process.processIdentifier)")
        } catch {
            for reader in session.readers { reader.stop() }
            sessions.removeValue(forKey: id)
            MusicDiagnostics.log("MONITOR_START_FAILED", error.localizedDescription)
            onError?(String(localized: "Start failed"))
        }
    }

    private func receiveLive(_ entry: MusicLogEntry, token: Int) {
        guard generation == token else { return }
        if catchingUp {
            buffered.append(entry)
        } else {
            onEntry?(entry, false)
        }
    }

    private func finishIfReady(id: UUID) {
        guard let session = sessions[id], session.stdoutEnded, session.stderrEnded,
              let status = session.status else { return }
        sessions.removeValue(forKey: id)
        for reader in session.readers { reader.stop() }
        let channel = session.historical ? "HISTORY" : "STREAM"
        let summary = session.summary
        MusicDiagnostics.log("\(channel)_EXIT", "status=\(status) lines=\(summary.lines) decoded=\(summary.decoded) failures=\(summary.failures)")
        guard status == 0 else {
            MusicDiagnostics.log("\(channel)_FAILED", "status=\(status); \(session.stderr.joined(separator: " "))")
            onError?(String(localized: "Log stopped"))
            return
        }
        guard session.historical else {
            onError?(String(localized: "Log stopped"))
            return
        }
        // Do not report ready if the companion live stream already exited before catch-up finished.
        guard sessions.values.contains(where: { !$0.historical }) else {
            MusicDiagnostics.log("HISTORY_ABORTED", "Live log stream is no longer active")
            onError?(String(localized: "Log stopped"))
            return
        }
        let historicalEntries = summary.entries
        let merged = (historicalEntries + buffered).enumerated().sorted {
            if $0.element.timestamp != $1.element.timestamp { return $0.element.timestamp < $1.element.timestamp }
            if $0.element.machTimestamp != $1.element.machTimestamp { return $0.element.machTimestamp < $1.element.machTimestamp }
            return $0.offset < $1.offset
        }
        var seen = Set<LogIdentity>()
        var entries: [MusicLogEntry] = []
        entries.reserveCapacity(merged.count)
        for (_, entry) in merged {
            if seen.insert(LogIdentity(entry)).inserted {
                entries.append(entry)
                onEntry?(entry, true)
            }
        }
        MusicDiagnostics.log("HISTORY_END", "history=\(historicalEntries.count) bufferedLive=\(buffered.count) unique=\(seen.count) skippedFailures=\(summary.failures)")
        buffered.removeAll()
        catchingUp = false
        onReady?(entries)
    }
}

private struct StdoutSummary: Sendable {
    var entries: [MusicLogEntry] = []
    var lines = 0
    var decoded = 0
    var failures = 0
}

/// Accessed exclusively on a single stdout `LogPipeReader`'s private serial dispatch queue.
private final class StdoutParser: @unchecked Sendable {
    private let historical: Bool
    private let channel: String
    private let decoder = JSONDecoder()
    private var entries: [MusicLogEntry] = []
    private var lines = 0
    private var decoded = 0
    private var failures = 0

    init(historical: Bool) {
        self.historical = historical
        self.channel = historical ? "HISTORY" : "STREAM"
    }

    func consume(_ line: String) -> MusicLogEntry? {
        lines += 1
        if lines == 1 {
            MusicDiagnostics.log("\(channel)_FIRST_LINE", String(line.prefix(400)))
        }
        guard line.first == "{" else {
            if !line.isEmpty {
                MusicDiagnostics.log("\(channel)_TEXT", String(line.prefix(400)))
            }
            return nil
        }
        let data = Data(line.utf8)
        do {
            let entry = try decoder.decode(MusicLogEntry.self, from: data)
            decoded += 1
            if decoded == 1 || decoded.isMultiple(of: 500) {
                MusicDiagnostics.log("\(channel)_PROGRESS", "lines=\(lines) decoded=\(decoded) failures=\(failures)")
            }
            if historical {
                entries.append(entry)
                return nil
            }
            return entry
        } catch {
            // `log show` emits a final summary JSON object with a "finished" key, not a playback event.
            if historical,
               line.contains("\"finished\""),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["finished"] != nil {
                return nil
            }
            // Skip occasional non-matching or malformed JSON lines instead of aborting the monitor.
            failures += 1
            if failures <= 3 {
                MusicDiagnostics.log("\(channel)_DECODE_FAILED", "\(error) | \(line.prefix(500))")
            }
            return nil
        }
    }

    func finish() -> StdoutSummary {
        defer { entries.removeAll() }
        return StdoutSummary(entries: entries, lines: lines, decoded: decoded, failures: failures)
    }
}

/// Accessed exclusively on a single stderr `LogPipeReader`'s private serial dispatch queue.
private final class StderrCollector: @unchecked Sendable {
    private let channel: String
    private var lines: [String] = []

    init(historical: Bool) {
        self.channel = historical ? "HISTORY" : "STREAM"
    }

    func consume(_ line: String) {
        guard !line.isEmpty else { return }
        if lines.count < 8 { lines.append(line) }
        MusicDiagnostics.log("\(channel)_STDERR", line)
    }

    func finish() -> [String] {
        defer { lines.removeAll() }
        return lines
    }
}

private struct LogIdentity: Hashable {
    let process: Int32
    let timestamp: String
    let time: UInt64
    let message: String

    init(_ entry: MusicLogEntry) {
        process = entry.processID
        timestamp = entry.timestamp
        time = entry.machTimestamp
        message = entry.eventMessage
    }
}
