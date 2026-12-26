import Foundation
import SwiftyBitTorrent
import XCTest

#if os(macOS) || os(Linux)
private let v1 = String(repeating: "ab", count: 20)
private let magnet = "magnet:?xt=urn:btih:\(v1)&dn=Sample"
private let v2 = String(repeating: "cd", count: 32)
private let magnetV2 = "magnet:?xt=urn:btmh:1220\(v2)&dn=SampleV2"

private func session(at path: URL? = nil) -> BTSession {
    BTSession(config: .init(savePath: path, enableDHT: false, enableLSD: false,
                            enableUPnP: false, enableNATPMP: false, postStatusIntervalMs: 10))
}

private struct Timeout: Error {}

private func withinTimeout<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { tasks in
        tasks.addTask(operation: operation)
        tasks.addTask {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw Timeout()
        }
        defer { tasks.cancelAll() }
        return try await tasks.next()!
    }
}

final class SessionTests: XCTestCase {
    func testIdentifiersAndBatchedUpdates() async throws {
        let s = session()
        let first = try await s.addTorrent(magnet: magnet)
        let second = try await s.addTorrent(magnet: magnetV2)
        XCTAssertEqual(first.id(), v1)
        XCTAssertEqual(second.id(), v2)
        XCTAssertEqual(second.status().id, v2)
        XCTAssertEqual(Set(s.listTorrents(max: .max).map(\.id)), [v1, v2])
        XCTAssertEqual(s.listTorrents(max: 1).count, 1)
        let ids = try await withinTimeout {
            var ids = Set<String>()
            for await batch in s.statusUpdatesStream(batch: 1) {
                XCTAssertEqual(batch.count, 1)
                ids.insert(batch[0].id)
                if ids.count == 2 { break }
            }
            return ids
        }
        XCTAssertEqual(ids, [v1, v2])
    }

    func testOwnershipAndRepeatedRemoval() async throws {
        let s = session()
        let t = try await s.addTorrent(magnet: magnet)
        let duplicate = try await s.addTorrent(magnet: magnet)
        await session().removeTorrent(t)
        XCTAssertEqual(t.id(), v1)
        await s.removeTorrent(t)
        await s.removeTorrent(t)
        t.pause()
        t.resume()
        duplicate.saveResumeData()
        XCTAssertEqual(t.status().state, .unknown)
        XCTAssertEqual(duplicate.id(), "")
        XCTAssertTrue(s.listTorrents().isEmpty)
        var iterator = t.statusStream().makeAsyncIterator()
        let next = await iterator.next()
        XCTAssertNil(next)
        let replacement = try await s.addTorrent(magnet: magnet)
        await s.removeTorrent(duplicate)
        XCTAssertEqual(replacement.id(), v1)
    }

