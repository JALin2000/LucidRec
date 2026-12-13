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
        checkRingCapacity()
        checkFormatPublication()
        checkChopDetector()
        try checkAudioBufferListConversion(in: directory)
        try await checkChopReconnect(in: directory)
        try await checkSystemAudioSink(in: directory)
        try await checkSystemAudioWatchdog(in: directory)
        try await checkPreMeetingStandby(in: directory)
        try await checkDisruptionReconnect(in: directory)
        try await checkMidCallSilence(in: directory)
        try await checkStalledReconnect(in: directory)
        try await checkSingleSourceSinks(in: directory)
        try await checkDeferredWatchdog(in: directory)
        try await checkResumedCapture(in: directory)
        try await checkResumeRollback(in: directory)
        try checkAppendRepairsHeader(in: directory)
        try await checkMediaImports(in: directory)
    }

    private static func checkRingCapacity() {
        let ring = SystemTapRingBuffer(slotCount: 3, maxPlanes: 2, maxSlotBytes: 23)
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        var value: UInt32 = 0
        withUnsafeMutablePointer(to: &value) { data in
            let valid = AudioBuffer(mNumberChannels: 1, mDataByteSize: 4, mData: data)
            list[0] = valid
            list[1] = valid
            for round in 0..<5 {
                for index in 0..<3 {
                    let time = round * 3 + index
                    data.pointee = UInt32(time)
                    precondition(ring.push(list.unsafePointer, presentationTime: Double(time)))
                }
                precondition(!ring.push(list.unsafePointer, presentationTime: -1))
                precondition(ring.droppedCount.load(ordering: .relaxed) == round + 1)
                var expected = round * 3
                let count = ring.drain { received, _, time in
                    precondition(time == Double(expected) && received.pointee.mNumberBuffers == 2)
                    for plane in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: received)) {
                        precondition(Int(bitPattern: plane.mData!) % 16 == 0 && plane.mDataByteSize == 4)
                        precondition(plane.mData!.load(as: UInt32.self) == expected)
                    }
                    expected += 1
                }
                precondition(count == 3)
            }
            // Eight bytes fit after the first four only if plane alignment is ignored.
            list[1].mDataByteSize = 8
            precondition(!ring.push(list.unsafePointer, presentationTime: -1))
            list[1] = valid
            list[1].mData = nil
            precondition(!ring.push(list.unsafePointer, presentationTime: -1))
            list[1] = valid
            list[1].mDataByteSize = 0
            precondition(!ring.push(list.unsafePointer, presentationTime: -1))
            for count: UInt32 in [0, 3] {
                list.unsafeMutablePointer.pointee.mNumberBuffers = count
                precondition(!ring.push(list.unsafePointer, presentationTime: -1))
            }
            list.unsafeMutablePointer.pointee.mNumberBuffers = 1
            precondition(ring.push(list.unsafePointer, presentationTime: 100))
            precondition(ring.drain { _, _, time in precondition(time == 100) } == 1)
        }
        print("PASS: ring wraps, aligns each plane, counts overflow, and recovers from invalid input")
    }

    private static func checkFormatPublication() {
        let ring = SystemTapRingBuffer(slotCount: 2, maxPlanes: 1, maxSlotBytes: 16)
        let writer = DispatchQueue(label: "test.format-publication")
        writer.async {
            for i: UInt32 in 1...20_000 {
                var format = AudioStreamBasicDescription()
                format.mSampleRate = Double(i)
                format.mChannelsPerFrame = i
                format.mBitsPerChannel = i
                ring.updateFormat(format)
            }
        }
        for _ in 0..<20_000 {
            let snapshot = ring.currentFormat()
            precondition(snapshot.mSampleRate == Double(snapshot.mChannelsPerFrame))
            precondition(snapshot.mChannelsPerFrame == snapshot.mBitsPerChannel)
        }
        writer.sync {}
        precondition(ring.currentFormat().mSampleRate == 20_000)
    }

    private static func checkChopDetector() {
        var detector = SystemAudioChopDetector()
        func observe(_ samples: [Float], _ time: Double) -> (Int, Int) {
            detector.observe(samples, at: time)
        }
        let zero = Float.zero
        // The run, its trailing low-level samples and the confirming peak span callbacks.
        precondition(observe([0.1] + Array(repeating: zero, count: 32), 10) == (0, 0))
        precondition(observe(Array(repeating: zero, count: 32) + [0.0003], 10.1) == (0, 0))
        precondition(observe([0.003], 10.2) == (1, 1))
        precondition(observe([], 11.3) == (0, 1))
        precondition(observe([], 12.3) == (0, 0))
        for length in [63, 64, 960, 961] {
            detector.reset()
            let counts = observe([0.01] + Array(repeating: zero, count: length) + [0.01], 15)
            precondition(counts.0 == ((64...960).contains(length) ? 1 : 0))
        }
        detector.reset()
        precondition(observe(Array(repeating: zero, count: 100) + [0.2], 20) == (0, 0))
        precondition(observe(Array(repeating: zero, count: 100) + [0.0003], 21) == (0, 0))
    }

    private static func checkAudioBufferListConversion(in directory: URL) throws {
        for interleaved in [true, false] {
            let stereo = pcmBuffer(amplitudes: [0, 0.4], interleaved: interleaved)
            precondition(stereo.audioBufferList.pointee.mNumberBuffers == (interleaved ? 1 : 2))
            let track = try CaptureTrack(source: "tap-\(interleaved)", directory: directory, chunks: directory)
            let first = try track.convert(audioBufferList: stereo.audioBufferList,
                                          asbd: stereo.format.streamDescription.pointee, averagingChannels: true)
            precondition((1100...1600).contains(first.count), "Unexpected number of resampled frames")
            precondition(first.max()! > 0.18 && first.max()! < 0.22, "Right channel was lost or undownmixed")

            let reference = try CaptureTrack(source: "tap-reference-\(interleaved)", directory: directory, chunks: directory)
            let referenceSamples = try reference.convert(audioBufferList: stereo.audioBufferList,
                                                         asbd: stereo.format.streamDescription.pointee, averagingChannels: true)
            try reference.appendContinuous(referenceSamples, onChunk: { _ in })
            try reference.finish(onChunk: { _ in })

            let ringTrack = try CaptureTrack(source: "ring-\(interleaved)", directory: directory, chunks: directory)
            let ring = SystemTapRingBuffer(slotCount: 2)
            ring.updateFormat(stereo.format.streamDescription.pointee)
            precondition(ring.push(stereo.audioBufferList, presentationTime: 10))
            for plane in UnsafeMutableAudioBufferListPointer(stereo.mutableAudioBufferList) {
                memset(plane.mData!, 0, Int(plane.mDataByteSize))
            }
            let mono = pcmBuffer(amplitudes: [0.5], interleaved: false, rate: 16_000, frames: 1_600)
            let switched = try track.convert(audioBufferList: mono.audioBufferList,
                                             asbd: mono.format.streamDescription.pointee, averagingChannels: true)
            let monoFrames = Int(mono.frameLength)
            precondition(first.count + switched.count == Int(reference.writtenFrames) + monoFrames)
            precondition(switched.suffix(monoFrames).max()! > 0.49)
            ring.updateFormat(mono.format.streamDescription.pointee)
            precondition(ring.push(mono.audioBufferList, presentationTime: 11))
            var times: [Double] = []
            ring.drain { list, asbd, time in
                times.append(time)
                let samples = try! ringTrack.convert(audioBufferList: list, asbd: asbd, averagingChannels: true)
                precondition(samples == (time == 10 ? first : switched), "Ring lost PCM or format-change tail")
            }
            precondition(times == [10, 11])
            try ringTrack.finish(onChunk: { _ in })

            mono.frameLength = 0
            precondition(!ring.push(mono.audioBufferList, presentationTime: 12))
            let empty = try track.convert(audioBufferList: mono.audioBufferList,
                                          asbd: mono.format.streamDescription.pointee, averagingChannels: true)
            precondition(empty.isEmpty)
            try track.finish(onChunk: { _ in })
        }
        print("PASS: CoreAudio buffer lists preserve right-only interleaved and planar audio, drain on format change, and skip empty buffers")
    }

    private static func checkSystemAudioSink(in directory: URL) async throws {
        let folder = directory.appendingPathComponent("tap-archive")
        let sink = try CaptureSink(directory: folder, sources: .system)
        var chunks: [AudioChunk] = []
        var frames: Int64 = 0
        sink.onChunk = { chunks.append($0) }
        sink.onFrames = { source, count in
            precondition(source == "system")
            frames = count
        }
        sink.onFailure = { preconditionFailure($0.localizedDescription) }
        let start = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        sink.setOriginToNow()
        sink.queue.async {
            let stereo = pcmBuffer(amplitudes: [0, 0.4], interleaved: true)
            sink.handleAudioBufferList(stereo.audioBufferList, asbd: stereo.format.streamDescription.pointee,
                                       presentationTime: start, source: "system")
        }
        await sink.finish(padToNow: false)
        let archive = folder.appendingPathComponent("system.wav")
        let file = try AVAudioFile(forReading: archive)
        precondition(file.fileFormat.sampleRate == 16_000 && file.fileFormat.channelCount == 1)
        precondition(file.fileFormat.streamDescription.pointee.mBitsPerChannel == 16)
        precondition(frames > 0 && (1500...1650).contains(file.length),
                     "Expected about 1600 archive frames, got \(file.length) (\(frames) from the callback)")
        precondition(chunks.map(\.id) == ["system-0"] && chunks[0].source == "system")
        precondition(chunks[0].start == 0 && chunks[0].end == Double(file.length) / 16_000)
        let audio = try Data(contentsOf: archive)
        let chunk = try Data(contentsOf: URL(fileURLWithPath: chunks[0].path))
        precondition(chunk == audio && audio.dropFirst(44).contains { $0 != 0 })
        print("PASS: CoreAudio callbacks write 16 kHz mono PCM16 archives and emit timed system chunks")
    }

    private static func checkSystemAudioWatchdog(in directory: URL) async throws {
        for mode in [CaptureSourceMode.system, .both] {
            let sink = try CaptureSink(directory: directory.appendingPathComponent("tap-warning-\(mode.rawValue)"),
                                       sources: mode, systemOnlyQuietThreshold: 0.1, dualSystemQuietThreshold: 0.2)
            var warnings: [String?] = []
            sink.onWarning = { warnings.append($0) }
            sink.onFailure = { preconditionFailure($0.localizedDescription) }
            sink.setOriginToNow()
            sink.queue.async {
                let start = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                let quiet = pcmBuffer(amplitudes: [0, 0], interleaved: true)
                sink.handleAudioBufferList(quiet.audioBufferList, asbd: quiet.format.streamDescription.pointee,
                                           presentationTime: start, source: "system")
                sink.checkAudio(now: start)
                precondition(warnings.isEmpty)
                if mode == .both {
                    sink.handleSampleBuffer(audioSample(amplitudes: [0, 0]), source: "microphone")
                    sink.checkAudio(now: start + 0.3)
                    precondition(warnings.isEmpty, "Dual capture must wait for microphone signal")
                    sink.handleSampleBuffer(audioSample(amplitudes: [0.4, 0.4]), source: "microphone")
                }
                sink.checkAudio(now: start + 0.3)
                sink.checkAudio(now: start + 0.4)
                precondition(warnings.count == 1 && warnings[0]?.contains(tr("仅系统音频录制", "System Audio Recording Only")) == true)

                let signal = pcmBuffer(amplitudes: [0, 0.4], interleaved: false)
                sink.handleAudioBufferList(signal.audioBufferList, asbd: signal.format.streamDescription.pointee,
                                           presentationTime: .nan, source: "system")
                precondition(warnings.count == 2 && warnings[1] == nil, "System signal must clear the warning immediately")
                sink.checkAudio(now: start + 0.5)
                precondition(warnings.count == 2, "The warning must stay cleared after signal arrives")
            }
            await sink.finish(padToNow: false)
        }

        // A short take can finish before the first recovery attempt. A longer take
        // can finish after playback ceases, while a requested reconnect is pending.
        for playbackStopped in [false, true] {
            let f = WatchdogFixture()
            let folder = directory.appendingPathComponent("tap-empty-finish-\(playbackStopped)")
            let sink = try f.makeSink(in: folder, mode: .system)
            f.tick(sink, at: 100, system: nil)
            if playbackStopped {
                f.tick(sink, at: 105, system: nil)
                precondition(f.requests == 1)
                f.outputRunning = false
                f.tick(sink, at: 106, system: nil)
            }
            precondition(f.failures.isEmpty && f.warnings.isEmpty)
            await sink.finish(padToNow: true, stoppedAt: playbackStopped ? 107 : 102.1)
            f.checkMissingSystemAudio()
        }

        for mode in [CaptureSourceMode.system, .both] {
            let f = WatchdogFixture()
            let folder = directory.appendingPathComponent("tap-no-handler-\(mode.rawValue)")
            let sink = try f.makeSink(in: folder, mode: mode)
            sink.onSystemReconnectNeeded = nil
            f.tick(sink, at: 100, system: nil)
            f.outputRunning = false
            f.tick(sink, at: 104, system: nil)
            f.outputRunning = true
            f.tick(sink, at: 105, system: nil, mic: mode == .both)
            f.tick(sink, at: 109.9, system: nil, mic: mode == .both)
            precondition(f.failures.isEmpty && f.warnings.isEmpty, "Playback must be continuous for the timeout")
            f.tick(sink, at: 110, system: nil, mic: mode == .both)
            if mode == .system {
                f.checkMissingSystemAudio()
            } else {
                precondition(f.failures.isEmpty && f.warnings.count == 1 && f.warnings[0] != nil)
            }
            await sink.finish(padToNow: true, stoppedAt: 111)
            if mode == .both { precondition(f.failures.isEmpty) }
        }
        print("PASS: digital silence warns and clears on signal, and active playback with no callbacks is diagnosed during capture and at stop")
    }

    private static func checkPreMeetingStandby(in directory: URL) async throws {
        for mode in [CaptureSourceMode.system, .both] {
            let f = WatchdogFixture()
            f.outputRunning = false
            let folder = directory.appendingPathComponent("standby-\(mode.rawValue)")
            let sink = try f.makeSink(in: folder, mode: mode)
            for time in 100...160 {
                f.tick(sink, at: Double(time), system: nil, mic: mode == .both)
            }
            await sink.finish(padToNow: true, stoppedAt: 161)
            precondition(f.requests == 0 && f.warnings.isEmpty && f.failures.isEmpty)
            let system = try Data(contentsOf: folder.appendingPathComponent("system.wav")).dropFirst(44)
            precondition(system.count == 61 * 16_000 * 2 && system.allSatisfy { $0 == 0 })
            if mode == .both {
                let mic = try Data(contentsOf: folder.appendingPathComponent("microphone.wav")).dropFirst(44)
                precondition(mic.count == system.count && mic.contains { $0 != 0 })
            }
        }

        let f = WatchdogFixture()
        let folder = directory.appendingPathComponent("delayed-meeting")
        let sink = try f.makeSink(in: folder, mode: .both)
        f.outputRunning = false
        for time in 100..<130 {
            f.tick(sink, at: Double(time), system: nil, mic: true)
        }
        f.outputRunning = true
        f.tick(sink, at: 130, system: nil, mic: true)
        f.tick(sink, at: 130.5, system: f.signal, mic: true)
        await sink.finish(padToNow: true, stoppedAt: 131)
        precondition(f.requests == 0 && f.warnings.isEmpty && f.failures.isEmpty)
        let system = try Data(contentsOf: folder.appendingPathComponent("system.wav")).dropFirst(44)
        let mic = try Data(contentsOf: folder.appendingPathComponent("microphone.wav")).dropFirst(44)
        let onset = Int(30.5 * 16_000) * 2
        precondition(system.count == 31 * 16_000 * 2 && mic.count == system.count)
        precondition(system.prefix(onset).allSatisfy { $0 == 0 } && mic.prefix(onset).contains { $0 != 0 })
        // The fixture's sine wave starts at zero and is nonzero on its second PCM16 frame.
        precondition(system.dropFirst(onset).prefix(4).contains { $0 != 0 })
        print("PASS: pre-meeting standby pads both timelines and delayed system audio starts at the playback timestamp")
    }

    // Advance the clock and feed real PCM independently of the wall clock and recording devices.
    private final class WatchdogFixture {
        var now = 100.0
        var outputRunning = true
        var outputQueries = 0
        var requests = 0
        var warnings: [String?] = []
        var failures: [String] = []
        let signal = pcmBuffer(amplitudes: [0.5], interleaved: false, rate: 16_000, frames: 1_600)
        let silence = pcmBuffer(amplitudes: [0], interleaved: false, rate: 16_000, frames: 1_600)

        func checkMissingSystemAudio() {
            precondition(failures.count == 1 && failures[0].contains(tr("没有收到系统音频数据", "No system audio data arrived")))
        }

        func makeSink(in folder: URL, mode: CaptureSourceMode) throws -> CaptureSink {
            let sink = try CaptureSink(directory: folder, sources: mode, midCallQuietWarningThreshold: 4,
                                       postDisruptionReconnectDelay: 0.5, midCallReconnectDelay: 3,
                                       reconnectCooldown: 1, maxReconnectsWithoutSignal: 2,
                                       isOtherOutputRunning: { self.outputQueries += 1; return self.outputRunning },
                                       hostTime: { self.now })
            sink.onSystemReconnectNeeded = { self.requests += 1 }
            sink.onWarning = { self.warnings.append($0) }
            sink.onFailure = { self.failures.append($0.localizedDescription) }
            sink.setOriginToNow()
            sink.stopWatching() // The test drives every watchdog tick.
            return sink
        }

        func tick(_ sink: CaptureSink, at time: Double, system: AVAudioPCMBuffer?, mic: Bool = false) {
            sink.queue.sync {
                now = time
                if let system {
                    sink.handleAudioBufferList(system.audioBufferList, asbd: system.format.streamDescription.pointee,
                                               presentationTime: now, source: "system")
                }
                if mic { sink.handleSampleBuffer(audioSample(amplitudes: [0.4]), source: "microphone") }
                sink.checkAudio(now: now)
            }
        }
    }

    private static func checkChopReconnect(in directory: URL) async throws {
        for disrupted in [false, true] {
            let f = WatchdogFixture()
            let sink = try CaptureSink(directory: directory.appendingPathComponent("chop-\(disrupted)"), sources: .system,
                                       chopReconnectCooldown: disrupted ? 0 : 1, maxChopReconnectsInWindow: 2,
                                       chopWindowSeconds: 4, hostTime: { f.now })
            var requests: [Double] = []
            sink.onSystemReconnectNeeded = { requests.append(f.now) }
            sink.onFailure = { preconditionFailure($0.localizedDescription) }
            sink.setOriginToNow()
            sink.stopWatching()
            // Match the tap's 48 kHz / 512-frame callback and 1024-frame beat.
            // The sink runs the production resampler before the detector.
            let pcm = pcmBuffer(amplitudes: [0], interleaved: false, rate: 48_000, frames: 512)
            var frame = 0
            func feed(_ hundredths: Int, sample: (Int, Float) -> Float) {
                sink.queue.sync {
                    let end = frame + hundredths * 480
                    while frame < end {
                        let count = min(512, end - frame)
                        pcm.frameLength = AVAudioFrameCount(count)
                        let timestamp = 100 + Double(frame) / 48_000
                        for i in 0..<count {
                            let tone = Float(0.25 * sin(Double(frame) * 2 * .pi * 440 / 48_000))
                            pcm.floatChannelData![0][i] = sample(frame, tone)
                            frame += 1
                        }
                        f.now = 100 + Double(frame) / 48_000
                        sink.handleAudioBufferList(pcm.audioBufferList, asbd: pcm.format.streamDescription.pointee,
                                                   presentationTime: timestamp, source: "system")
                    }
                }
            }
            feed(300) { _, tone in tone }
            // Voiced syllables separated by 150, 200, and 250 ms of silence.
            feed(360) { i, tone in
                let position = (i / 3) % 14_400
                return position < 1600 || (4000..<5600).contains(position) || (8800..<10400).contains(position) ? tone : 0
            }
            // Same beat and amplitude as the failure, with a nonzero noise floor.
            feed(300) { i, tone in i % 1024 < 432 ? tone : 0.0003 }
            precondition(requests.isEmpty, "Clean audio triggered chop recovery")

            let start = f.now
            if disrupted { sink.queue.sync { sink.recordSystemAudioDisruption(at: start) } }
            func chopped(_ frame: Int, _ tone: Float) -> Float { frame % 1024 < 432 ? tone : 0 }
            feed(disrupted ? 100 : 200, sample: chopped)
            precondition(requests.count == 1 && requests[0] - start <= (disrupted ? 1 : 2))
            // Check that the reduced threshold really responds earlier than the default.
            precondition(requests[0] - start <= (disrupted ? 0.16 : 0.30))
            let completed = f.now
            sink.completeSystemReconnect(succeeded: true, at: completed)
            feed(10) { _, tone in tone }
            precondition(requests.count == 1, "Old holes survived successful reconnect")
            if !disrupted {
                feed(85, sample: chopped)
                precondition(requests.count == 1, "Cooldown must run from completion")
                feed(15, sample: chopped)
                precondition(requests.count == 2)
                sink.completeSystemReconnect(succeeded: true, at: f.now)
                feed(101, sample: chopped)
                precondition(requests.count == 2, "Window cap was bypassed")
                feed(200, sample: chopped)
                precondition(requests.count == 3 && requests[2] - requests[0] >= 4)
            }
            await sink.finish(padToNow: false)
            print("PASS: chop reconnect in \(Int(((requests[0] - start) * 1000).rounded())) ms (recent disruption: \(disrupted)), clean controls and retry limits")
        }
    }

    private static func checkDisruptionReconnect(in directory: URL) async throws {
        let f = WatchdogFixture()
        let sink = try f.makeSink(in: directory.appendingPathComponent("disruption"), mode: .system)
        f.tick(sink, at: 100.1, system: f.signal)
        sink.queue.sync { sink.recordSystemAudioDisruption(at: 100.25) }
        f.tick(sink, at: 100.5, system: f.silence)
        precondition(f.requests == 0 && f.outputQueries == 0)
        f.outputRunning = false
        f.tick(sink, at: 100.75, system: f.silence)
        precondition(f.requests == 0 && f.outputQueries == 1)
        f.outputRunning = true
        f.tick(sink, at: 101, system: f.silence)
        f.tick(sink, at: 102, system: f.silence)
        precondition(f.requests == 1, "Overlapping reconnects were requested")
        sink.completeSystemReconnect(succeeded: true, at: 102)
        f.tick(sink, at: 102.75, system: f.silence)
        precondition(f.requests == 1 && f.outputQueries == 2)
        f.tick(sink, at: 103, system: f.silence)
        precondition(f.requests == 2)
        sink.completeSystemReconnect(succeeded: true, at: 103)
        f.tick(sink, at: 104, system: f.silence)
        precondition(f.requests == 2, "Reconnects exceeded the limit without signal")
        f.tick(sink, at: 104.25, system: f.signal)
        f.tick(sink, at: 104.5, system: f.silence)
        precondition(f.requests == 2, "A disruption before the recovered signal is stale")
        sink.noteSystemAudioDisruption(at: 104.5)
        f.tick(sink, at: 105, system: f.silence)
        precondition(f.requests == 3 && f.failures.isEmpty)
        await sink.finish(padToNow: false)
        print("PASS: post-disruption reconnect checks active output, cooldown, in-flight requests, retry limit and signal recovery")
    }

    private static func checkMidCallSilence(in directory: URL) async throws {
        for mode in [CaptureSourceMode.system, .both] {
            let f = WatchdogFixture()
            let folder = directory.appendingPathComponent("mid-call-\(mode.rawValue)")
            let sink = try f.makeSink(in: folder, mode: mode)
            f.tick(sink, at: 100.25, system: f.signal)
            f.tick(sink, at: 103, system: f.silence)
            precondition(f.requests == 0 && f.outputQueries == 0)
            f.tick(sink, at: 103.25, system: f.silence)
            precondition(f.requests == 1 && f.warnings.isEmpty)
            sink.completeSystemReconnect(succeeded: true, at: 103.5)
            if mode == .both {
                f.tick(sink, at: 104.25, system: f.silence)
                precondition(f.warnings.isEmpty, "Dual warning needs a more recent microphone signal")
                f.outputRunning = false
                f.tick(sink, at: 104.5, system: f.silence, mic: true)
                precondition(f.warnings.isEmpty && f.requests == 1)
                f.outputRunning = true
            }
            f.tick(sink, at: 104.75, system: f.silence)
            precondition(f.warnings.count == 1 && f.warnings[0]?.contains(tr("仅系统音频录制", "System Audio Recording Only")) == true)
            f.tick(sink, at: 105, system: f.signal)
            precondition(f.warnings.count == 2 && f.warnings[1] == nil && f.failures.isEmpty)
            await sink.finish(padToNow: false)

            let wav = try Data(contentsOf: folder.appendingPathComponent("system.wav")).dropFirst(44)
            func samples(start: Int, count: Int) -> Data { Data(wav.dropFirst(start * 2).prefix(count * 2)) }
            precondition(wav.count == Int(5.1 * 16_000) * 2)
            precondition(samples(start: 4_000, count: 1_600).contains { $0 != 0 })
            precondition(samples(start: 5_600, count: 74_400).allSatisfy { $0 == 0 })
            precondition(samples(start: 80_000, count: 1_600).contains { $0 != 0 })
        }
        print("PASS: sustained mid-call silence reconnects, warns, and clears on renewed signal on the same WAV timeline")
    }

    private static func checkStalledReconnect(in directory: URL) async throws {
        for mode in [CaptureSourceMode.system, .both] {
            for hadSystemFrames in [false, true] {
                for reconnectFailed in [true, false] {
                    let f = WatchdogFixture()
                    let folder = directory.appendingPathComponent("stalled-\(mode.rawValue)-\(hadSystemFrames)-\(reconnectFailed)")
                    let sink = try f.makeSink(in: folder, mode: mode)
                    if hadSystemFrames {
                        f.outputRunning = false
                        f.tick(sink, at: 100.25, system: f.signal)
                        for time in [105.5, 110, 115, 120] {
                            f.tick(sink, at: time, system: nil, mic: mode == .both)
                        }
                        precondition(f.requests == 0 && f.warnings.isEmpty && f.failures.isEmpty)
                    }
                    let playback = hadSystemFrames ? 120.0 : 100.0
                    f.outputRunning = true
                    func tick(_ offset: Double) {
                        f.tick(sink, at: playback + offset, system: nil, mic: mode == .both)
                    }
                    tick(0)
                    tick(0.5)
                    tick(4.9)
                    precondition(f.requests == 0 && f.warnings.isEmpty && f.failures.isEmpty)
                    tick(5.1)
                    tick(5.2)
                    precondition(f.requests == 1 && f.failures.isEmpty && f.warnings.isEmpty)
                    sink.completeSystemReconnect(succeeded: !reconnectFailed, at: playback + 5.25)
                    tick(6.2)
                    precondition(f.requests == 1, "Cooldown must run from reconnect completion")
                    if !reconnectFailed {
                        precondition(f.failures.isEmpty && f.warnings.isEmpty)
                        tick(6.25)
                        precondition(f.requests == 2 && f.failures.isEmpty && f.warnings.isEmpty)
                        sink.completeSystemReconnect(succeeded: true, at: playback + 6.25)
                        tick(7.5)
                        precondition(f.requests == 2)
                    }
                    if mode == .system {
                        f.checkMissingSystemAudio()
                    } else {
                        precondition(f.failures.isEmpty && f.warnings.count == 1 && f.warnings[0] != nil)
                    }
                    tick(8)
                    await sink.finish(padToNow: true, stoppedAt: playback + 9)
                    if mode == .both {
                        precondition(f.failures.isEmpty)
                        let mic = try Data(contentsOf: folder.appendingPathComponent("microphone.wav")).dropFirst(44)
                        let system = try Data(contentsOf: folder.appendingPathComponent("system.wav")).dropFirst(44)
                        let duration = Int(playback - 100) + 9
                        precondition(mic.count == duration * 16_000 * 2 && system.count == mic.count)
                        precondition(mic.dropFirst((duration - 2) * 16_000 * 2).contains { $0 != 0 },
                                     "Microphone audio after system reconnect failure was lost")
                        if !hadSystemFrames { precondition(system.allSatisfy { $0 == 0 }) }
                    }
                    let tap = CoreAudioSystemTap(sink: sink)
                    try await tap.stop()
                    let revived = await tap.reconnect()
                    precondition(!revived, "A late reconnect revived a stopped tap")
                }
            }
        }
        print("PASS: stalled callbacks reconnect first, and failed or exhausted retries preserve the microphone or fail system-only capture")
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
        let sink = try CaptureSink(directory: folder, sources: .both, resumeAtFrame: 20_000,
                                   acceptingAudio: false, hostTime: { 100 })
        sink.onChunk = { _ in preconditionFailure("A paused sink emitted an ASR chunk") }
        sink.onFrames = { _, _ in preconditionFailure("A paused sink counted audio frames") }
        sink.onLevel = { _, _ in preconditionFailure("A paused sink updated an audio meter") }
        sink.onFailure = { preconditionFailure($0.localizedDescription) }
        let microphoneBefore = try Data(contentsOf: micURL)
        let systemBefore = try Data(contentsOf: systemURL)
        sink.queue.sync {
            let sample = audioSample(amplitudes: [0.4], presentationTime: CMTime(value: 100, timescale: 1))
            for _ in 0..<3 { sink.handleSampleBuffer(sample, source: "microphone") }
        }
        let microphoneWhilePaused = try Data(contentsOf: micURL)
        let systemWhilePaused = try Data(contentsOf: systemURL)
        precondition(microphoneWhilePaused == microphoneBefore && systemWhilePaused == systemBefore)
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
        print("PASS: pre-start microphone buffers are dropped and failed resume rolls back both WAVs")
    }

    private static func checkDeferredWatchdog(in directory: URL) async throws {
        let folder = directory.appendingPathComponent("deferred-watchdog")
        var now = 100.0
        var failures: [String] = []
        let sink = try CaptureSink(directory: folder, sources: .both, acceptingAudio: false, hostTime: { now })
        sink.onFailure = { failures.append($0.localizedDescription) }
        sink.queue.sync {
            let microphone = audioSample(amplitudes: [0.4], presentationTime: CMTime(value: 100, timescale: 1))
            sink.handleSampleBuffer(microphone, source: "microphone")

            now = 110
            sink.setOriginToNow(startWatchdog: false)
            now = 110.1
            let system = pcmBuffer(amplitudes: [0.5], interleaved: false, rate: 16_000, frames: 1_600)
            sink.handleAudioBufferList(system.audioBufferList, asbd: system.format.streamDescription.pointee,
                                       presentationTime: now, source: "system")

            now = 116
            sink.checkAudio(now: now)
            precondition(failures.isEmpty, "The watchdog ran during startup")
            sink.startWatching()
            now = 120.5
            sink.checkAudio(now: now)
            precondition(failures.isEmpty, "The watchdog charged startup time to the microphone grace period")
            now = 121.1
            sink.checkAudio(now: now)
            precondition(failures.count == 1 && failures[0].contains(tr("麦克风没有传入音频数据", "No microphone audio arrived")))
        }
        await sink.finish(padToNow: false)

        let pcm = try Data(contentsOf: folder.appendingPathComponent("system.wav")).dropFirst(44)
        let onset = 1_600 * 2 // 0.1 s of 16 kHz PCM16.
        precondition(pcm.prefix(onset).allSatisfy { $0 == 0 })
        precondition(pcm.dropFirst(onset).prefix(4).contains { $0 != 0 }, "System audio must align to the capture origin")
        print("PASS: capture starts at its own timeline origin and the watchdog gets a full startup grace period")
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

    private static func pcmBuffer(amplitudes: [Float], interleaved: Bool, integerPCM: Bool = false,
                                  rate: Double = 48_000, frames: AVAudioFrameCount = 4_800) -> AVAudioPCMBuffer {
        let channelCount = AVAudioChannelCount(amplitudes.count)
        let commonFormat: AVAudioCommonFormat = integerPCM ? .pcmFormatInt16 : .pcmFormatFloat32
        let layoutTag: AudioChannelLayoutTag
        switch channelCount {
        case 1: layoutTag = kAudioChannelLayoutTag_Mono
        case 2: layoutTag = kAudioChannelLayoutTag_Stereo
        default: layoutTag = kAudioChannelLayoutTag_DiscreteInOrder | channelCount
        }
        let layout = AVAudioChannelLayout(layoutTag: layoutTag)!
        let format = AVAudioFormat(commonFormat: commonFormat, sampleRate: rate, interleaved: interleaved, channelLayout: layout)
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        pcm.frameLength = frames
        for (channel, amplitude) in amplitudes.enumerated() {
            for i in 0..<Int(frames) {
                let value = Float(sin(Double(i) * 2 * .pi * 440 / rate)) * amplitude
                if integerPCM {
                    pcm.int16ChannelData![channel][i * pcm.stride] = Int16(value * Float(Int16.max))
                } else {
                    pcm.floatChannelData![channel][i * pcm.stride] = value
                }
            }
        }
        return pcm
    }

    private static func audioSample(amplitudes: [Float], integerPCM: Bool = false, presentationTime: CMTime = .zero) -> CMSampleBuffer {
        let pcm = pcmBuffer(amplitudes: amplitudes, interleaved: integerPCM, integerPCM: integerPCM)
        var description: CMAudioFormatDescription?
        precondition(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: pcm.format.streamDescription, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description) == noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: presentationTime, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: description, sampleCount: Int(pcm.frameLength), sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        precondition(CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList) == noErr)
        precondition(CMSampleBufferMakeDataReady(sample!) == noErr)
        return sample!
    }
}
