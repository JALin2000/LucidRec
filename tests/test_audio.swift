// Concatenated with the actual AudioCapture.swift by run_swift_tests.sh,
// so private audio conversion/recording helpers can be tested offline.
@main struct CaptureUnitChecks {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("localverbatim-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = try CaptureTrack(source: "microphone", directory: directory, chunks: directory)
        var chunks: [AudioChunk] = []
        for block in 0..<92 {
            let offset = block * 4000
            let samples = (0..<4000).map { Float(sin(Double(offset + $0) * 2 * .pi * 440 / 16000)) * 0.25 }
            try track.append(samples, at: Double(offset) / 16000, onChunk: { chunks.append($0) })
        }
        try track.finish(onChunk: { chunks.append($0) })
        precondition(chunks.count == 2, "expected overlapping full and partial chunks")
        precondition(chunks[0].start == 0 && chunks[0].end == 18)
        precondition(chunks[1].start == 17.25 && chunks[1].end == 23)
        let silence = try CaptureTrack(source: "system", directory: directory, chunks: directory)
        var silentChunks = 0
        try silence.pad(to: 368000, onChunk: { _ in silentChunks += 1 })
        try silence.finish(onChunk: { _ in silentChunks += 1 })
        precondition(silentChunks == 0)
        let microphoneData = try Data(contentsOf: directory.appendingPathComponent("microphone.wav"))
        let systemData = try Data(contentsOf: directory.appendingPathComponent("system.wav"))
        precondition(microphoneData.count == 44 + 368000 * 2)
        precondition(systemData.count == microphoneData.count)
        precondition(systemData.dropFirst(44).allSatisfy { $0 == 0 })
        var blocked = false
        do { _ = try PCM16WaveWriter(url: directory.appendingPathComponent("microphone.wav")) }
        catch { blocked = true }
        let retained = try Data(contentsOf: directory.appendingPathComponent("microphone.wav"))
        precondition(blocked && retained == microphoneData, "exclusive creation must preserve prior audio")

        var pause = [Float](repeating: 0.12, count: AudioWindowing.maximumFrames)
        let gapStart = 204_160 // 12.76 seconds
        let gapEnd = 218_880 // 13.68 seconds; not the midpoint of the pause
        pause.replaceSubrange(gapStart..<gapEnd, with: repeatElement(Float(0), count: gapEnd - gapStart))
        let cut = AudioWindowing.boundary(pcm16: AudioWindowing.pcm16(pause))
        precondition(cut.frames == gapEnd && cut.overlap == 12_000)
        precondition(cut.advance >= gapStart, "overlap must remain inside the pause")
        var shorter = [Float](repeating: 0.12, count: AudioWindowing.maximumFrames)
        shorter.replaceSubrange(160_000..<170_400, with: repeatElement(Float(0), count: 10_400))
        let shortCut = AudioWindowing.boundary(pcm16: AudioWindowing.pcm16(shorter))
        precondition(shortCut.frames == 170_400 && shortCut.overlap == 9_360)
        precondition(shortCut.advance > 160_000)
        let adaptive = try CaptureTrack(source: "adaptive", directory: directory, chunks: directory)
        var adaptiveChunks: [AudioChunk] = []
        try adaptive.append(pause, at: 0, onChunk: { adaptiveChunks.append($0) })
        try adaptive.finish(onChunk: { adaptiveChunks.append($0) })
        precondition(adaptiveChunks.count == 2)
        precondition(adaptiveChunks[0].end == 13.68 && adaptiveChunks[1].start == 12.93)
        // Optional real English/Mandarin recording, supplied explicitly by the
        // caller. It stays outside the source tree and is not copied or played.
        if let path = ProcessInfo.processInfo.environment["LOCALVERBATIM_BOUNDARY_FIXTURE"] {
            let fixture = try Data(contentsOf: URL(fileURLWithPath: path))
            let offset = Int(ProcessInfo.processInfo.environment["LOCALVERBATIM_BOUNDARY_OFFSET_FRAMES"] ?? "0") ?? 0
            let pcm = Data(fixture.dropFirst(44 + offset * 2).prefix(AudioWindowing.maximumFrames * 2))
            let actual = AudioWindowing.boundary(pcm16: pcm)
            let expected = Double(ProcessInfo.processInfo.environment["LOCALVERBATIM_BOUNDARY_EXPECTED_END"] ?? "13.68") ?? 13.68
            precondition(abs(Double(actual.frames) / 16000 - expected) <= 0.03, "real bilingual pause boundary: \(Double(actual.frames) / 16000)")
            print("PASS: real English/Mandarin pause ends at \(Double(actual.frames) / 16000) s; overlap stays in silence")
        }
        let converterTrack = try CaptureTrack(source: "convert", directory: directory, chunks: directory)
        let converted = try converterTrack.convert(audioSample(amplitudes: [0.25, 0.25]))
        precondition(converted.count >= 1100 && converted.count <= 1650, "unexpected resample length: \(converted.count)")
        precondition(converted.allSatisfy { $0.isFinite })
        precondition(converted.max()! > 0.20 && converted.max()! < 0.30)
        try converterTrack.append(converted + [.nan, .infinity, 100], at: 0, onChunk: { _ in })
        try converterTrack.finish(onChunk: { _ in })

        let rightOnlyTrack = try CaptureTrack(source: "right-only", directory: directory, chunks: directory)
        let rightOnly = try rightOnlyTrack.convert(audioSample(amplitudes: [0, 0.4]))
        precondition(rightOnly.max()! > 0.15, "Downmix dropped the right channel")
        try rightOnlyTrack.finish(onChunk: { _ in })
        print("PASS: conversion and right-channel downmix; archive integrity; fixed/adaptive pause-end boundaries; overlap within silence; partial tails; exclusive creation; nonfinite clipping")
        try await checkSingleSourceSinks(in: directory)
        try await checkResumedCapture(in: directory)
        try await checkResumeRollback(in: directory)
        try checkAppendRepairsHeader(in: directory)
        try await checkMediaImports(in: directory)
    }

