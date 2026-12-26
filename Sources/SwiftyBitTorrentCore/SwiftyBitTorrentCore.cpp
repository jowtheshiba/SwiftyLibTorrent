#include "SwiftyBitTorrentCore.h"

#if defined(SWBT_USE_LIBTORRENT)
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include <libtorrent/alert_types.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/write_resume_data.hpp>

namespace lt = libtorrent;

struct ResumeItem {
    lt::info_hash_t hashes;
    std::vector<char> data;
};

struct ManagedTorrent {
    explicit ManagedTorrent(lt::torrent_handle t) : handle(std::move(t)) {}
    const lt::torrent_handle handle;
    std::atomic<bool> removed{false};
};

struct swbt_session_t {
    explicit swbt_session_t(const lt::settings_pack& settings) : session(settings) {}

    lt::session session;
    std::string default_save_path = ".";

    // Duplicate adds and lookups share removal state, even during concurrent reads.
    std::mutex torrents_mutex;
    std::map<lt::torrent_handle, std::shared_ptr<ManagedTorrent>> torrents;

    std::mutex alerts_mutex;
    std::deque<swbt_torrent_status_t> updates;
    std::deque<swbt_alert_t> alerts;
    std::deque<ResumeItem> resume;
};

struct swbt_torrent_handle_t {
    swbt_session_t* owner;
    std::shared_ptr<ManagedTorrent> torrent;
};

// libtorrent may throw if removal races a handle operation. Never unwind into Swift.
template <typename Result, typename Fn>
static Result with_torrent(swbt_torrent_handle_t* h, Result fallback, Fn fn) {
    if (!h || h->torrent->removed) return fallback;
    try {
        return fn(h->torrent->handle);
    } catch (...) {}
    return fallback;
}

template <typename Fn>
static void with_torrent(swbt_torrent_handle_t* h, Fn fn) {
    with_torrent(h, false, [&](const lt::torrent_handle& t) { fn(t); return true; });
}

static void fill_hash(const lt::info_hash_t& hashes, char* out, int capacity) {
    static constexpr char hex[] = "0123456789abcdef";
    const auto* bytes = reinterpret_cast<const unsigned char*>(
        hashes.has_v2() ? hashes.v2.data() : hashes.v1.data());
    int size = hashes.has_v2() ? 32 : hashes.has_v1() ? 20 : 0;
    int count = std::min(size, (capacity - 1) / 2);
    for (int i = 0; i < count; ++i) {
        out[2 * i] = hex[bytes[i] >> 4];
        out[2 * i + 1] = hex[bytes[i] & 15];
    }
    out[2 * count] = '\0';
}

template <size_t N>
static void copy_string(char (&out)[N], const std::string& str) {
    auto n = std::min(N - 1, str.size());
    std::memcpy(out, str.data(), n);
    out[n] = '\0';
}

static swbt_state_e torrent_state(const lt::torrent_status& st) {
    if (st.errc) return SWBT_ERROR;
    if (st.flags & lt::torrent_flags::paused)
        return (st.flags & lt::torrent_flags::auto_managed) ? SWBT_QUEUED : SWBT_PAUSED;
    switch (st.state) {
        case lt::torrent_status::checking_files:
        case lt::torrent_status::checking_resume_data: return SWBT_CHECKING;
        case lt::torrent_status::downloading_metadata:
        case lt::torrent_status::downloading: return SWBT_DOWNLOADING;
        case lt::torrent_status::finished: return SWBT_FINISHED;
        case lt::torrent_status::seeding: return SWBT_SEEDING;
        default: return SWBT_UNKNOWN;
    }
}

static constexpr auto status_flags = lt::torrent_handle::query_name
    | lt::torrent_handle::query_accurate_download_counters;

