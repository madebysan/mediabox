import Foundation

// Handles all ffmpeg command execution
class FFmpegService {
    static let shared = FFmpegService()

    private init() {}

    // Folders searched for ffmpeg, in order. Homebrew's ffmpeg-full comes first: it is the
    // one that can burn subtitles, and Homebrew keeps it out of the usual bin folder.
    var searchFolders = [
        "/opt/homebrew/opt/ffmpeg-full/bin",  // Apple Silicon Homebrew, ffmpeg-full
        "/usr/local/opt/ffmpeg-full/bin",     // Intel Homebrew, ffmpeg-full
        "/opt/homebrew/bin",                  // Apple Silicon Homebrew
        "/usr/local/bin",                     // Intel Homebrew
        "/usr/bin"                            // System
    ]

    // The folder ffmpeg is installed in, or nil if it can't be found
    var installedFolder: String? {
        searchFolders.first { FileManager.default.fileExists(atPath: "\($0)/ffmpeg") }
    }

    // Get the path to ffmpeg
    var ffmpegPath: String {
        installedFolder.map { "\($0)/ffmpeg" } ?? "ffmpeg"  // Fall back to PATH
    }

    // Get the path to ffprobe (installed next to ffmpeg)
    var ffprobePath: String {
        installedFolder.map { "\($0)/ffprobe" } ?? "ffprobe"
    }

    // Get media duration using ffprobe
    func getMediaDuration(url: URL, completion: @escaping (Double?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.launchPath = self.ffprobePath
            task.arguments = [
                "-v", "error",
                "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1",
                url.path
            ]

            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice

            do {
                try task.run()
                task.waitUntilExit()

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let duration = Double(output) {
                    DispatchQueue.main.async {
                        completion(duration)
                    }
                    return
                }
            } catch {
                // Ignore errors
            }

            DispatchQueue.main.async {
                completion(nil)
            }
        }
    }

    // Read the tracks of a file with ffprobe. Returns nil if the file can't be read.
    func probe(_ url: URL) -> MediaInfo? {
        let task = Process()
        task.launchPath = ffprobePath
        task.arguments = ["-v", "error", "-show_streams", "-show_format", "-of", "json", url.path]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return try? JSONDecoder().decode(MediaInfo.self, from: data)
    }

    // Run an ffmpeg command and wait for it to end. Returns nil when it worked.
    // Call it off the main thread; progress is reported on the main thread.
    func execute(
        arguments: [String],
        run: FFmpegRun,
        progressHandler: @escaping (Double) -> Void
    ) -> FFmpegError? {
        let task = Process()
        task.launchPath = ffmpegPath
        task.arguments = arguments

        let errorPipe = Pipe()
        task.standardError = errorPipe
        task.standardOutput = FileHandle.nullDevice

        let ended = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in ended.signal() }

        do {
            guard try run.start(task) else {
                return .processingFailed("")  // Cancelled before it started
            }
        } catch {
            return .launchFailed(error.localizedDescription)
        }

        // Monitor progress from stderr (ffmpeg outputs progress there)
        var skippedClip: String? = nil
        var previous = ""
        while true {
            let data = errorPipe.fileHandleForReading.availableData
            if data.isEmpty { break }
            let output = String(decoding: data, as: UTF8.self)

            // Parse progress from ffmpeg output
            // Example: "frame= 100 fps=30 ... time=00:00:03.33 ..."
            if let timeRange = output.range(of: "time="),
               let endRange = output.range(of: " ", range: timeRange.upperBound..<output.endIndex) {
                let timeString = String(output[timeRange.upperBound..<endRange.lowerBound])
                if let seconds = parseTimeString(timeString) {
                    DispatchQueue.main.async {
                        progressHandler(seconds)
                    }
                }
            }

            // When merging, ffmpeg leaves out a clip it can't open and still exits with 0
            if let range = (previous + output).range(
                of: "\\[[^\\[\\]@]*concat @ [^\\]]*\\] Impossible to open .*", options: .regularExpression
            ) {
                skippedClip = String((previous + output)[range])
            }
            previous = String(output.suffix(200))
        }
        ended.wait()