    private static func checkResumedCapture(in directory: URL) async throws {
        let folder = directory.appendingPathComponent("resumed-capture")
        let chunks = MeetingFiles.chunks(in: folder)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
        let track = try CaptureTrack(source: "microphone", directory: folder, chunks: chunks)
        let baseFrame: Int64 = 20_000
        var firstChunks: [AudioChunk] = []
        try track.append([Float](repeating: 0.25, count: Int(baseFrame)), at: 0, onChunk: { firstChunks.append($0) })
        try track.finish(onChunk: { firstChunks.append($0) })
        let micURL = folder.appendingPathComponent("microphone.wav")
        let systemURL = folder.appendingPathComponent("system.wav")
        let original = try Data(contentsOf: micURL)
        let firstChunk = try Data(contentsOf: URL(fileURLWithPath: firstChunks[0].path))

        let microphone = try CaptureSink(directory: folder, sources: .microphone, resumeAtFrame: baseFrame)
        let secondChunks = await captureTake(microphone, sources: ["microphone"])
        let appended = try Data(contentsOf: micURL)
        let retainedChunk = try Data(contentsOf: URL(fileURLWithPath: firstChunks[0].path))
        let sharedFrame = Int64((appended.count - 44) / 2)
        precondition(retainedChunk == firstChunk && appended[44..<original.count] == original.dropFirst(44))
        precondition(secondChunks.map(\.id) == ["microphone-20000"])
        precondition(secondChunks[0].start == 1.25 && secondChunks[0].end == Double(sharedFrame) / 16_000)
        precondition(appended.prefix(44) == waveHeader(for: appended))

        let both = try CaptureSink(directory: folder, sources: .both, resumeAtFrame: sharedFrame)
        let thirdChunks = await captureTake(both, sources: ["microphone", "system"])
        let microphoneAudio = try Data(contentsOf: micURL)
        let systemAudio = try Data(contentsOf: systemURL)
        let nextFrame = Int64((systemAudio.count - 44) / 2)
        precondition(microphoneAudio.count == systemAudio.count && microphoneAudio[44..<appended.count] == appended.dropFirst(44))
        precondition(systemAudio[44..<appended.count].allSatisfy { $0 == 0 } && systemAudio[appended.count...].contains { $0 != 0 })
        precondition(Set(thirdChunks.map(\.id)) == ["microphone-\(sharedFrame)", "system-\(sharedFrame)"])
        precondition(thirdChunks.allSatisfy { $0.start == Double(sharedFrame) / 16_000 && $0.end == Double(nextFrame) / 16_000 })

        let systemOnly = try CaptureSink(directory: folder, sources: .system, resumeAtFrame: nextFrame)
        let fourthChunks = await captureTake(systemOnly, sources: ["system"])
        let paddedMicrophone = try Data(contentsOf: micURL)
        let appendedSystem = try Data(contentsOf: systemURL)
        precondition(fourthChunks.map(\.id) == ["system-\(nextFrame)"])
        precondition(paddedMicrophone.count == appendedSystem.count && paddedMicrophone.count > microphoneAudio.count)
        precondition(paddedMicrophone[44..<microphoneAudio.count] == microphoneAudio.dropFirst(44))
        precondition(paddedMicrophone[microphoneAudio.count...].allSatisfy { $0 == 0 })
        precondition(appendedSystem[44..<systemAudio.count] == systemAudio.dropFirst(44))
        precondition(paddedMicrophone.prefix(44) == waveHeader(for: paddedMicrophone) &&
                     appendedSystem.prefix(44) == waveHeader(for: appendedSystem))
        print("PASS: resumed WAV append, absolute live chunks, and silence alignment when switching sources")
    }