static swbt_torrent_status_t status_from(const lt::torrent_status& st) {
    swbt_torrent_status_t out{};
    out.progress = st.progress;
    out.download_rate = st.download_rate;
    out.upload_rate = st.upload_rate;
    out.total_downloaded = st.total_download;
    out.total_uploaded = st.total_upload;
    out.num_peers = st.num_peers;
    out.num_seeds = st.num_seeds;
    out.state = torrent_state(st);
    out.has_metadata = st.has_metadata;
    fill_hash(st.info_hashes, out.info_hash, sizeof(out.info_hash));
    copy_string(out.name, st.name);
    return out;
}

swbt_session_t* swbt_session_new(const swbt_session_config_t* c) try {
    lt::settings_pack pack;
    pack.set_int(lt::settings_pack::alert_mask, static_cast<int>(
        lt::alert_category::error | lt::alert_category::status | lt::alert_category::storage));
    if (c) {
        pack.set_bool(lt::settings_pack::enable_dht, c->enable_dht != 0);
        pack.set_bool(lt::settings_pack::enable_lsd, c->enable_lsd != 0);
        pack.set_bool(lt::settings_pack::enable_upnp, c->enable_upnp != 0);
        pack.set_bool(lt::settings_pack::enable_natpmp, c->enable_natpmp != 0);
        pack.set_int(lt::settings_pack::download_rate_limit, std::max(0, c->download_rate_limit));
        pack.set_int(lt::settings_pack::upload_rate_limit, std::max(0, c->upload_rate_limit));
        auto port = std::to_string(c->listen_port);
        pack.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:" + port + ",[::]:" + port);
    }
    auto s = std::make_unique<swbt_session_t>(pack);
    if (c && c->save_path && *c->save_path) s->default_save_path = c->save_path;
    return s.release();
} catch (...) { return nullptr; }

void swbt_session_free(swbt_session_t* s) { delete s; }
void swbt_torrent_handle_free(swbt_torrent_handle_t* h) { delete h; }

static bool matches(const lt::info_hash_t& expected, const lt::info_hash_t& actual) {
    return (expected.has_v1() || expected.has_v2())
        && (!expected.has_v1() || expected.v1 == actual.v1)
        && (!expected.has_v2() || expected.v2 == actual.v2);
}

static swbt_error_code_e add_torrent(swbt_session_t* s, const char* source, bool magnet,
    const char* path, const uint8_t* data, int size, swbt_torrent_handle_t** out) try {
    if (!s || !source || !*source || !out || size < 0 || (size && !data)) return SWBT_ERR_INVALID_ARG;
    *out = nullptr;
    lt::error_code ec;
    lt::add_torrent_params p;
    if (size) {
        p = lt::read_resume_data(lt::span<const char>(reinterpret_cast<const char*>(data), size), ec);
        if (ec) return SWBT_ERR_INVALID_ARG;
    }
    if (magnet) {
        auto expected = lt::parse_magnet_uri(source, ec);
        if (ec) return SWBT_ERR_INVALID_ARG;
        if (size) {
            if (!matches(expected.info_hashes, p.info_hashes)
                || (p.ti && !matches(expected.info_hashes, p.ti->info_hashes())))
                return SWBT_ERR_INVALID_ARG;
            lt::parse_magnet_uri(source, p, ec);
            if (ec) return SWBT_ERR_INVALID_ARG;
        } else {
            p = std::move(expected);
        }
    } else {
        p.ti = std::make_shared<lt::torrent_info>(source, ec);
        if (ec) return SWBT_ERR_GENERIC;
        if (size && !matches(p.info_hashes, p.ti->info_hashes())) return SWBT_ERR_INVALID_ARG;
        p.info_hashes = p.ti->info_hashes();
    }
    p.save_path = path && *path ? path : s->default_save_path;
    p.renamed_files.clear();
    std::lock_guard<std::mutex> lock(s->torrents_mutex);
    auto t = s->session.add_torrent(std::move(p), ec);
    if (ec) return SWBT_ERR_GENERIC;
    auto& entry = s->torrents[t];
    if (!entry) entry = std::make_shared<ManagedTorrent>(t);
    *out = new swbt_torrent_handle_t{s, entry};
    return SWBT_OK;
} catch (...) { return SWBT_ERR_GENERIC; }

