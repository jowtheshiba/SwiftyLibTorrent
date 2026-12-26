# SwiftyBitTorrent v1.0

A Swift wrapper around [libtorrent Rasterbar](https://github.com/arvidn/libtorrent) with a command-line client. Add magnet links and local torrent files, stream progress and alerts, set file priorities and bandwidth limits, and save or restore transfer state.

## Requirements

- Swift 5.9 or later and libtorrent Rasterbar 2.0.x.
- macOS 13+ or Linux for downloads and the CLI.
- The library also builds for iOS 13+ with a stub backend. Adding a torrent throws and session streams finish immediately on that platform.

On macOS install the native dependencies with Homebrew.

```sh
brew install libtorrent-rasterbar boost
```

The package searches the standard Apple Silicon and Intel Homebrew prefixes. The installed dylib can require a newer macOS version than the package minimum. For older deployment targets, use a compatible build of libtorrent.

On Ubuntu or Debian with libtorrent 2.0 packages, install the development headers and check that pkg-config can find them.

```sh
sudo apt update
sudo apt install libtorrent-rasterbar-dev pkg-config
pkg-config --modversion libtorrent-rasterbar
```

## Build and test

```sh
swift build
swift test
swift run clt-swiftybt --help
```

The tests use local fixtures and synthetic magnets with peer discovery and automatic port mapping disabled. They require no public torrent downloads.

## Swift Package Manager

After installing the native dependencies, add the package and library product to your manifest.

```swift
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "YourApp",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/jowtheshiba/SwiftyLibTorrent.git", branch: "main")
    ],
    targets: [
        .executableTarget(
            name: "YourApp",
            dependencies: [
                .product(name: "SwiftyBitTorrent", package: "SwiftyLibTorrent")
            ]
        )
    ]
)
```

## Command-line client

```sh
swift run clt-swiftybt /path/to/file.torrent
swift run clt-swiftybt --dir /path/to/output "magnet:?xt=urn:btih:..." /path/to/another.torrent
```

The default output directory is `torrent_downloads` next to the executable. Quote magnet links to keep shell metacharacters intact. The client continues running after a download finishes so it can seed. Press Ctrl-C to exit.

## Swift API

```swift
import Foundation
import SwiftyBitTorrent

func download(file: URL, to directory: URL) async throws {
    let session = BTSession(config: .init(savePath: directory))
    let torrent = try await session.addTorrent(fileURL: file)

    for await status in torrent.statusStream(intervalSeconds: 1) {
        print(status.name, status.progress, status.downloadRate, status.numPeers)
        if [.finished, .seeding, .error].contains(status.state) { break }
    }
}
```

Use `try await session.addTorrent(magnet: uri)` for a magnet link. File metadata becomes available once `torrent.status().hasMetadata` is true. Rates are in bytes per second. File priority 0 skips the file, and 1 through 7 select increasing priority.

A `BTTorrent` retains its session. Dropping the wrapper releases the handle while the session can continue the transfer. Call `await session.removeTorrent(torrent)` to stop it. Passing `withData: true` also requests deletion of downloaded files. After removal, the torrent's status stream finishes on its next poll and `status()` returns `.unknown`.

### Session events

```swift
for await batch in session.statusUpdatesStream(intervalMs: 1000) {
    for status in batch {
        print(status.id, status.state, status.progress)
    }
}
```

Status batches contain changes only. With no explicit interval, the stream uses `BTSessionConfig.postStatusIntervalMs`. Use `session.listTorrents()` for an overview, or `torrent.status()` for a current snapshot. Identifiers are hexadecimal, with the full v2 hash preferred when available.

Use `session.alertsStream()` for completion, metadata and error events. The session keeps up to 1,024 pending alerts. Use one consumer per stream type because readers of the same type share a queue.

### Resume data

Call `torrent.saveResumeData()` to request a snapshot. Collect results with `session.pollResumeData(timeoutMs:batch:)` off the main thread. This synchronous call can block until the timeout and returns items for any torrent in the session. Store them by `item.id` and pass `item.data` to the matching `addTorrent` overload.

Only restore [resume data](https://libtorrent.org/reference-Resume_Data.html) written by your own application and protected from modification. It can include tracker URLs and peer addresses. The wrapper checks the torrent identity and applies the supplied destination or the session default.

## License

SwiftyBitTorrent is licensed under the [MIT License](LICENSE). Libtorrent is distributed under the [BSD 3-Clause License](https://github.com/arvidn/libtorrent/blob/RC_2_0/LICENSE). Include applicable third-party license notices when distributing binaries.