    private static func captureTake(_ sink: CaptureSink, sources: [String]) async -> [AudioChunk] {
        var chunks: [AudioChunk] = []
        var failure: Error?
        sink.onChunk = { chunks.append($0) }
        sink.onFailure = { failure = $0 }
        sink.setOriginToNow()
        let stoppedAt = CMClockGetTime(CMClockGetHostTimeClock()).seconds + 0.5
        sink.queue.async {
            for source in sources {
                sink.handleSampleBuffer(audioSample(amplitudes: [0.4, 0.4]), source: source)
            }
        }
        await sink.finish(padToNow: true, stoppedAt: stoppedAt)
        precondition(failure == nil, failure?.localizedDescription ?? "")
        return chunks
    }

    private static func checkResumeRollback(in directory: URL) async throws {
        let folder = directory.appendingPathComponent("resume-rollback")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let micURL = folder.appendingPathComponent("microphone.wav")
        let systemURL = folder.appendingPathComponent("system.wav")
        let writer = try PCM16WaveWriter(url: micURL)
        try writer.append([Float](repeating: 0.25, count: 16_000))
        try writer.close()
        let original = try Data(contentsOf: micURL)
        let sink = try CaptureSink(directory: folder, sources: .both, resumeAtFrame: 20_000)
        sink.onChunk = { _ in preconditionFailure("Padding emitted an ASR chunk") }
        await sink.finish(padToNow: false)
        let after = try Data(contentsOf: micURL)
        precondition(after == original && !FileManager.default.fileExists(atPath: systemURL.path))

        let invalid = Data(repeating: 9, count: 44)
        try invalid.write(to: systemURL, options: .withoutOverwriting)
        do {
            _ = try CaptureSink(directory: folder, sources: .both, resumeAtFrame: 20_000)
            preconditionFailure("Capture opened an invalid archive")
        } catch let error as CaptureError {
            precondition(error.localizedDescription.contains("system.wav"))
        }
        let micAfter = try Data(contentsOf: micURL)
        let systemAfter = try Data(contentsOf: systemURL)
        precondition(micAfter == original && systemAfter == invalid)
        print("PASS: failed resume restores the original WAV and removes a newly created source")
    }

    private static func checkAppendRepairsHeader(in directory: URL) throws {
        let url = directory.appendingPathComponent("checkpoint.wav")
        let original = try PCM16WaveWriter(url: url)
        precondition(original.isEmpty)
        try original.append([0.25, -0.25])
        try original.close()
        let wave = try Data(contentsOf: url)
        var incomplete = Data(wave.prefix(44))
        incomplete[4] = 36
        incomplete[40] = 0
        incomplete.append(wave.dropFirst(44))
        incomplete.append(0xFF)
        try incomplete.write(to: url, options: .atomic)

        let resumed = try PCM16WaveWriter(url: url, appendIfExists: true)
        let repaired = try Data(contentsOf: url)
        precondition(resumed.frameCount == 2 && !resumed.isEmpty && repaired == wave)
        try resumed.append([0.5])
        try resumed.close()
        let appended = try Data(contentsOf: url)
        precondition(appended.count == 50 && appended.prefix(44) == waveHeader(for: appended) &&
                     appended[44..<wave.count] == wave.dropFirst(44))
    }