swbt_error_code_e swbt_add_magnet_with_resume(swbt_session_t* s, const char* uri, const char* path,
    const uint8_t* data, int size, swbt_torrent_handle_t** out) {
    return add_torrent(s, uri, true, path, data, size, out);
}

swbt_error_code_e swbt_add_torrent_file_with_resume(swbt_session_t* s, const char* file, const char* path,
    const uint8_t* data, int size, swbt_torrent_handle_t** out) {
    return add_torrent(s, file, false, path, data, size, out);
}

swbt_error_code_e swbt_add_magnet(swbt_session_t* s, const char* uri, const char* path, swbt_torrent_handle_t** out) {
    return add_torrent(s, uri, true, path, nullptr, 0, out);
}

swbt_error_code_e swbt_add_torrent_file(swbt_session_t* s, const char* file, const char* path, swbt_torrent_handle_t** out) {
    return add_torrent(s, file, false, path, nullptr, 0, out);
}

void swbt_remove_torrent(swbt_session_t* s, swbt_torrent_handle_t* h, int with_data) try {
    if (!s || !h || h->owner != s) return;
    std::lock_guard<std::mutex> lock(s->torrents_mutex);
    auto& t = *h->torrent;
    if (t.removed) return;
    s->session.remove_torrent(t.handle, with_data ? lt::session::delete_files : lt::remove_flags_t{});
    t.removed = true;
    s->torrents.erase(t.handle);
} catch (...) {}

void swbt_torrent_pause(swbt_torrent_handle_t* h) {
    with_torrent(h, [](const auto& t) {
        t.unset_flags(lt::torrent_flags::auto_managed);
        t.pause();
    });
}

void swbt_torrent_resume(swbt_torrent_handle_t* h) {
    with_torrent(h, [](const auto& t) {
        t.resume();
        t.set_flags(lt::torrent_flags::auto_managed);
    });
}

void swbt_torrent_force_reannounce(swbt_torrent_handle_t* h) {
    with_torrent(h, [](const auto& t) { t.force_reannounce(); });
}

swbt_error_code_e swbt_torrent_status(swbt_torrent_handle_t* h, swbt_torrent_status_t* out) {
    if (!out) return SWBT_ERR_INVALID_ARG;
    return with_torrent(h, SWBT_ERR_GENERIC, [&](const auto& t) {
        *out = status_from(t.status(status_flags));
        return SWBT_OK;
    });
}

swbt_error_code_e swbt_torrent_infohash(swbt_torrent_handle_t* h, char* out, int size) {
    if (!out || size <= 0) return SWBT_ERR_INVALID_ARG;
    return with_torrent(h, SWBT_ERR_GENERIC, [&](const auto& t) {
        fill_hash(t.info_hashes(), out, size);
        return SWBT_OK;
    });
}

void swbt_torrent_save_resume(swbt_torrent_handle_t* h) {
    with_torrent(h, [](const auto& t) { t.save_resume_data(lt::torrent_handle::save_info_dict); });
}

void swbt_session_post_torrent_updates(swbt_session_t* s) try {
    if (s) s->session.post_torrent_updates(status_flags);
} catch (...) {}

