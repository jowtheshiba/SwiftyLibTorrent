import Foundation
import SwiftyBitTorrentCore

private func string<T>(from field: T) -> String {
    withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

private func delay(milliseconds: Int) async throws {
    try await Task.sleep(nanoseconds: UInt64(max(1, Int32(clamping: milliseconds))) * 1_000_000)
}

private func rate(_ value: Int?) -> Int32 {
    Int32(clamping: value ?? -1)
}

private extension BTTorrentStatus {
    init(_ status: swbt_torrent_status_t) {
        let state: BTTorrentState
        switch status.state {
        case SWBT_CHECKING: state = .checking
        case SWBT_DOWNLOADING: state = .downloading
        case SWBT_FINISHED: state = .finished
        case SWBT_SEEDING: state = .seeding
        case SWBT_PAUSED: state = .paused
        case SWBT_QUEUED: state = .queued
        case SWBT_ERROR: state = .error
        default: state = .unknown
        }
        self.init(
            progress: status.progress, downloadRate: status.download_rate, uploadRate: status.upload_rate,
            totalDownloaded: status.total_downloaded, totalUploaded: status.total_uploaded,
            numPeers: Int(status.num_peers), numSeeds: Int(status.num_seeds), state: state,
            hasMetadata: status.has_metadata != 0, id: string(from: status.info_hash),
            name: string(from: status.name)
        )
    }
}

// The pointer is immutable. The core synchronizes handle ownership and alert queues.
@available(iOS 13.0, macOS 13.0, *)
public final class BTSession: @unchecked Sendable {
    private let raw: OpaquePointer?
    private let postStatusIntervalMs: Int

    public init(config: BTSessionConfig = .init()) {
        postStatusIntervalMs = config.postStatusIntervalMs
        let path = config.savePath?.path ?? ""
        guard !path.utf8.contains(0), config.savePath?.isFileURL != false,
              (0...65535).contains(config.listenPort) else {
            raw = nil
            return
        }
        raw = path.withCString { savePath in
            var c = swbt_session_config_t(
                save_path: savePath, listen_port: Int32(config.listenPort),
                enable_dht: config.enableDHT ? 1 : 0, enable_lsd: config.enableLSD ? 1 : 0,
                enable_upnp: config.enableUPnP ? 1 : 0, enable_natpmp: config.enableNATPMP ? 1 : 0,
                download_rate_limit: rate(config.downloadRateLimit),
                upload_rate_limit: rate(config.uploadRateLimit)
            )
            return swbt_session_new(&c)
        }
    }

    deinit { swbt_session_free(raw) }

    public func addTorrent(magnet: String, savePath: URL? = nil) async throws -> BTTorrent {
        try await addTorrent(magnet: magnet, resumeData: nil, savePath: savePath)
    }

    public func addTorrent(magnet: String, resumeData: Data?, savePath: URL? = nil) async throws -> BTTorrent {
        try add(magnet, isMagnet: true, resumeData: resumeData, savePath: savePath)
    }

    public func addTorrent(fileURL: URL, savePath: URL? = nil) async throws -> BTTorrent {
        try await addTorrent(fileURL: fileURL, resumeData: nil, savePath: savePath)
    }

    public func addTorrent(fileURL: URL, resumeData: Data?, savePath: URL? = nil) async throws -> BTTorrent {
        guard fileURL.isFileURL else { throw Self.invalidArgument }
        return try add(fileURL.path, isMagnet: false, resumeData: resumeData, savePath: savePath)
    }

    private static var invalidArgument: NSError {
        NSError(domain: "SwiftyBT", code: Int(SWBT_ERR_INVALID_ARG.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Invalid torrent source, save path or resume data."])
    }

    private func add(_ source: String, isMagnet: Bool, resumeData: Data?, savePath: URL?) throws -> BTTorrent {
        guard let raw else {
            throw NSError(domain: "SwiftyBT", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Session unavailable. Check the configuration and platform support."
            ])
        }
        let path = savePath?.path ?? ""
        guard !source.isEmpty, !source.utf8.contains(0), !path.utf8.contains(0),
              savePath?.isFileURL != false, let size = Int32(exactly: resumeData?.count ?? 0)
        else { throw Self.invalidArgument }

        var handle: OpaquePointer?
        let add = isMagnet ? swbt_add_magnet_with_resume : swbt_add_torrent_file_with_resume
        let code = (resumeData ?? Data()).withUnsafeBytes { bytes in
            add(raw, source, path, bytes.bindMemory(to: UInt8.self).baseAddress, size, &handle)
        }
        if code == SWBT_ERR_INVALID_ARG { throw Self.invalidArgument }
        guard code == SWBT_OK, let handle else {
            let message = isMagnet ? "Failed to add magnet link." : "Failed to load torrent file at \(source)."
            throw NSError(domain: "SwiftyBT", code: Int(code.rawValue),
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
        return BTTorrent(session: self, handle: handle)
    }

    public func removeTorrent(_ torrent: BTTorrent, withData: Bool = false) async {
        guard torrent.session === self else { return }
        swbt_remove_torrent(raw, torrent.handle, withData ? 1 : 0)
    }

    public func listTorrents(max: Int = 1024) -> [BTTorrentOverview] {
        guard let raw, max > 0 else { return [] }
        let capacity = min(max, Int(swbt_session_torrent_count(raw)))
        guard capacity > 0 else { return [] }
        var buffer = Array(repeating: swbt_torrent_overview_t(), count: capacity)
        let n = swbt_session_list_overview(raw, &buffer, Int32(capacity))
        return buffer.prefix(Int(n)).map {
            BTTorrentOverview(id: string(from: $0.info_hash), name: string(from: $0.name))
        }
    }

    public func alertsStream(pollIntervalMs: Int = 500, batch: Int = 256) -> AsyncStream<[BTAlert]> {
        AsyncStream(unfolding: { [self] in
            guard raw != nil, batch > 0 else { return nil }
            let capacity = min(batch, 4096)
            var buffer = Array(repeating: swbt_alert_t(), count: capacity)
            while !Task.isCancelled {
                let n = swbt_session_poll_alerts(raw, 0, &buffer, Int32(capacity))
                if n > 0 {
                    return buffer.prefix(Int(n)).map {
                        BTAlert(type: BTAlertType(rawValue: Int($0.type.rawValue)) ?? .torrentError,
                                id: string(from: $0.info_hash), errorCode: Int($0.error_code),
                                message: string(from: $0.message))
                    }
                }
                do { try await delay(milliseconds: pollIntervalMs) } catch { return nil }
            }
            return nil
        })
    }

    public func pollResumeData(timeoutMs: Int = 1000, batch: Int = 128) -> [BTResumeDataItem] {
        guard let raw, batch > 0 else { return [] }
        let capacity = min(batch, 4096)
        var buffer = Array(repeating: swbt_resume_data_t(), count: capacity)
        let n = swbt_session_poll_resume(raw, Int32(clamping: max(0, timeoutMs)), &buffer, Int32(capacity))
        defer { swbt_resume_data_free(&buffer, n) }
        return buffer.prefix(Int(n)).compactMap {
            guard let data = $0.data, $0.size > 0 else { return nil }
            return BTResumeDataItem(id: string(from: $0.info_hash), data: Data(bytes: data, count: Int($0.size)))
        }
    }

    public func setRateLimits(download: Int?, upload: Int?) {
        swbt_session_set_rate_limits(raw, rate(download), rate(upload))
    }

    public func statusUpdatesStream(batch: Int = 256) -> AsyncStream<[BTTorrentStatus]> {
        statusUpdatesStream(intervalMs: postStatusIntervalMs, batch: batch)
    }

    public func statusUpdatesStream(intervalMs: Int, batch: Int = 256) -> AsyncStream<[BTTorrentStatus]> {
        AsyncStream(unfolding: { [self] in
            guard raw != nil, batch > 0 else { return nil }
            let capacity = min(batch, 4096)
            var buffer = Array(repeating: swbt_torrent_status_t(), count: capacity)
            while !Task.isCancelled {
                let n = swbt_session_poll_updates(raw, 0, &buffer, Int32(capacity))
                if n > 0 { return buffer.prefix(Int(n)).map(BTTorrentStatus.init) }
                swbt_session_post_torrent_updates(raw)
                do { try await delay(milliseconds: intervalMs) } catch { return nil }
            }
            return nil
        })
    }
}

@available(iOS 13.0, macOS 13.0, *)
public final class BTTorrent: @unchecked Sendable {
    fileprivate let session: BTSession
    fileprivate let handle: OpaquePointer

    fileprivate init(session: BTSession, handle: OpaquePointer) {
        self.session = session
        self.handle = handle
    }

    deinit { swbt_torrent_handle_free(handle) }

    public func pause() { swbt_torrent_pause(handle) }
    public func resume() { swbt_torrent_resume(handle) }
    public func forceReannounce() { swbt_torrent_force_reannounce(handle) }

    private func snapshot() -> BTTorrentStatus? {
        var value = swbt_torrent_status_t()
        guard swbt_torrent_status(handle, &value) == SWBT_OK else { return nil }
        return BTTorrentStatus(value)
    }

    public func status() -> BTTorrentStatus {
        snapshot() ?? BTTorrentStatus(swbt_torrent_status_t())
    }

    public func currentStatus() async -> BTTorrentStatus { status() }

    public func statusStream(intervalSeconds: Double = 1.0) -> AsyncStream<BTTorrentStatus> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            guard intervalSeconds.isFinite, intervalSeconds > 0 else {
                continuation.finish()
                return
            }
            let ns = UInt64(min(max(intervalSeconds, 0.001), Double(Int32.max)) * 1_000_000_000)
            let task = Task {
                defer { continuation.finish() }
                while !Task.isCancelled, let status = snapshot() {
                    continuation.yield(status)
                    do { try await Task.sleep(nanoseconds: ns) } catch { return }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func id() -> String {
        var buf = [CChar](repeating: 0, count: 65)
        _ = swbt_torrent_infohash(handle, &buf, 65)
        return buf.withUnsafeBytes { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    public func saveResumeData() { swbt_torrent_save_resume(handle) }
    public func totalSize() -> Int64 { swbt_torrent_total_size(handle) }

    public func files() -> [BTFileInfo] {
        (0..<swbt_torrent_file_count(handle)).compactMap { i in
            var fi = swbt_file_info_t()
            guard swbt_torrent_file_info(handle, i, &fi) == SWBT_OK else { return nil }
            return BTFileInfo(index: Int(fi.index), size: fi.size, offset: fi.offset,
                              path: string(from: fi.path), priority: Int(fi.priority))
        }
    }

    public func setFilePriority(index: Int, priority: Int) {
        guard let index = Int32(exactly: index), (0...7).contains(priority) else { return }
        swbt_torrent_set_file_priority(handle, index, Int32(priority))
    }

    public func moveStorage(to newPath: URL) {
        guard newPath.isFileURL, !newPath.path.utf8.contains(0) else { return }
        _ = swbt_torrent_move_storage(handle, newPath.path)
    }

    public func setRateLimits(download: Int?, upload: Int?) {
        swbt_torrent_set_rate_limits(handle, rate(download), rate(upload))
    }
}