    private static func waveHeader(for wave: Data) -> Data {
        var expected = Data(wave.prefix(44))
        for (offset, length) in [(4, wave.count - 8), (40, wave.count - 44)] {
            for byte in 0..<4 { expected[offset + byte] = UInt8(truncatingIfNeeded: length >> (byte * 8)) }
        }
        return expected
    }

    private static func checkSingleSourceSinks(in directory: URL) async throws {
        for (mode, source, excluded): (CaptureSourceMode, String, String) in [
            (.microphone, "microphone", "system"), (.system, "system", "microphone")
        ] {
            let folder = directory.appendingPathComponent(mode.rawValue + "-only")
            let sink = try CaptureSink(directory: folder, sources: mode)
            var chunks: [AudioChunk] = []
            var failure: Error?
            var frames: [String: Int64] = [:]
            sink.onChunk = { chunks.append($0) }
            sink.onFailure = { failure = $0 }
            sink.onFrames = { frames[$0] = $1 }
            sink.setOriginToNow()
            let stoppedAt = CMClockGetTime(CMClockGetHostTimeClock()).seconds + 2.5
            sink.queue.async {
                let sample = mode == .microphone
                    ? audioSample(amplitudes: [0, 0, 0, 0.4], integerPCM: true)
                    : audioSample(amplitudes: [0, 0.4])
                sink.handleSampleBuffer(sample, source: excluded)
                sink.handleSampleBuffer(sample, source: source)
            }
            await sink.finish(padToNow: true, stoppedAt: stoppedAt)
            precondition(failure == nil, failure?.localizedDescription ?? "")
            precondition(chunks.map(\.source) == [source] && frames[source, default: 0] > 0 && frames[excluded] == nil)
            let audio = try Data(contentsOf: folder.appendingPathComponent("\(source).wav"))
            precondition(audio.count > 44 + 32_000 * 2 && audio.dropFirst(44).contains { $0 != 0 })
            precondition(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(excluded).wav").path))
        }

        let retryFolder = directory.appendingPathComponent("empty-start")
        let empty = try CaptureSink(directory: retryFolder, sources: .microphone)
        await empty.finish(padToNow: false)
        let retry = try CaptureSink(directory: retryFolder, sources: .microphone)
        await retry.finish(padToNow: false)
        print("PASS: single-source sinks write only enabled tracks, downmix four-channel integer mic PCM, and release empty failed starts")
    }

    private static func checkMediaImports(in directory: URL) async throws {
        let extensions = ["mp4", "mov", "m4v", "mp3", "m4a", "wav", "aac", "flac", "aiff", "aif", "caf"]
        for ext in extensions {
            precondition(AudioImport.isSupported(directory.appendingPathComponent("source." + ext.uppercased())))
            let type = UTType(filenameExtension: ext)!
            precondition(AudioImport.allowedContentTypes.contains { type.conforms(to: $0) }, "Open panel excludes \(ext)")
        }
        precondition(!AudioImport.isSupported(URL(string: "https://example.com/source.wav")!))

        let wave = directory.appendingPathComponent("right-only.wav")
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            pcm.frameLength = 4_800
            for frame in 0..<Int(pcm.frameLength) {
                pcm.floatChannelData![0][frame] = 0
                pcm.floatChannelData![1][frame] = Float(sin(Double(frame) * 2 * .pi * 440 / 48_000)) * 0.4
            }
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let file = try AVAudioFile(forWriting: wave, settings: settings)
            try file.write(from: pcm)
        }
        let mp4 = directory.appendingPathComponent("right-only.mp4")
        let mov = directory.appendingPathComponent("right-only.mov")
        try await writeVideo(to: mp4, type: .mp4, withAudio: true)
        try await writeVideo(to: mov, type: .mov, withAudio: true)
        for source in [wave, mp4, mov] {
            let folder = directory.appendingPathComponent("import-\(source.pathExtension)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let imported = try await AudioImport.prepare(from: source, in: folder)
            let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            precondition(Set(entries) == ["imported.wav", MeetingFiles.workingDirectory], "An original media file was copied")
            precondition(FileManager.default.fileExists(atPath: source.path))
            precondition(imported.duration > 0.08 && imported.duration < 0.16, "Unexpected audio duration \(imported.duration)")
            let wav = try AVAudioFile(forReading: folder.appendingPathComponent("imported.wav"))
            precondition(wav.fileFormat.sampleRate == 16_000 && wav.fileFormat.channelCount == 1)
            precondition(wav.fileFormat.streamDescription.pointee.mBitsPerChannel == 16)
            let pcm = AVAudioPCMBuffer(pcmFormat: wav.processingFormat, frameCapacity: AVAudioFrameCount(wav.length))!
            try wav.read(into: pcm)
            let peak = UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)).max()!
            precondition(peak > 0.14 && peak < 0.29, "\(source.pathExtension) right-channel signal was lost or undownmixed (peak \(peak))")
            precondition(imported.chunks.count == 1 && imported.chunks[0].source == "imported")
            precondition(FileManager.default.fileExists(atPath: imported.chunks[0].path))
        }