        if let skippedClip = skippedClip {
            return .processingFailed(skippedClip)
        }
        return task.terminationStatus == 0 ? nil : .processingFailed("")
    }

    // Parse time string like "00:01:23.45" to seconds
    private func parseTimeString(_ time: String) -> Double? {
        let parts = time.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else {
            return nil
        }
        return hours * 3600 + minutes * 60 + seconds
    }

    // Generate output path with suffix
    func generateOutputPath(from inputURL: URL, suffix: String, newExtension: String? = nil) -> URL {
        let directory = inputURL.deletingLastPathComponent()
        let filename = inputURL.deletingPathExtension().lastPathComponent
        let ext = newExtension ?? inputURL.pathExtension

        // Only a pattern in the operation's own suffix numbers the files
        let numberPattern = Operation.numberPatterns.first { suffix.contains($0) }

        var outputURL = directory.appendingPathComponent("\(filename)\(suffix).\(ext)")

        // Handle filename conflicts
        var counter = 2
        while outputExists(outputURL, numberPattern: numberPattern) {
            outputURL = directory.appendingPathComponent("\(filename)\(suffix)-\(counter).\(ext)")
            counter += 1
        }

        return outputURL
    }

    // Whether an output is taken. A numbered output ("-part%03d", "-frame%04d") is taken when
    // any file of that set exists, so a second split or frame export never overwrites a piece
    // that was kept from the first.
    func outputExists(_ url: URL, numberPattern: String?) -> Bool {
        !existingOutputs(url, numberPattern: numberPattern).isEmpty
    }

    // The files on disk that belong to an output: the file itself, or every numbered file.
    // numberPattern is the pattern the operation added. The same text elsewhere in the path is
    // part of the user's own file name.
    func existingOutputs(_ url: URL, numberPattern: String?) -> [URL] {
        let name = url.lastPathComponent
        guard let pattern = numberPattern, let range = name.range(of: pattern, options: .backwards) else {
            return FileManager.default.fileExists(atPath: url.path) ? [url] : []
        }
        let prefix = name[..<range.lowerBound].lowercased()
        let suffix = name[range.upperBound...].lowercased()
        let folder = url.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            // The folder can't be listed: look for the first files of a set (parts start at 0, frames at 1)
            return [0, 1].map { folder.appendingPathComponent(name.replacingCharacters(in: range, with: String(format: pattern, $0))) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
        }
        return names.filter { candidate in
            let lowercased = candidate.lowercased()
            guard lowercased.hasPrefix(prefix), lowercased.hasSuffix(suffix) else { return false }
            let number = lowercased.dropFirst(prefix.count).dropLast(suffix.count)
            return !number.isEmpty && number.allSatisfy { $0.isASCII && $0.isNumber }
        }.map { folder.appendingPathComponent($0) }
    }

    // The path to hand to ffmpeg for an output. ffmpeg expands every "%" in a numbered path,
    // so the ones from the user's own folder and file names are doubled.
    func outputArgument(_ url: URL, numberPattern: String?) -> String {
        let path = url.path
        guard let pattern = numberPattern, let range = path.range(of: pattern, options: .backwards) else {
            return path
        }
        return path[..<range.lowerBound].replacingOccurrences(of: "%", with: "%%") + path[range.lowerBound...]
    }
}

// One ffmpeg job. Each job stops only its own process.
final class FFmpegRun {
    // How long a cancelled ffmpeg gets to stop by itself
    static let stopTimeout: TimeInterval = 2

    private let lock = NSLock()
    private var process: Process? = nil
    private var isCancelled = false
    private var forced = false
    private var output: URL? = nil