    func testConcurrentReadsAndRemoval() async throws {
        let s = session()
        let torrent = try await s.addTorrent(magnet: magnet)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<50 {
                        let id = torrent.status().id
                        XCTAssertTrue(id.isEmpty || id == v1)
                        _ = s.listTorrents()
                        _ = torrent.files()
                    }
                }
                group.addTask { await s.removeTorrent(torrent) }
            }
        }
        XCTAssertEqual(torrent.status().state, .unknown)
        XCTAssertTrue(s.listTorrents().isEmpty)
    }

    func testHandleKeepsSessionAlive() async throws {
        let torrent = try await session().addTorrent(magnet: magnet)
        XCTAssertEqual(torrent.status().id, v1)
        torrent.pause()
        XCTAssertEqual(torrent.status().state, .paused)
        torrent.resume()
        XCTAssertNotEqual(torrent.status().state, .paused)
    }

    func testFileMetadataAndFinishedAlertSurviveOtherPollers() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("example.torrent")
        // One piece containing the local byte "x", no trackers or web seeds.
        var bytes = Data("d4:infod6:lengthi1e4:name5:x.txt12:piece lengthi16384e6:pieces20:".utf8)
        bytes.append(contentsOf: [0x11, 0xf6, 0xad, 0x8e, 0xc5, 0x2a, 0x29, 0x84, 0xab, 0xaa,
                                  0xfd, 0x7c, 0x3b, 0x51, 0x65, 0x03, 0x78, 0x5c, 0x20, 0x72])
        bytes.append(Data("ee".utf8))
        try bytes.write(to: file)
        try Data("x".utf8).write(to: dir.appendingPathComponent("x.txt"))

        let s = session(at: dir)
        let t = try await s.addTorrent(fileURL: file)
        XCTAssertEqual(t.totalSize(), 1)
        XCTAssertEqual(t.files().first?.path, "x.txt")
        XCTAssertEqual(t.files().first?.size, 1)
        t.setFilePriority(index: .max, priority: 1)
        t.setFilePriority(index: 0, priority: -1)
        try await withinTimeout {
            for await batch in s.statusUpdatesStream() {
                if batch.contains(where: { $0.state == .seeding }) { return }
            }
            throw Timeout()
        }
        XCTAssertEqual(t.status().state, .seeding)
        t.saveResumeData()
        let saved = try XCTUnwrap(s.pollResumeData(timeoutMs: 3000).first)
        XCTAssertEqual(saved.id, t.id())
        let alert = try await withinTimeout {
            for await batch in s.alertsStream(pollIntervalMs: 10) {
                if let item = batch.first(where: { $0.type == .torrentFinished }) { return item }
            }
            throw Timeout()
        }
        XCTAssertEqual(alert.id, t.id())
        await s.removeTorrent(t)
        let restored = try await s.addTorrent(fileURL: file, resumeData: saved.data)
        XCTAssertEqual(restored.id(), saved.id)
    }

    func testResumeDataRoundTripAndValidation() async throws {
        let s = session()
        let a = try await s.addTorrent(magnet: magnet)
        let b = try await s.addTorrent(magnet: magnetV2)
        a.pause()
        a.saveResumeData()
        b.saveResumeData()
        try await withinTimeout {
            for await _ in s.statusUpdatesStream() { return }
            throw Timeout()
        }
        let items = s.pollResumeData(timeoutMs: 3000, batch: 1) + s.pollResumeData(timeoutMs: 3000, batch: 1)
        XCTAssertEqual(Set(items.map(\.id)), [v1, v2])
        let data = try XCTUnwrap(items.first { $0.id == v1 }?.data)
        XCTAssertFalse(data.isEmpty)
        await s.removeTorrent(a)
        let restored = try await s.addTorrent(magnet: magnet, resumeData: data)
        XCTAssertEqual(restored.id(), v1)
        XCTAssertEqual(restored.status().state, .paused)
        for invalid in [data, Data([1, 2, 3])] {
            do {
                _ = try await s.addTorrent(magnet: magnetV2, resumeData: invalid)
                XCTFail("Expected invalid resume data to be rejected")
            } catch {
                XCTAssertEqual((error as NSError).domain, "SwiftyBT")
            }
        }
    }

    func testConcurrentEventConsumers() async throws {
        let s = session()
        let t = try await s.addTorrent(magnet: magnet)
        let alerts = Task {
            for await _ in s.alertsStream(pollIntervalMs: 1) {}
        }
        let updates = Task {
            for await _ in s.statusUpdatesStream(intervalMs: 1) {}
        }
        defer {
            alerts.cancel()
            updates.cancel()
        }
        for _ in 0..<10 {
            t.saveResumeData()
            try await Task.sleep(nanoseconds: 3_000_000)
            let item = try XCTUnwrap(s.pollResumeData(timeoutMs: 1000).first)
            XCTAssertEqual(item.id, v1)
        }
    }

    func testInvalidInputsAndCancellation() async throws {
        let s = session()
        XCTAssertTrue(s.listTorrents(max: -1).isEmpty)
        XCTAssertTrue(s.pollResumeData(timeoutMs: -1, batch: .min).isEmpty)
        for input in ["invalid", magnet + "\0extra"] {
            do {
                _ = try await s.addTorrent(magnet: input)
                XCTFail("Invalid magnet accepted")
            } catch { XCTAssertEqual((error as NSError).domain, "SwiftyBT") }
        }
        let t = try await s.addTorrent(magnet: magnet)
        var status = t.statusStream(intervalSeconds: .nan).makeAsyncIterator()
        let result = await status.next()
        XCTAssertNil(result)
        var alerts = s.alertsStream(batch: 0).makeAsyncIterator()
        let invalid = await alerts.next()
        XCTAssertNil(invalid)
        let task = Task {
            for await _ in s.alertsStream(pollIntervalMs: .max) { XCTFail("Unexpected alert") }
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        await task.value
    }
}
#endif