// pop_alerts invalidates the preceding batch. Copy all supported events under
// one lock, including events destined for a different consumer.
static void collect_alerts(swbt_session_t& s) {
    std::vector<lt::alert*> batch;
    s.session.pop_alerts(&batch);
    for (auto* a : batch) {
        if (auto* update = lt::alert_cast<lt::state_update_alert>(a)) {
            for (const auto& st : update->status) s.updates.push_back(status_from(st));
        } else if (auto* saved = lt::alert_cast<lt::save_resume_data_alert>(a)) {
            s.resume.push_back({saved->params.info_hashes, lt::write_resume_data_buf(saved->params)});
        } else {
            swbt_alert_t result{};
            const lt::torrent_alert* torrent = nullptr;
            if (auto* finished = lt::alert_cast<lt::torrent_finished_alert>(a)) {
                result.type = SWBT_ALERT_TORRENT_FINISHED;
                torrent = finished;
            } else if (auto* metadata = lt::alert_cast<lt::metadata_received_alert>(a)) {
                result.type = SWBT_ALERT_METADATA_RECEIVED;
                torrent = metadata;
            } else if (auto* error = lt::alert_cast<lt::torrent_error_alert>(a)) {
                result.type = SWBT_ALERT_TORRENT_ERROR;
                result.error_code = error->error.value();
                torrent = error;
            } else if (auto* failed = lt::alert_cast<lt::save_resume_data_failed_alert>(a)) {
                result.type = SWBT_ALERT_TORRENT_ERROR;
                result.error_code = failed->error.value();
                torrent = failed;
            } else if (auto* moved = lt::alert_cast<lt::storage_moved_failed_alert>(a)) {
                result.type = SWBT_ALERT_TORRENT_ERROR;
                result.error_code = moved->error.value();
                torrent = moved;
            } else if (auto* tracker = lt::alert_cast<lt::tracker_error_alert>(a)) {
                result.type = SWBT_ALERT_TRACKER_ERROR;
                result.error_code = tracker->error.value();
                torrent = tracker;
            } else continue;

            try {
                fill_hash(torrent->handle.info_hashes(), result.info_hash, sizeof(result.info_hash));
            } catch (const lt::system_error&) {
                // The torrent was removed. Still deliver the event and the rest of the batch.
            }
            copy_string(result.message, a->message());
            // Clients may never subscribe to alerts.
            if (s.alerts.size() >= 1024) s.alerts.pop_front();
            s.alerts.push_back(result);
        }
    }
}

template <typename T, typename Output, typename Copy>
static int poll(swbt_session_t* s, int timeout, Output* out, int max_count,
                std::deque<T> swbt_session_t::*queue, Copy copy) {
    if (!s || !out || max_count <= 0) return 0;
    using namespace std::chrono;
    const auto deadline = steady_clock::now() + milliseconds(timeout);
    int count = 0;
    try {
        auto& pending = s->*queue;
        while (true) {
            {
                std::lock_guard<std::mutex> lock(s->alerts_mutex);
                if (pending.empty()) collect_alerts(*s);
                while (count < max_count && !pending.empty()) {
                    if (!copy(out[count], pending.front())) return count;
                    ++count;
                    pending.pop_front();
                }
            }
            auto remaining = duration_cast<milliseconds>(deadline - steady_clock::now());
            if (count || remaining.count() <= 0) break;
            // Another poller may have already moved our event to pending.
            s->session.wait_for_alert(std::min(remaining, milliseconds(25)));
        }
    } catch (...) {}
    return count;
}

int swbt_session_poll_updates(swbt_session_t* s, int timeout, swbt_torrent_status_t* out, int max_count) {
    return poll(s, timeout, out, max_count, &swbt_session_t::updates,
                [](auto& dst, const auto& src) { dst = src; return true; });
}

int swbt_session_poll_alerts(swbt_session_t* s, int timeout, swbt_alert_t* out, int max_count) {
    return poll(s, timeout, out, max_count, &swbt_session_t::alerts,
                [](auto& dst, const auto& src) { dst = src; return true; });
}

int swbt_session_poll_resume(swbt_session_t* s, int timeout, swbt_resume_data_t* out, int max_count) {
    return poll(s, timeout, out, max_count, &swbt_session_t::resume,
                [](swbt_resume_data_t& dst, const ResumeItem& src) {
        if (src.data.empty() || src.data.size() > INT32_MAX) return false;
        auto* bytes = static_cast<uint8_t*>(std::malloc(src.data.size()));
        if (!bytes) return false;
        std::memcpy(bytes, src.data.data(), src.data.size());
        dst.data = bytes;
        dst.size = static_cast<int32_t>(src.data.size());
        fill_hash(src.hashes, dst.info_hash, sizeof(dst.info_hash));
        return true;
    });
}

