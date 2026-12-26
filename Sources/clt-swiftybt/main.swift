import Foundation
import SwiftyBitTorrent

private let usage = "Usage: clt-swiftybt [--dir <path>] <magnet-or-torrent> [more...]"

private func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

private func humanize(_ bytesPerSecond: Int64) -> String {
    let units = ["B/s", "KiB/s", "MiB/s", "GiB/s"]
    var value = Double(bytesPerSecond)
    var unit = 0
    while value >= 1024 && unit < units.count - 1 {
        value /= 1024
        unit += 1
    }
    return String(format: "%.1f", value) + " " + units[unit]
}

private func run() async throws {
    var args = CommandLine.arguments.dropFirst()
    var downloadDir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        .deletingLastPathComponent().appendingPathComponent("torrent_downloads", isDirectory: true)
    var sources: [String] = []
    while let arg = args.popFirst() {
        switch arg {
        case "-h", "--help":
            print(usage)
            return
        case "--dir":
            guard let path = args.popFirst(), !path.isEmpty, !path.hasPrefix("--") else {
                fail("Missing path after --dir\n\(usage)", code: 2)
            }
            downloadDir = URL(fileURLWithPath: path, isDirectory: true)
        case "--":
            sources.append(contentsOf: args)
            args.removeAll()
        default:
            if arg.hasPrefix("-") { fail("Unknown option \(arg)\n\(usage)", code: 2) }
            sources.append(arg)
        }
    }
    guard !sources.isEmpty else { fail(usage, code: 2) }
    try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)
    let session = BTSession(config: .init(savePath: downloadDir))
    var torrents: [BTTorrent] = []
    for source in sources {
        if source.hasPrefix("magnet:") {
            torrents.append(try await session.addTorrent(magnet: source))
        } else {
            torrents.append(try await session.addTorrent(fileURL: URL(fileURLWithPath: source)))
        }
    }

    // Session update batches contain only changed torrents. Take full snapshots
    // to keep row order stable even when a transfer is idle.
    for await _ in session.statusUpdatesStream() {
        if isatty(STDOUT_FILENO) != 0 { print("\u{001B}[2J\u{001B}[H", terminator: "") }
        print("Saving to \(downloadDir.path)\n")
        for (index, torrent) in torrents.enumerated() {
            let st = torrent.status()
            let name = st.name.components(separatedBy: .controlCharacters).joined(separator: " ")
            print("[\(index + 1)]", name.isEmpty ? st.id : name,
                  "\(Int((st.progress * 100).rounded()))%",
                  "down", humanize(st.downloadRate), "up", humanize(st.uploadRate),
                  "peers", st.numPeers, "seeds", st.numSeeds, st.state.rawValue)
        }
    }
}

do {
    try await run()
} catch {
    fail(error.localizedDescription, code: 1)
}
