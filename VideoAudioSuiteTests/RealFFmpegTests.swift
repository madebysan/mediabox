import AVFoundation
import XCTest
@testable import Media_Tools_Suite

// Runs operations through the installed ffmpeg on tiny generated media and checks the files
// that come out. Skipped when ffmpeg isn't installed. Set MEDIABOX_FFMPEG_DIR to test another build.
final class RealFFmpegTests: XCTestCase {

    private let service = FFmpegService.shared
    private let executor = OperationExecutor.shared
    private var originalFolders: [String] = []
    private var tools = ""
    private var dir: URL!

    override func setUpWithError() throws {
        let folders = [ProcessInfo.processInfo.environment["MEDIABOX_FFMPEG_DIR"], "/opt/homebrew/bin", "/usr/local/bin"]
        guard let found = folders.compactMap({ $0 }).first(where: {
            FileManager.default.fileExists(atPath: "\($0)/ffmpeg")
        }) else { throw XCTSkip("ffmpeg isn't installed") }
        tools = found
        originalFolders = service.searchFolders
        service.searchFolders = [found]
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mediabox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        guard dir != nil else { return }
        service.searchFolders = originalFolders
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Helpers

    @discardableResult
    private func tool(_ name: String, _ arguments: [String], timeout: TimeInterval = 20) throws -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "\(tools)/\(name)")
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Creates a media file in the test folder from ffmpeg arguments
    @discardableResult
    private func make(_ name: String, _ arguments: [String]) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let result = try tool("ffmpeg", ["-nostdin", "-v", "error", "-y"] + arguments + [url.path])
        XCTAssertEqual(result.status, 0, "\(name): \(result.output)")
        return url
    }

    /// A small H.264 video with one AAC track per tone
    @discardableResult
    private func video(_ name: String, seconds: Int = 1, tones: [Int] = [440], extra: [String] = ["-c:a", "aac"]) throws -> URL {
        var arguments = ["-f", "lavfi", "-i", "testsrc2=s=160x90:r=10:d=\(seconds)"]
        for tone in tones { arguments += ["-f", "lavfi", "-i", "sine=\(tone):d=\(seconds):r=44100"] }
        for index in 0...tones.count { arguments += ["-map", "\(index)"] }
        return try make(name, arguments + ["-c:v", "libx264", "-preset", "ultrafast", "-g", "5", "-pix_fmt", "yuv420p"] + extra)
    }

    private func mediaFile(_ url: URL) throws -> MediaFile {
        let file = try XCTUnwrap(MediaFile(url: url))
        return MediaFile(url: url, filename: file.filename, fileExtension: file.fileExtension,
                         fileSize: file.fileSize, duration: duration(url), isVideo: file.isVideo)
    }

    /// Runs an operation the way the app does and waits for its result
    private func run(_ operation: Operation, _ url: URL, timeout: TimeInterval = 20,
                     _ configure: (inout OperationConfig) -> Void = { _ in }) throws -> Result<URL, FFmpegError> {
        var config = OperationConfig()
        configure(&config)
        let done = expectation(description: operation.name)
        var result: Result<URL, FFmpegError>?
        executor.execute(operation: operation, file: try mediaFile(url), config: config) {
            result = $0
            done.fulfill()
        }
        if XCTWaiter.wait(for: [done], timeout: timeout) != .completed {
            executor.cancel()
            // A stuck ffmpeg ignores the cancel and is killed a moment later. Wait for that: if the
            // test run ended first, ffmpeg would stay behind and use a whole CPU core for days.
            let deadline = Date(timeIntervalSinceNow: FFmpegRun.stopTimeout + 3)
            while result == nil, Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) }
            result = nil
        }
        return try XCTUnwrap(result, "\(operation.name) didn't finish")
    }

    private func probe(_ entries: String, _ url: URL) -> [String] {
        let output = try? tool("ffprobe", ["-v", "error", "-show_entries", entries, "-of", "csv=p=0", url.path]).output
        return (output ?? "").split(whereSeparator: \.isNewline).map(String.init)
    }

    private func duration(_ url: URL) -> Double? { probe("format=duration", url).first.flatMap(Double.init) }

    private func audioTracks(_ url: URL) -> [String] {
        probe("stream=codec_type,codec_name", url).filter { $0.contains("audio") }
    }

    /// How loud one tone is in the sound a player would pick, in dB
    private func level(_ hertz: Int, _ url: URL) throws -> Double {
        let output = try tool("ffmpeg", ["-nostdin", "-hide_banner", "-i", url.path, "-vn",
                                         "-af", "bandpass=f=\(hertz):t=h:w=30,volumedetect", "-f", "null", "-"]).output
        let text = try XCTUnwrap(output.components(separatedBy: "mean_volume: ").last?.split(separator: " ").first)
        return try XCTUnwrap(Double(text))
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    /// Replaces ffmpeg with a script. "$last" is the output path and "$real" the real ffmpeg.
    private func useFakeFFmpeg(_ script: String) throws {
        let folder = dir.appendingPathComponent("fake")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("ffmpeg").path
        try "#!/bin/bash\nhere='\(folder.path)'; real='\(tools)/ffmpeg'; last=\"${@: -1}\"\n\(script)\n"
            .write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("ffprobe").path,
                                                   withDestinationPath: "\(tools)/ffprobe")
        service.searchFolders = [folder.path]
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) {
        let met = expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)
        wait(for: [met], timeout: timeout)
    }

    // MARK: - Merge

    func testMergeKeepsClipsWithApostrophes() throws {
        let first = try video("Bob's shoot/first.mp4")
        let second = try video("Santi's clip.mp4")
        let output = try run(.mergeVideos, first) { $0.videosToMerge = [second] }.get()
        XCTAssertEqual(try XCTUnwrap(duration(output)), 2, accuracy: 0.2)
    }

    func testMergeFailsWhenAClipCannotBeOpened() throws {
        let first = try video("first.mp4")
        let gone = dir.appendingPathComponent("gone.mp4")
        XCTAssertThrowsError(try run(.mergeVideos, first) { $0.videosToMerge = [gone] }.get())
        XCTAssertEqual(try names(), ["first.mp4"], "A merge that lost a clip shouldn't leave a file")
    }

    func testMergeRefusesNameWithLineBreak() throws {
        let first = try video("first.mp4")
        let second = try video("two\nlines.mp4")
        XCTAssertThrowsError(try run(.mergeVideos, first) { $0.videosToMerge = [second] }.get())
    }

    func testMergeRemovesItsClipList() throws {
        let clip = try video("first.mp4")
        let temporary = FileManager.default.temporaryDirectory.path
        func lists() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: temporary).filter { $0.hasPrefix("concat_") })
        }
        let before = try lists()
        _ = try run(.mergeVideos, clip) { $0.videosToMerge = [clip] }.get()
        XCTAssertEqual(try lists(), before)
    }

    // MARK: - Trim

    func testTrimKeepsTheChosenPart() throws {
        let clip = try video("clip.mp4", seconds: 6)
        let middle = try run(.trim, clip) { $0.trimStart = 2; $0.trimEnd = 5 }.get()
        XCTAssertEqual(try XCTUnwrap(duration(middle)), 3, accuracy: 0.15)
        let start = try run(.trim, clip) { $0.trimEnd = 4 }.get()
        XCTAssertEqual(try XCTUnwrap(duration(start)), 4, accuracy: 0.15)
        let end = try run(.trim, clip) { $0.trimStart = 4 }.get()
        XCTAssertEqual(try XCTUnwrap(duration(end)), 2, accuracy: 0.15)
    }

    // MARK: - Finding ffmpeg

    func testFindsFFmpegFullAndItsFFprobe() throws {
        let defaults = originalFolders
        let full = try XCTUnwrap(defaults.firstIndex(of: "/opt/homebrew/opt/ffmpeg-full/bin"))
        XCTAssertLessThan(full, try XCTUnwrap(defaults.firstIndex(of: "/opt/homebrew/bin")))
        XCTAssertTrue(defaults.contains("/usr/local/opt/ffmpeg-full/bin"))

        let folders = ["opt/ffmpeg-full/bin", "bin"].map { dir.appendingPathComponent($0) }
        service.searchFolders = folders.map(\.path)
        for folder in folders.reversed() {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: folder.appendingPathComponent("ffmpeg").path, contents: nil)
            XCTAssertEqual(service.ffmpegPath, folder.appendingPathComponent("ffmpeg").path)
            XCTAssertEqual(service.ffprobePath, folder.appendingPathComponent("ffprobe").path)
        }

        // The start screen looks in the same folders
        try FileManager.default.removeItem(at: folders[1])
        let state = AppState()
        waitUntil { state.hasCheckedFFmpeg }
        XCTAssertTrue(state.ffmpegInstalled)
        service.searchFolders = [dir.path]
        state.checkFFmpegInstallation()
        waitUntil { !state.ffmpegInstalled }
    }

    func testBurnSubtitles() throws {
        guard try tool("ffmpeg", ["-hide_banner", "-filters"]).output.contains(" subtitles ") else {
            throw XCTSkip("This ffmpeg can't burn subtitles")
        }
        let clip = try video("clip.mp4")
        for name in ["plain.srt", "Santi's [cut], 50%: a;b.srt"] {
            let subtitles = dir.appendingPathComponent(name)
            try "1\n00:00:00,000 --> 00:00:01,000\nHELLO\n".write(to: subtitles, atomically: true, encoding: .utf8)
            let output = try run(.burnSubtitles, clip) { $0.subtitleFile = subtitles }.get()
            XCTAssertEqual(try XCTUnwrap(duration(output)), 1, accuracy: 0.2, name)
        }
    }

    // MARK: - Frames

    func testExtractFramesInAllModes() throws {
        let clip = try video("clip.mp4", seconds: 4)
        for (mode, count) in [(FrameExtractionMode.totalFrames, 8), (.everyNSeconds, 4), (.everyNFrames, 2)] {
            _ = try run(.extractFrames, clip) {
                $0.frameExtractionMode = mode
                $0.frameCount = 8
                $0.frameIntervalFrames = 20
            }.get()
            let frames = try names().filter { $0.hasSuffix(".png") }
            XCTAssertEqual(frames.count, count, "\(mode)")
            for name in frames { try FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }

    // MARK: - Cancel

    /// The first ffmpeg takes a second to stop, the next ones are real
    private let slowToStop = """
        if mkdir "$here/first" 2>/dev/null; then
          echo partial > "$last"
          trap 'sleep 1; exit 255' TERM
          while :; do sleep 0.05; done
        fi
        exec "$real" "$@"
        """

    func testCancelledJobLeavesTheNextOneAlone() throws {
        let clip = try video("clip.mp4")
        let file = try mediaFile(clip)
        try useFakeFFmpeg(slowToStop)
        let output = dir.appendingPathComponent("clip-compressed.mp4")

        let first = expectation(description: "first job")
        executor.execute(operation: .compress, file: file, config: OperationConfig()) { result in
            if case .success = result { XCTFail("A cancelled job didn't work") }
            XCTAssertTrue(self.executor.isProcessing, "The second job is still running")
            XCTAssertNil(self.executor.error)
            first.fulfill()
        }
        waitUntil { ((try? Data(contentsOf: output)) ?? Data()).count > 0 }
        executor.cancel()
        XCTAssertFalse(executor.isProcessing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "Gone at once, in case the app quits now")

        let second = try run(.compress, clip).get()
        wait(for: [first], timeout: 1)
        XCTAssertEqual(second.lastPathComponent, "clip-compressed.mp4")
        XCTAssertEqual(try XCTUnwrap(duration(second)), 1, accuracy: 0.2)
        XCTAssertEqual(try names(), ["clip-compressed.mp4", "clip.mp4", "fake"])
    }

    func testCancelledBatchLeavesTheNextOneAlone() throws {
        let files = try ["a.mp4", "b.mp4", "c.mp4"].map { BatchFile(mediaFile: try mediaFile(try video($0))) }
        try useFakeFFmpeg(slowToStop)
        let state = AppState()
        state.files = files
        let batch = BatchExecutor.shared
        defer { batch.reset() }

        batch.execute(files: files, operation: .compress, config: OperationConfig(), appState: state) {
            XCTFail("The first batch was replaced")
        }
        waitUntil { FileManager.default.fileExists(atPath: self.dir.path + "/fake/first") }
        batch.cancel()

        // Without the first file, which was being processed
        let done = expectation(description: "second batch")
        batch.execute(files: Array(files[1...]), operation: .compress, config: OperationConfig(), appState: state) {
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        XCTAssertEqual(batch.successCount, 2)
        XCTAssertEqual(batch.failureCount, 0)
        XCTAssertEqual(state.files.map(\.status), [.failed, .completed, .completed])
        XCTAssertEqual(try names(), ["a.mp4", "b-compressed.mp4", "b.mp4", "c-compressed.mp4", "c.mp4", "fake"])
    }

    func testCancelEndsAnFFmpegThatIgnoresIt() throws {
        let clip = try video("clip.mp4")
        let file = BatchFile(mediaFile: try mediaFile(clip))
        try useFakeFFmpeg("trap '' TERM; echo $$ > \"$here/pid\"; echo partial > \"$last\"; while :; do sleep 0.05; done")

        // Somebody else's ffmpeg
        let other = Process()
        other.executableURL = dir.appendingPathComponent("fake/ffmpeg")
        other.arguments = [dir.appendingPathComponent("fake/other").path]
        try other.run()
        defer { kill(other.processIdentifier, SIGKILL) }
        waitUntil { FileManager.default.fileExists(atPath: self.dir.path + "/fake/other") }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("fake/pid"))

        let state = AppState()
        state.files = [file]
        let batch = BatchExecutor.shared
        defer { batch.reset() }
        batch.execute(files: [file], operation: .compress, config: OperationConfig(), appState: state) {
            XCTFail("Cancel shouldn't bring up the result screen for a job that never answered it before")
        }
        var pid: pid_t = 0
        waitUntil {
            pid = pid_t((try? String(contentsOfFile: self.dir.path + "/fake/pid"))?.trimmingCharacters(in: .newlines) ?? "") ?? 0
            return pid > 0
        }
        batch.cancel()
        waitUntil(6) { kill(pid, 0) != 0 }
        waitUntil { state.files[0].status == .failed }
        XCTAssertTrue(other.isRunning, "Only the app's own ffmpeg may be stopped")
        XCTAssertEqual(try names(), ["clip.mp4", "fake"])
    }

    // MARK: - Existing files

    func testSecondSplitKeepsPiecesFromTheFirst() throws {
        let clip = try video("clip.mp4", seconds: 4)
        _ = try run(.splitBySeconds, clip) { $0.splitSeconds = 1 }.get()
        for name in ["clip-part000.mp4", "clip-part001.mp4"] {
            try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        let kept = dir.appendingPathComponent("clip-part002.mp4")
        try Data("KEEP".utf8).write(to: kept)

        _ = try run(.splitBySeconds, clip) { $0.splitSeconds = 1 }.get()
        XCTAssertEqual(try Data(contentsOf: kept), Data("KEEP".utf8))
        XCTAssertEqual(try names().filter { $0.hasSuffix("-2.mp4") }.count, 4)
    }

    func testSecondFrameExportKeepsFramesFromTheFirst() throws {
        let clip = try video("clip.mp4", seconds: 3)
        let kept = dir.appendingPathComponent("clip-frame0003.png")
        try Data("KEEP".utf8).write(to: kept)
        _ = try run(.extractFrames, clip).get()
        XCTAssertEqual(try Data(contentsOf: kept), Data("KEEP".utf8))
        XCTAssertEqual(try names().filter { $0.hasSuffix("-2.png") }.count, 3)
    }

    func testNumberedSetIsFoundInAFolderThatCannotBeListed() throws {
        let folder = dir.appendingPathComponent("drop")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("KEEP".utf8).write(to: folder.appendingPathComponent("clip-part000.mp4"))
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let output = service.generateOutputPath(from: folder.appendingPathComponent("clip.mp4"), suffix: "-part%03d")
        XCTAssertEqual(output.lastPathComponent, "clip-part%03d-2.mp4")
    }

    func testFailedSplitRemovesOnlyItsOwnPieces() throws {
        let clip = try video("clip.mp4")
        // Writes two pieces, then fails. Meanwhile somebody puts an older file next to them.
        try useFakeFFmpeg("""
            for i in 000 001; do echo piece > "${last/\\%03d/$i}"; done
            echo KEEP > "${last/\\%03d/777}"; touch -t 200101010000 "${last/\\%03d/777}"
            exit 1
            """)
        XCTAssertThrowsError(try run(.splitBySeconds, clip).get())
        XCTAssertEqual(try names(), ["clip-part777.mp4", "clip.mp4", "fake"])
    }

    func testNumberPatternInTheUsersOwnName() throws {
        let clip = try video("shot%03d.mp4", seconds: 2)
        let original = try Data(contentsOf: clip)
        let kept = ["shot%03d-compressed.mp4", "shot001-contact.jpg", "shot%03d-contact.jpg"].map { dir.appendingPathComponent($0) }
        for url in kept { try Data("KEEP".utf8).write(to: url) }

        let copy = try run(.changeContainer, clip) { $0.targetFormat = "mp4" }.get()
        XCTAssertEqual(try Data(contentsOf: clip), original, "The original must survive its own conversion")
        XCTAssertEqual(copy.lastPathComponent, "shot%03d-2.mp4")
        XCTAssertEqual(try run(.compress, clip).get().lastPathComponent, "shot%03d-compressed-2.mp4")
        XCTAssertGreaterThan(try Data(contentsOf: try run(.contactSheet, clip).get()).count, 100)
        for url in kept { XCTAssertEqual(try Data(contentsOf: url), Data("KEEP".utf8), url.lastPathComponent) }

        _ = try run(.splitBySeconds, clip) { $0.splitSeconds = 1 }.get()
        XCTAssertEqual(try names().filter { $0.hasPrefix("shot%03d-part") }, ["shot%03d-part000.mp4", "shot%03d-part001.mp4"])
    }

    func testSplitNameWithPercentSign() throws {
        let clip = try video("50% off.mp4", seconds: 2)
        _ = try run(.splitBySeconds, clip) { $0.splitSeconds = 1 }.get()
        XCTAssertEqual(try names(), ["50% off-part000.mp4", "50% off-part001.mp4", "50% off.mp4"])
    }

    func testEmptyResultIsAFailure() throws {
        let clip = try video("clip.mp4")
        try useFakeFFmpeg("rm -f \"$last\"; exit 0")
        XCTAssertThrowsError(try run(.compress, clip).get())
    }

    // MARK: - Tracks

    func testLosslessCopiesKeepEveryAudioTrack() throws {
        let clip = try video("clip.mp4", seconds: 2, tones: [300, 1000])
        let mkv = try run(.changeContainer, clip) { $0.targetFormat = "mkv" }.get()
        XCTAssertEqual(audioTracks(mkv).count, 2)
        XCTAssertEqual(audioTracks(try run(.changeContainer, mkv) { $0.targetFormat = "mov" }.get()).count, 2)
        XCTAssertEqual(audioTracks(try run(.trim, clip) { $0.trimEnd = 1 }.get()).count, 2)
    }

    /// A video whose second audio track has a format label ffmpeg doesn't know, like Apple's spatial audio
    private func spatialVideo(_ name: String) throws -> URL {
        let url = try video(name, seconds: 2, tones: [300, 1000], extra: ["-c:a", "aac", "-f", "mov"])
        var data = try Data(contentsOf: url)
        // The label is in three places per track, and the AAC settings must not be found either
        for (label, other) in [("mp4a", "apac"), ("mp4a", "apac"), ("mp4a", "apac"), ("esds", "free")] {
            data.replaceSubrange(try XCTUnwrap(data.range(of: Data(label.utf8), options: .backwards)), with: Data(other.utf8))
        }
        try data.write(to: url)
        XCTAssertEqual(audioTracks(url).count, 2)
        XCTAssertEqual(audioTracks(url).filter { $0.contains("aac") }.count, 1)
        return url
    }

    func testContainerChangeStillWorksWhenATrackDoesNotFit() throws {
        let clip = try video("clip.mkv", tones: [300, 1000], extra: ["-c:a:0", "aac", "-c:a:1", "truehd", "-strict", "-2"])
        XCTAssertEqual(audioTracks(try run(.changeContainer, clip).get()).count, 1)
        let voice = try video("voice.mkv", tones: [300, 1000], extra: ["-c:a:0", "aac", "-c:a:1", "libmp3lame", "-ar:a:1", "8000"])
        XCTAssertEqual(audioTracks(try run(.changeContainer, voice).get()).count, 1)
        let spatial = try spatialVideo("spatial.mov")
        for format in ["mkv", "mp4"] {
            let output = try run(.changeContainer, spatial) { $0.targetFormat = format }.get()
            XCTAssertEqual(audioTracks(output).count, 1, format)
            XCTAssertGreaterThan(try level(300, output), -40, format)
        }
    }

    func testMKVKeepsTheTracksItCanHold() throws {
        for codec in ["libmp3lame", "ac3", "eac3", "flac", "alac", "libopus", "dca", "truehd", "pcm_s16le", "pcm_s24le"] {
            let clip = try video("\(codec).mkv", tones: [300, 1000], extra: ["-c:a:0", "aac", "-c:a:1", codec, "-strict", "-2"])
            XCTAssertEqual(audioTracks(try run(.trim, clip) { $0.trimEnd = 1 }.get()).count, 2, codec)
        }
    }

    func testM4VWithTracksItCannotCopyStillWorks() throws {
        let overlay = try video("overlay.mp4", tones: [2500])
        for (codec, tracks) in [("eac3", 1), ("libmp3lame", 1), ("ac3", 2)] {
            let clip = try video("\(codec).m4v", seconds: 2, tones: [300, 1000], extra: ["-c:a:0", "aac", "-c:a:1", codec, "-f", "mp4"])
            let results = [try run(.trim, clip) { $0.trimEnd = 1 }, try run(.videoSummary, clip),
                           try run(.pictureInPicture, clip) { $0.pipVideo = overlay }]
            for result in results {
                XCTAssertEqual(audioTracks(try result.get()).count, tracks, codec)
                XCTAssertGreaterThan(try level(300, try result.get()), -40, codec)
            }
        }
    }

    func testContainerChangeTagsHEVCForApplePlayers() throws {
        let clip = try video("clip.mkv", extra: ["-c:v", "libx265", "-x265-params", "log-level=error", "-c:a", "aac"])
        for format in ["mp4", "mov"] {
            let output = try run(.changeContainer, clip) { $0.targetFormat = format }.get()
            XCTAssertTrue(probe("stream=codec_tag_string", output).contains("hvc1"))
            XCTAssertTrue(AVURLAsset(url: output).isPlayable)
        }
    }

    func testAudioLayerUsesTheChosenFile() throws {
        let layer = try make("layer.wav", ["-f", "lavfi", "-i", "sine=2500:d=3:r=44100"])
        let clip = try video("clip.mp4", seconds: 2, tones: [300, 1000])
        let mixed = try run(.addAudioLayer, clip) { $0.secondaryFile = layer }.get()
        XCTAssertGreaterThan(try level(2500, mixed), -40)
        XCTAssertGreaterThan(try level(300, mixed), -40)

        let silent = try video("silent.mp4", seconds: 2, tones: [])
        let added = try run(.addAudioLayer, silent) { $0.secondaryFile = layer }.get()
        XCTAssertGreaterThan(try level(2500, added), -40)
        XCTAssertEqual(try XCTUnwrap(duration(added)), 2, accuracy: 0.15)
    }

    func testPictureInPictureKeepsTheMainSoundAndLength() throws {
        let main = try video("main.mp4", seconds: 2, tones: [300])
        let overlay = try video("overlay.mp4", seconds: 4, tones: [2500], extra: ["-c:a", "aac", "-ac", "2"])
        let output = try run(.pictureInPicture, main) { $0.pipVideo = overlay }.get()
        XCTAssertEqual(try XCTUnwrap(duration(output)), 2, accuracy: 0.15)
        XCTAssertGreaterThan(try level(300, output), -40)
        XCTAssertLessThan(try level(2500, output), -50)

        // A second track that can't be copied doesn't stop the job or bring in the overlay's sound
        let spatial = try run(.pictureInPicture, try spatialVideo("spatial.m4v")) { $0.pipVideo = overlay }.get()
        XCTAssertEqual(audioTracks(spatial).count, 1)
        XCTAssertGreaterThan(try level(300, spatial), -40)
        XCTAssertLessThan(try level(2500, spatial), -50)

        let two = try video("two.mp4", seconds: 2, tones: [300, 1000])
        XCTAssertEqual(audioTracks(try run(.pictureInPicture, two) { $0.pipVideo = overlay }.get()).count, 2)
    }

    func testSpeedAndSummaryWorkWithoutSound() throws {
        let clip = try video("clip.mp4", seconds: 10, tones: [])
        XCTAssertEqual(try XCTUnwrap(duration(try run(.speedChange, clip).get())), 5, accuracy: 0.3)
        XCTAssertEqual(try XCTUnwrap(duration(try run(.videoSummary, clip) { $0.summaryDuration = 5 }.get())), 5, accuracy: 0.3)
    }

    func testExtractAudioPicksAFormatThatFits() throws {
        let cases: [(name: String, codec: [String], result: String)] = [
            ("aac.mp4", ["-c:a", "aac"], "aac"), ("aac.mkv", ["-c:a", "aac"], "aac"),
            ("mp3.avi", ["-c:a", "libmp3lame"], "mp3"), ("pcm.mov", ["-c:a", "pcm_s16le"], "wav"),
            ("big.mov", ["-c:a", "pcm_s24be"], "wav"), ("ac3.mkv", ["-c:a", "ac3"], "ac3"),
            ("opus.mkv", ["-c:a", "libopus"], "opus"), ("dts.mkv", ["-c:a", "dca", "-strict", "-2"], "m4a")
        ]
        for item in cases {
            let output = try run(.extractAudio, try video(item.name, extra: item.codec)).get()
            XCTAssertEqual(output.pathExtension, item.result, item.name)
            XCTAssertEqual(try XCTUnwrap(duration(output)), 1, accuracy: 0.3, item.name)
        }
    }

    func testCompressAndProxyWorkForWebM() throws {
        let clip = try make("clip.webm", ["-f", "lavfi", "-i", "testsrc2=s=160x90:r=10:d=1", "-f", "lavfi", "-i", "sine=440:d=1",
                                          "-c:v", "libvpx", "-c:a", "libopus"])
        for operation in [Operation.compress, .createProxy] {
            let output = try run(operation, clip).get()
            XCTAssertEqual(output.pathExtension, "mp4")
            XCTAssertEqual(try XCTUnwrap(duration(output)), 1, accuracy: 0.2)
        }
    }

    // MARK: - Audio quality

    func testVolumeToolsKeepTheSourceQuality() throws {
        let wav = try make("wide.wav", ["-f", "lavfi", "-i", "sine=440:d=2:r=44100", "-c:a", "pcm_s24le"])
        let mp3 = try make("good.mp3", ["-f", "lavfi", "-i", "sine=440:d=2:r=44100", "-ac", "2", "-b:a", "320k"])
        let small = try make("small.mp3", ["-f", "lavfi", "-i", "sine=440:d=2:r=44100", "-ac", "2", "-b:a", "96k"])
        for operation in [Operation.normalizeAudio, .adjustVolume, .removeSilence] {
            XCTAssertEqual(probe("stream=codec_name,sample_rate", try run(operation, wav).get()), ["pcm_s24le,44100"], operation.name)
            XCTAssertEqual(probe("stream=sample_rate,bit_rate", try run(operation, mp3).get()), ["44100,320000"], operation.name)
            XCTAssertEqual(probe("stream=sample_rate,bit_rate", try run(operation, small).get()), ["44100,128000"], operation.name)
        }
    }

    func testProResKeeps24BitSound() throws {
        let deep = try run(.convertToProRes, try video("deep.mov", extra: ["-c:a", "pcm_s24le"])).get()
        XCTAssertTrue(probe("stream=codec_name", deep).contains("pcm_s24le"))
        let normal = try run(.convertToProRes, try video("normal.mov")).get()
        XCTAssertTrue(probe("stream=codec_name", normal).contains("pcm_s16le"))
    }

    func testMusicFilesKeepTheirCoverArt() throws {
        let cover = try make("cover.png", ["-f", "lavfi", "-i", "color=red:s=64x64:d=1", "-frames:v", "1"])
        let sound = ["-f", "lavfi", "-i", "sine=440:d=1:r=44100", "-i", cover.path, "-map", "0", "-map", "1",
                     "-c:v", "copy", "-disposition:v", "attached_pic"]
        let mp3 = try make("song.mp3", sound)
        let m4a = try make("song.m4a", sound + ["-c:a", "aac"])
        let flac = try make("song.flac", sound)
        let results = [
            try run(.convertAudioFormat, mp3) { $0.targetAudioFormat = "m4a" }, try run(.normalizeAudio, m4a),
            try run(.convertAudioFormat, flac) { $0.targetAudioFormat = "mp3" }, try run(.normalizeAudio, mp3),
            try run(.convertAudioFormat, m4a) { $0.targetAudioFormat = "flac" }
        ]
        for result in results {
            XCTAssertEqual(probe("stream=codec_name", try result.get()).last, "png")
        }
        for format in ["wav", "aac"] {
            let output = try run(.convertAudioFormat, mp3) { $0.targetAudioFormat = format }.get()
            XCTAssertEqual(probe("stream=codec_type", output), ["audio"])
        }
    }

    func testMotionJPEGVideoIsNotCoverArt() throws {
        let camera = try make("camera.mov", ["-f", "lavfi", "-i", "testsrc2=s=160x90:r=10:d=1", "-f", "lavfi", "-i", "sine=440:d=1",
                                             "-c:v", "mjpeg", "-c:a", "pcm_s16le"])
        let result = try run(.convertAudioFormat, camera) { $0.targetAudioFormat = "m4a" }.get()
        XCTAssertTrue(probe("stream=codec_name", result).contains("aac"))
    }

    // MARK: - Endless jobs

    /// A mono file whose sound starts after three seconds of digital silence
    private func silentStart(_ name: String, rate: Int, _ arguments: [String] = []) throws -> URL {
        let filter = "aevalsrc=0:d=3:s=\(rate)[a];sine=440:d=3:r=\(rate)[b];[a][b]concat=v=0:a=1"
        return try make(name, ["-f", "lavfi", "-i", filter] + arguments)
    }

    func testMonoSoundAfterSilenceDoesNotHangTheEncoder() throws {
        let memo = try silentStart("memo.wav", rate: 48_000)
        for format in ["m4a", "aac"] {
            _ = try run(.convertAudioFormat, memo, timeout: 10) { $0.targetAudioFormat = format }.get()
        }
        let picture = ["-f", "lavfi", "-i", "testsrc2=s=160x90:r=10:d=6", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "pcm_s16le"]
        for rate in [28_000, 32_000, 38_000] {
            let clip = try silentStart("clip\(rate).mkv", rate: rate, picture)
            for operation in [Operation.compress, .createProxy] {
                _ = try run(operation, clip, timeout: 10).get()
            }
        }
    }

    func testVoiceRecordingsAfterSilenceDoNotHangTheEncoder() throws {
        // Silence on both sides, so that it also comes before the sound after Reverse
        let filter = "aevalsrc=0:d=3:s=16000,asplit[a][c];aevalsrc=0.4*sin(2*PI*200*t)+0.2*sin(2*PI*3100*t):d=3:s=16000[b];"
            + "[a][b][c]concat=n=3:v=0:a=1"
        let voice = try make("voice.wav", ["-f", "lavfi", "-i", filter])
        let clip = try make("clip.mov", ["-i", voice.path, "-f", "lavfi", "-i", "testsrc2=s=160x90:r=10:d=9",
                                         "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "copy"])
        let silent = try video("silent.mp4", seconds: 6, tones: [])
        let results = [
            try run(.speedChange, clip, timeout: 10) { $0.speedMultiplier = 1.25 },
            try run(.videoSummary, clip, timeout: 10) { $0.summaryDuration = 5 },
            try run(.reverse, clip, timeout: 10),
            try run(.addAudioLayer, clip, timeout: 10) { $0.secondaryFile = voice },
            try run(.addAudioLayer, silent, timeout: 10) { $0.secondaryFile = voice },
            try run(.replaceAudio, silent, timeout: 10) { $0.secondaryFile = voice }
        ]
        for result in results { XCTAssertNoThrow(try result.get()) }
    }

    func testStereoStillConvertsAt192k() throws {
        let stereo = try make("stereo.wav", ["-f", "lavfi", "-i", "anoisesrc=d=2:r=44100:a=0.3", "-ac", "2"])
        let output = try run(.convertAudioFormat, stereo) { $0.targetAudioFormat = "m4a" }.get()
        XCTAssertEqual(try XCTUnwrap(probe("stream=bit_rate", output).first.flatMap(Int.init)), 192_000, accuracy: 20_000)
    }

    func testTypedZeroDoesNotFreezeOrFlood() throws {
        let clip = try video("clip.mp4", seconds: 12)
        let summary = try run(.videoSummary, clip) { $0.summaryDuration = 0 }.get()
        XCTAssertEqual(try XCTUnwrap(duration(summary)), 5, accuracy: 0.3)
        for speed in [0, -1, Double.infinity, .nan] {
            XCTAssertEqual(executor.buildAtempoFilter(speed: speed), "atempo=1.0")
        }

        _ = try run(.splitBySeconds, clip) { $0.splitSeconds = 0 }.get()
        XCTAssertEqual(try names().filter { $0.contains("-part") }.count, 12)
    }
}