void swbt_resume_data_free(swbt_resume_data_t* items, int count) {
    if (!items) return;
    for (int i = 0; i < count; ++i) {
        std::free(const_cast<uint8_t*>(items[i].data));
        items[i] = {};
    }
}

int swbt_session_torrent_count(swbt_session_t* s) try {
    if (!s) return 0;
    std::lock_guard<std::mutex> lock(s->torrents_mutex);
    return static_cast<int>(s->torrents.size());
} catch (...) { return 0; }

int swbt_session_list_overview(swbt_session_t* s, swbt_torrent_overview_t* out, int max_count) try {
    if (!s || !out || max_count <= 0) return 0;
    auto statuses = s->session.get_torrent_status([](const auto&) { return true; }, lt::torrent_handle::query_name);
    int count = 0;
    for (const auto& st : statuses) {
        if (count >= max_count) break;
        auto& item = out[count++];
        fill_hash(st.info_hashes, item.info_hash, sizeof(item.info_hash));
        copy_string(item.name, st.name);
    }
    return count;
} catch (...) { return 0; }

swbt_error_code_e swbt_session_find_torrent(swbt_session_t* s, const char* hash, swbt_torrent_handle_t** out) try {
    if (!s || !hash || !out) return SWBT_ERR_INVALID_ARG;
    *out = nullptr;
    std::lock_guard<std::mutex> lock(s->torrents_mutex);
    for (const auto& [t, entry] : s->torrents) {
        char id[65];
        fill_hash(t.info_hashes(), id, sizeof(id));
        if (std::strcmp(id, hash) == 0) {
            *out = new swbt_torrent_handle_t{s, entry};
            return SWBT_OK;
        }
    }
    return SWBT_ERR_GENERIC;
} catch (...) { return SWBT_ERR_GENERIC; }

int64_t swbt_torrent_total_size(swbt_torrent_handle_t* h) {
    return with_torrent(h, int64_t{0}, [](const auto& t) {
        auto ti = t.torrent_file();
        return ti ? ti->total_size() : 0;
    });
}

int swbt_torrent_file_count(swbt_torrent_handle_t* h) {
    return with_torrent(h, 0, [](const auto& t) {
        auto ti = t.torrent_file();
        return ti ? ti->num_files() : 0;
    });
}

swbt_error_code_e swbt_torrent_file_info(swbt_torrent_handle_t* h, int index, swbt_file_info_t* out) {
    if (!out || index < 0) return SWBT_ERR_INVALID_ARG;
    return with_torrent(h, SWBT_ERR_GENERIC, [&](const auto& t) {
        auto ti = t.torrent_file();
        if (!ti || index >= ti->num_files()) return SWBT_ERR_INVALID_ARG;
        const auto& fs = ti->files();
        lt::file_index_t idx(index);
        out->index = index;
        out->size = fs.file_size(idx);
        out->offset = fs.file_offset(idx);
        copy_string(out->path, fs.file_path(idx));
        out->priority = static_cast<int>(t.file_priority(idx));
        return SWBT_OK;
    });
}

void swbt_torrent_set_file_priority(swbt_torrent_handle_t* h, int index, int priority) {
    if (index < 0 || priority < 0 || priority > 7) return;
    with_torrent(h, [&](const auto& t) {
        auto ti = t.torrent_file();
        if (ti && index < ti->num_files())
            t.file_priority(lt::file_index_t(index), lt::download_priority_t(priority));
    });
}

swbt_error_code_e swbt_torrent_move_storage(swbt_torrent_handle_t* h, const char* path) {
    if (!path || !*path) return SWBT_ERR_INVALID_ARG;
    return with_torrent(h, SWBT_ERR_GENERIC, [&](const auto& t) {
        t.move_storage(path, lt::move_flags_t::always_replace_files);
        return SWBT_OK;
    });
}