    // Whether ffmpeg ignored the cancel and had to be killed
    var wasForced: Bool {
        lock.lock()
        defer { lock.unlock() }
        return forced
    }

    // Note the file this job created, so Cancel can remove it even if the app quits right after
    func created(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        output = url
    }

    // Start the process, unless the job was cancelled first
    func start(_ task: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { return false }
        try task.run()
        process = task
        return true
    }

    // Ask ffmpeg to stop, then force it if it is still running after a short wait
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { return }
        isCancelled = true
        guard let task = process, task.isRunning else { return }
        if let output = output { try? FileManager.default.removeItem(at: output) }
        task.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.stopTimeout) {
            self.lock.lock()
            defer { self.lock.unlock() }
            guard task.isRunning else { return }
            self.forced = true
            kill(task.processIdentifier, SIGKILL)
        }
    }
}

// What ffprobe reports about a file
struct MediaInfo: Decodable {
    struct Stream: Decodable {
        let index: Int
        let codec_type: String?
        let codec_name: String?
        let codec_tag_string: String?
        let sample_rate: String?
        let channels: Int?
        let bits_per_sample: Int?
        let bits_per_raw_sample: String?
        let bit_rate: String?
        let disposition: [String: Int]?

        var sampleRate: Int { Int(sample_rate ?? "") ?? 0 }
        var bitRate: Int { Int(bit_rate ?? "") ?? 0 }
        var bitDepth: Int { max(bits_per_sample ?? 0, Int(bits_per_raw_sample ?? "") ?? 0) }
        var isCover: Bool { disposition?["attached_pic"] == 1 }
        var isDefault: Bool { disposition?["default"] == 1 }
    }

    struct Format: Decodable {
        let duration: String?
    }

    let streams: [Stream]
    let format: Format?

    var duration: Double? { format?.duration.flatMap(Double.init) }
    var audio: [Stream] { streams.filter { $0.codec_type == "audio" } }
    var video: [Stream] { streams.filter { $0.codec_type == "video" && !$0.isCover } }
    var covers: [Stream] { streams.filter { $0.codec_type == "video" && $0.isCover } }
    var subtitles: [Stream] { streams.filter { $0.codec_type == "subtitle" } }

    // The audio track ffmpeg uses when none is named: a default track first, then the most channels
    var mainAudio: Stream? {
        audio.max { ($0.isDefault ? 1 : 0, $0.channels ?? 0) < ($1.isDefault ? 1 : 0, $1.channels ?? 0) }
    }
}

// Error types for ffmpeg operations
enum FFmpegError: Error, LocalizedError {
    case launchFailed(String)
    case processingFailed(String)
    case unsupportedFormat
    case diskSpaceFull
    case permissionDenied
    case unknownError(String)

    var errorDescription: String? {
        switch self {
        case .launchFailed:
            return "Couldn't start ffmpeg"
        case .processingFailed(let details):
            // Try to provide a user-friendly message
            if details.contains("No such file") {
                return "The file couldn't be found"
            } else if details.contains("Invalid data") || details.contains("Invalid") {
                return "This file appears to be corrupted"
            } else if details.contains("codec") || details.contains("Codec") {
                return "This file format isn't fully supported"
            }
            return "Something went wrong processing this file"
        case .unsupportedFormat:
            return "This file format isn't supported"
        case .diskSpaceFull:
            return "Not enough disk space"
        case .permissionDenied:
            return "Can't write to this location"
        case .unknownError(let message):
            return message
        }
    }

    // Detailed error for "Show details" view
    var technicalDetails: String {
        switch self {
        case .launchFailed(let details),
             .processingFailed(let details),
             .unknownError(let details):
            return details
        case .unsupportedFormat:
            return "The file format is not recognized by ffmpeg"
        case .diskSpaceFull:
            return "Insufficient disk space for output file"
        case .permissionDenied:
            return "Write permission denied for output directory"
        }
    }
}
