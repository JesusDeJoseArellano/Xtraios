import XCTest
@testable import XtraiOS

/// Exact checks of the playlist stitcher with synthetic Twitch-style playlists.
final class StitcherTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let f: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()

    /// Playlist of `count` 2 s segments starting at segment index `start` (time t0 + 2*start + offset).
    func playlist(_ tag: String, start: Int, count: Int, seqBase: Int, offset: Double = 0, ads: Set<Int> = []) -> String {
        var l = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:6", "#EXT-X-MEDIA-SEQUENCE:\(seqBase + start)"]
        if !ads.isEmpty { l.append("#EXT-X-DATERANGE:ID=\"stitched-ad-1\",CLASS=\"twitch-stitched-ad\"") }
        for i in start..<(start + count) {
            l.append("#EXT-X-PROGRAM-DATE-TIME:" + f.string(from: t0.addingTimeInterval(Double(i) * 2 + offset)))
            l.append(ads.contains(i) ? "#EXTINF:2.000,Amazon|123" : "#EXTINF:2.000,live")
            l.append("https://cdn/\(tag)/\(ads.contains(i) ? "ad" : "seg")\(i).ts")
        }
        return l.joined(separator: "\n")
    }

    struct Parsed { var mediaSeq = 0; var discSeq = 0; var segs: [(seq: Int, uri: String, disc: Bool, pdt: Date)] = [] }
    func parse(_ text: String) -> Parsed {
        var p = Parsed(); var disc = false; var pdt = Date.distantPast; var i = 0
        for line in text.split(separator: "\n").map(String.init) {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") { p.mediaSeq = Int(line.dropFirst(22))! }
            else if line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:") { p.discSeq = Int(line.dropFirst(30))! }
            else if line == "#EXT-X-DISCONTINUITY" { disc = true }
            else if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") { pdt = PlaylistStitcher.date(String(line.dropFirst(25)))! }
            else if !line.hasPrefix("#") { p.segs.append((p.mediaSeq + i, line, disc, pdt)); i += 1; disc = false }
        }
        return p
    }

    /// Runs a scripted sequence of refreshes and checks AVPlayer's invariants on every output.
    func check(_ steps: [(String, String, Bool)], file: StaticString = #file, line: UInt = #line) -> [Parsed] {
        var st = PlaylistStitcher()
        var seqToURI: [Int: String] = [:]
        var lastPDT: Date?
        var outs: [Parsed] = []
        var prevFirstSeq = Int.min
        for (text, source, ads) in steps {
            let out = parse(st.update(with: text, source: source, adsPresent: ads))
            XCTAssertGreaterThanOrEqual(out.mediaSeq, prevFirstSeq, "MEDIA-SEQUENCE went backwards", file: file, line: line)
            prevFirstSeq = out.mediaSeq
            for s in out.segs {
                if let u = seqToURI[s.seq] { XCTAssertEqual(u, s.uri, "seq \(s.seq) changed URI", file: file, line: line) }
                seqToURI[s.seq] = s.uri
                XCTAssertFalse(s.uri.contains("/ad"), "ad segment emitted", file: file, line: line)
            }
            for (a, b) in zip(out.segs, out.segs.dropFirst()) {
                XCTAssertGreaterThan(b.pdt, a.pdt.addingTimeInterval(1.4), "time overlap/replay between \(a.uri) and \(b.uri)", file: file, line: line)
            }
            if let lp = lastPDT, let firstNew = out.segs.first(where: { $0.pdt > lp }) { _ = firstNew }
            lastPDT = out.segs.last?.pdt
            outs.append(out)
        }
        return outs
    }

    func testPassThroughKeepsTwitchNumbering() {
        let outs = check((0..<5).map { (playlist("p", start: $0, count: 6, seqBase: 500), "primary", false) })
        let last = outs.last!
        XCTAssertEqual(last.segs.first?.seq, 500 + last.segs.first!.uri.split(separator: "g").last.flatMap { Int($0.dropLast(3)) }!)
        XCTAssertTrue(last.segs.allSatisfy { !$0.disc })
    }

    func testSwitchToBackupAndBack() {
        var steps: [(String, String, Bool)] = []
        for i in 0..<4 { steps.append((playlist("p", start: i, count: 6, seqBase: 500), "primary", false)) }
        // backup: different numbering, slightly offset clock, overlapping window
        for i in 4..<10 { steps.append((playlist("b", start: i - 2, count: 6, seqBase: 9000, offset: 0.3), "embed", false)) }
        for i in 10..<14 { steps.append((playlist("p", start: i, count: 6, seqBase: 500), "primary", false)) }
        let outs = check(steps)
        let all = outs.last!.segs
        XCTAssertEqual(all.filter(\.disc).count, 2, "one discontinuity into the backup and one back: \(all.map { "\($0.uri)\($0.disc ? "*" : "")" })")
        print("DIAG: switch timeline: " + all.map { "\($0.seq):\($0.uri.split(separator: "/").dropFirst(2).joined(separator: "/"))\($0.disc ? "*" : "")" }.joined(separator: " "))
    }

    func testAdsStrippedWithoutBackup() {
        var steps: [(String, String, Bool)] = []
        for i in 0..<4 { steps.append((playlist("p", start: i, count: 6, seqBase: 500), "primary", false)) }
        for i in 4..<12 { steps.append((playlist("p", start: i, count: 6, seqBase: 500, ads: Set(8..<16)), "primary", true)) }
        for i in 12..<16 { steps.append((playlist("p", start: i, count: 6, seqBase: 500), "primary", false)) }
        let outs = check(steps)
        let all = outs.last!.segs
        XCTAssertEqual(all.filter(\.disc).count, 1)
        print("DIAG: strip timeline: " + all.map { "\($0.seq):\($0.uri.split(separator: "/").last!)\($0.disc ? "*" : "")" }.joined(separator: " "))
    }
}