void swbt_session_set_rate_limits(swbt_session_t* s, int download, int upload) try {
    if (!s) return;
    lt::settings_pack p;
    if (download >= 0) p.set_int(lt::settings_pack::download_rate_limit, download);
    if (upload >= 0) p.set_int(lt::settings_pack::upload_rate_limit, upload);
    s->session.apply_settings(p);
} catch (...) {}

void swbt_torrent_set_rate_limits(swbt_torrent_handle_t* h, int download, int upload) {
    with_torrent(h, [&](const auto& t) {
        if (download >= 0) t.set_download_limit(download);
        if (upload >= 0) t.set_upload_limit(upload);
    });
}

#else
// No native backend on iOS. A null session makes Swift fail immediately.
swbt_session_t* swbt_session_new(const swbt_session_config_t*) { return nullptr; }
void swbt_session_free(swbt_session_t*) {}
void swbt_torrent_handle_free(swbt_torrent_handle_t*) {}
swbt_error_code_e swbt_add_magnet(swbt_session_t*, const char*, const char*, swbt_torrent_handle_t**) { return SWBT_ERR_GENERIC; }
swbt_error_code_e swbt_add_torrent_file(swbt_session_t*, const char*, const char*, swbt_torrent_handle_t**) { return SWBT_ERR_GENERIC; }
swbt_error_code_e swbt_add_magnet_with_resume(swbt_session_t*, const char*, const char*, const uint8_t*, int, swbt_torrent_handle_t**) { return SWBT_ERR_GENERIC; }
swbt_error_code_e swbt_add_torrent_file_with_resume(swbt_session_t*, const char*, const char*, const uint8_t*, int, swbt_torrent_handle_t**) { return SWBT_ERR_GENERIC; }
void swbt_remove_torrent(swbt_session_t*, swbt_torrent_handle_t*, int) {}
void swbt_torrent_pause(swbt_torrent_handle_t*) {}
void swbt_torrent_resume(swbt_torrent_handle_t*) {}
void swbt_torrent_force_reannounce(swbt_torrent_handle_t*) {}
swbt_error_code_e swbt_torrent_status(swbt_torrent_handle_t*, swbt_torrent_status_t*) { return SWBT_ERR_GENERIC; }
void swbt_session_post_torrent_updates(swbt_session_t*) {}
int swbt_session_poll_updates(swbt_session_t*, int, swbt_torrent_status_t*, int) { return 0; }
swbt_error_code_e swbt_torrent_infohash(swbt_torrent_handle_t*, char*, int) { return SWBT_ERR_GENERIC; }
void swbt_torrent_save_resume(swbt_torrent_handle_t*) {}
int swbt_session_poll_resume(swbt_session_t*, int, swbt_resume_data_t*, int) { return 0; }
void swbt_resume_data_free(swbt_resume_data_t*, int) {}
int swbt_session_torrent_count(swbt_session_t*) { return 0; }
int swbt_session_list_overview(swbt_session_t*, swbt_torrent_overview_t*, int) { return 0; }
swbt_error_code_e swbt_session_find_torrent(swbt_session_t*, const char*, swbt_torrent_handle_t**) { return SWBT_ERR_GENERIC; }
int64_t swbt_torrent_total_size(swbt_torrent_handle_t*) { return 0; }
int swbt_torrent_file_count(swbt_torrent_handle_t*) { return 0; }
swbt_error_code_e swbt_torrent_file_info(swbt_torrent_handle_t*, int, swbt_file_info_t*) { return SWBT_ERR_GENERIC; }
void swbt_torrent_set_file_priority(swbt_torrent_handle_t*, int, int) {}
int swbt_session_poll_alerts(swbt_session_t*, int, swbt_alert_t*, int) { return 0; }
swbt_error_code_e swbt_torrent_move_storage(swbt_torrent_handle_t*, const char*) { return SWBT_ERR_GENERIC; }
void swbt_session_set_rate_limits(swbt_session_t*, int, int) {}
void swbt_torrent_set_rate_limits(swbt_torrent_handle_t*, int, int) {}
#endif
