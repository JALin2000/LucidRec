import Foundation

@main struct RefinementChecks {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("localverbatim-refinement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let frames = 2_020_000 // 126.25 seconds
        var wave = Data()
        func tag(_ s: String) { wave.append(contentsOf: s.utf8) }
        func u16(_ x: UInt16) { var v = x.littleEndian; withUnsafeBytes(of: &v) { wave.append(contentsOf: $0) } }
        func u32(_ x: UInt32) { var v = x.littleEndian; withUnsafeBytes(of: &v) { wave.append(contentsOf: $0) } }
        tag("RIFF"); u32(UInt32(36 + frames * 2)); tag("WAVE"); tag("fmt "); u32(16)
        u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16); tag("data"); u32(UInt32(frames * 2))
        for i in 0..<frames {
            let silent = (630_400..<640_000).contains(i) || (790_400..<800_000).contains(i) ||
                (886_400..<896_000).contains(i) // Pause ends at 40s, 50s, and 56s.
            u16(UInt16(bitPattern: Int16(silent ? 0 : (i % 16 < 8 ? 6000 : -6000))))
        }
        for source in ["microphone", "system"] { try wave.write(to: folder.appendingPathComponent("\(source).wav")) }
        let jobs = try RefinementPlanner.plan(folder: folder)
        for source in ["microphone", "system"] {
            let track = jobs.filter { $0.source == source }.sorted { $0.start < $1.start }
            precondition(track.first!.start == 0 && track.last!.end == 126.25)
            precondition(track.first!.end == 56, "Planner missed the latest pause end")
            precondition(Set(track.map(\.id)).count == track.count)
            for (index, job) in track.enumerated() {
                precondition(job.end - job.start <= 60.00001 && job.end > job.start)
                if index > 0 {
                    let overlap = track[index - 1].end - job.start
                    precondition(overlap >= 0 && overlap <= 1.00001, "Audio gap or excess overlap")
                }
            }
        }
        let firstWindow = wave.subdata(in: 44..<44 + 960_000 * 2)
        var fallback = firstWindow
        fallback.replaceSubrange(720_000 * 2..<fallback.count, with: Data(repeating: 64, count: (960_000 - 720_000) * 2))
        precondition(RefinementPlanner.chooseBoundary(fallback) == (640_000, 9_600))
        let voiced = Data(repeating: 64, count: 960_000 * 2)
        precondition(RefinementPlanner.chooseBoundary(voiced) == (960_000, 16_000))
        precondition(RefinementPlanner.chooseBoundary(fallback.prefix(560_000 * 2)) == (560_000, 16_000))
        let bySource = Dictionary(grouping: jobs, by: \.source)
        precondition(bySource["microphone"]!.map(\.end) == bySource["system"]!.map(\.end))
        var invalid = wave; invalid[24] = 0
        try invalid.write(to: folder.appendingPathComponent("system.wav"))
        do { _ = try RefinementPlanner.plan(folder: folder); preconditionFailure("Invalid rate accepted") }
        catch {}
        print("PASS: bounded 60-second plans, 45–60s preference and 35–45s fallback, exact source coverage, format rejection")
    }
}