        let silent = directory.appendingPathComponent("silent.mov")
        try await writeVideo(to: silent, type: .mov, withAudio: false)
        let folder = directory.appendingPathComponent("import-silent")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            _ = try await AudioImport.prepare(from: silent, in: folder)
            preconditionFailure("A video without audio was imported")
        } catch {
            precondition(error.localizedDescription == tr("该视频不包含可转写的音轨。", "This video does not contain an audio track to transcribe."))
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AudioImport.prepare(from: wave, in: folder)
        }
        do {
            _ = try await cancelled.value
            preconditionFailure("A cancelled import continued")
        } catch is CancellationError {}
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(leftovers.isEmpty)
        print("PASS: WAV, MP4 and MOV extraction, right-channel audio, PCM16 archive and chunks, silent video and cancellation")
    }

    private static func writeVideo(to url: URL, type: AVFileType, withAudio: Bool) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64
        ])
        writer.add(video)
        let audio = withAudio ? AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000
        ]) : nil
        if let audio { writer.add(audio) }
        precondition(writer.startWriting(), "Could not start fixture video writer")
        writer.startSession(atSourceTime: .zero)
        var pixel: CVPixelBuffer?
        precondition(CVPixelBufferPoolCreatePixelBuffer(nil, frames.pixelBufferPool!, &pixel) == kCVReturnSuccess)
        CVPixelBufferLockBaseAddress(pixel!, [])
        memset(CVPixelBufferGetBaseAddress(pixel!), 0, CVPixelBufferGetDataSize(pixel!))
        CVPixelBufferUnlockBaseAddress(pixel!, [])
        precondition(frames.append(pixel!, withPresentationTime: .zero))
        video.markAsFinished()
        if let audio {
            precondition(audio.append(audioSample(amplitudes: [0, 0.4])))
            audio.markAsFinished()
        }
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 10))
        await writer.finishWriting()
        if let error = writer.error { throw error }
        precondition(writer.status == .completed)
    }

    private static func audioSample(amplitudes: [Float], integerPCM: Bool = false) -> CMSampleBuffer {
        let channelCount = AVAudioChannelCount(amplitudes.count)
        let commonFormat: AVAudioCommonFormat = integerPCM ? .pcmFormatInt16 : .pcmFormatFloat32
        let layoutTag = channelCount > 2 ? kAudioChannelLayoutTag_DiscreteInOrder | channelCount : kAudioChannelLayoutTag_Stereo
        let layout = AVAudioChannelLayout(layoutTag: layoutTag)!
        let format = AVAudioFormat(commonFormat: commonFormat, sampleRate: 48_000,
                                   interleaved: integerPCM, channelLayout: layout)
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        pcm.frameLength = 4800
        for (channel, amplitude) in amplitudes.enumerated() {
            for i in 0..<4800 {
                let value = Float(sin(Double(i) * 2 * .pi * 440 / 48000)) * amplitude
                if integerPCM {
                    pcm.int16ChannelData![channel][i * pcm.stride] = Int16(value * Float(Int16.max))
                } else {
                    pcm.floatChannelData![channel][i] = value
                }
            }
        }
        var description: CMAudioFormatDescription?
        precondition(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description) == noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: description, sampleCount: 4800, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        precondition(CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList) == noErr)
        precondition(CMSampleBufferMakeDataReady(sample!) == noErr)
        return sample!
    }
}
