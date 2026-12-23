#pragma once

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

struct SharedFrameState {
    std::mutex mtx;
    std::vector<uint8_t> latest_frame;
    std::atomic_uint32_t frame_count{0};

    void update(const std::vector<uint8_t> &pic) {
        std::lock_guard lock(mtx);
        latest_frame = pic;
        frame_count++;
    }

    /* Copy the latest frame into `frame` only when it is newer than
     * `last_count`; idle polls (no new frame) copy nothing. */
    bool take_if_new(uint32_t &last_count, std::vector<uint8_t> &frame) {
        std::lock_guard lock(mtx);
        const uint32_t count = frame_count.load();
        if (count == last_count || latest_frame.empty()) {
            return false;
        }
        last_count = count;
        frame = latest_frame;
        return true;
    }
};

inline bool is_http_tchar(unsigned char ch) {
    if ((ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')) {
        return true;
    }
    switch (ch) {
        case '!': case '#': case '$': case '%': case '&': case '\'': case '*':
        case '+': case '-': case '.': case '^': case '_': case '`': case '|': case '~':
            return true;
        default:
            return false;
    }
}

struct ParsedRequestLine {
    std::string method;
    std::string path;
    bool valid{false};
};

inline ParsedRequestLine parse_request_line(std::string_view req) {
    const size_t line_end = req.find_first_of("\r\n");
    const std::string_view line =
        (line_end == std::string_view::npos) ? req : req.substr(0, line_end);
    const size_t sp1 = line.find(' ');
    if (sp1 == std::string_view::npos || sp1 == 0) {
        return {};
    }
    const size_t sp2 = line.find(' ', sp1 + 1);
    if (sp2 == std::string_view::npos || sp2 <= sp1 + 1) {
        return {};
    }
    if (line.find(' ', sp2 + 1) != std::string_view::npos) {
        return {};
    }
    const std::string_view method = line.substr(0, sp1);
    const std::string_view target = line.substr(sp1 + 1, sp2 - sp1 - 1);
    const std::string_view version = line.substr(sp2 + 1);
    for (const unsigned char ch : method) {
        if (!is_http_tchar(ch)) {
            return {};
        }
    }
    for (const unsigned char ch : target) {
        if (ch <= 0x1F || ch == 0x7F) {
            return {};
        }
    }
    if (target.empty() || target[0] != '/' || version.size() != 8 || !version.starts_with("HTTP/")) {
        return {};
    }
    if (version[5] < '0' || version[5] > '9' || version[6] != '.' ||
        version[7] < '0' || version[7] > '9') {
        return {};
    }
    return {std::string(method), std::string(target.substr(0, target.find('?'))), true};
}

inline bool is_head_request_line(std::string_view req) {
    const size_t line_end = req.find_first_of("\r\n");
    const std::string_view line =
        (line_end == std::string_view::npos) ? req : req.substr(0, line_end);
    return line.starts_with("HEAD ");
}

inline std::string parse_request_path(std::string_view req) {
    const size_t line_end = req.find_first_of("\r\n");
    const std::string_view line =
        (line_end == std::string_view::npos) ? req : req.substr(0, line_end);
    const size_t sp1 = line.find(' ');
    if (sp1 == std::string_view::npos) {
        return "/";
    }
    const size_t sp2 = line.find(' ', sp1 + 1);
    if (sp2 == std::string_view::npos || sp2 <= sp1 + 1) {
        return "/";
    }
    const auto target = line.substr(sp1 + 1, sp2 - sp1 - 1);
    return std::string(target.substr(0, target.find('?')));
}

inline bool send_all(int fd, const char *data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        const ssize_t n = send(fd, data + sent, len - sent, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

inline bool send_all(int fd, const std::string &s) {
    return send_all(fd, s.data(), s.size());
}

inline bool send_all_bounded(int fd, const char *data, size_t len, int timeout_ms,
                             const std::atomic_bool *exit_program = nullptr) {
    const bool has_timeout = timeout_ms > 0;
    const auto deadline = has_timeout
        ? std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms)
        : std::chrono::steady_clock::time_point{};
    size_t sent = 0;
    while (sent < len) {
        if (exit_program != nullptr && exit_program->load()) {
            return false;
        }
        if (has_timeout && std::chrono::steady_clock::now() >= deadline) {
            return false;
        }
        const ssize_t n = send(fd, data + sent, len - sent, MSG_NOSIGNAL | MSG_DONTWAIT);
        if (n > 0) {
            sent += static_cast<size_t>(n);
            continue;
        }
        if (n == 0) {
            return false;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno != EAGAIN && errno != EWOULDBLOCK) {
            return false;
        }
        int wait_ms = (exit_program != nullptr) ? 50 : -1;
        if (has_timeout) {
            const auto remaining_us = std::chrono::duration_cast<std::chrono::microseconds>(
                deadline - std::chrono::steady_clock::now()).count();
            if (remaining_us <= 0) {
                return false;
            }
            const int rem_ms = static_cast<int>((remaining_us + 999) / 1000);
            if (wait_ms < 0 || rem_ms < wait_ms) {
                wait_ms = rem_ms;
            }
        }
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLOUT;
        const int ready = poll(&pfd, 1, wait_ms);
        if (ready < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (ready == 0) {
            if (has_timeout && std::chrono::steady_clock::now() >= deadline) {
                return false;
            }
            continue;
        }
        if ((pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0 &&
            (pfd.revents & POLLOUT) == 0) {
            return false;
        }
    }
    return true;
}

inline bool send_all_bounded(int fd, const std::string &s, int timeout_ms,
                             const std::atomic_bool *exit_program = nullptr) {
    return send_all_bounded(fd, s.data(), s.size(), timeout_ms, exit_program);
}

enum class RequestReadStatus {
    Ok,
    Closed,
    BadRequest,
    UriTooLong,
    HeadersTooLarge,
    Error,
};

inline RequestReadStatus read_request_head(int fd, std::string &out,
                                           size_t max_line_bytes = 4096,
                                           size_t max_header_bytes = 16384,
                                           int timeout_ms = 5000) {
    out.clear();
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    char buf[4096];
    bool saw_line_end = false;

    while (out.size() < max_header_bytes) {
        if (timeout_ms > 0) {
            const auto remaining_us = std::chrono::duration_cast<std::chrono::microseconds>(
                deadline - std::chrono::steady_clock::now()).count();
            if (remaining_us <= 0) {
                return RequestReadStatus::Error;
            }
            struct timeval tv{};
            tv.tv_sec = remaining_us / 1000000;
            tv.tv_usec = remaining_us % 1000000;
            (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        }

        const size_t space = max_header_bytes - out.size();
        const size_t chunk = space < sizeof(buf) ? space : sizeof(buf);
        const ssize_t n = recv(fd, buf, chunk, 0);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return RequestReadStatus::Error;
        }
        if (n == 0) {
            return out.empty() ? RequestReadStatus::Closed : RequestReadStatus::BadRequest;
        }

        const size_t prev_len = out.size();
        out.append(buf, static_cast<size_t>(n));

        if (!saw_line_end) {
            const size_t lf = out.find('\n', prev_len);
            if (lf != std::string::npos) {
                if (lf + 1 > max_line_bytes) {
                    return RequestReadStatus::UriTooLong;
                }
                saw_line_end = true;
            } else if (out.size() >= max_line_bytes) {
                return RequestReadStatus::UriTooLong;
            }
        }

        const size_t scan_from = prev_len >= 3 ? prev_len - 3 : 0;
        if (out.find("\r\n\r\n", scan_from) != std::string::npos ||
            out.find("\n\n", scan_from) != std::string::npos) {
            return RequestReadStatus::Ok;
        }
    }
    return saw_line_end ? RequestReadStatus::HeadersTooLarge : RequestReadStatus::UriTooLong;
}

inline void handle_http_client(int fd, SharedFrameState &state,
                               const std::atomic_bool &exit_program,
                               const char *html_page,
                               int recv_timeout_ms = 5000,
                               int send_timeout_ms = 5000) {
    const auto write_str = [&](const std::string &s) {
        return send_all_bounded(fd, s, send_timeout_ms, &exit_program);
    };
    const auto write_buf = [&](const char *data, size_t len) {
        return send_all_bounded(fd, data, len, send_timeout_ms, &exit_program);
    };
    std::string request;
    const RequestReadStatus status = read_request_head(fd, request, 4096, 16384, recv_timeout_ms);
    if (status == RequestReadStatus::UriTooLong) {
        const bool is_head = is_head_request_line(request);
        const std::string body = "URI Too Long";
        const std::string resp = "HTTP/1.1 414 URI Too Long\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: " + std::to_string(body.size()) + "\r\n"
                                 "Connection: close\r\n\r\n";
        if (write_str(resp) && !is_head) {
            write_str(body);
        }
        close(fd);
        return;
    }
    if (status == RequestReadStatus::HeadersTooLarge) {
        const bool is_head = is_head_request_line(request);
        const std::string body = "Request Header Fields Too Large";
        const std::string resp = "HTTP/1.1 431 Request Header Fields Too Large\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: " + std::to_string(body.size()) + "\r\n"
                                 "Connection: close\r\n\r\n";
        if (write_str(resp) && !is_head) {
            write_str(body);
        }
        close(fd);
        return;
    }
    if (status == RequestReadStatus::BadRequest) {
        const bool is_head = is_head_request_line(request);
        const std::string body = "Bad Request";
        const std::string resp = "HTTP/1.1 400 Bad Request\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: " + std::to_string(body.size()) + "\r\n"
                                 "Connection: close\r\n\r\n";
        if (write_str(resp) && !is_head) {
            write_str(body);
        }
        close(fd);
        return;
    }
    if (status != RequestReadStatus::Ok) {
        close(fd);
        return;
    }
    const ParsedRequestLine parsed = parse_request_line(request);
    if (!parsed.valid) {
        const bool is_head = is_head_request_line(request);
        const std::string body = "Bad Request";
        const std::string resp = "HTTP/1.1 400 Bad Request\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: " + std::to_string(body.size()) + "\r\n"
                                 "Connection: close\r\n\r\n";
        if (write_str(resp) && !is_head) {
            write_str(body);
        }
        close(fd);
        return;
    }
    if (parsed.method != "GET" && parsed.method != "HEAD") {
        const std::string body = "Method Not Allowed";
        const std::string resp = "HTTP/1.1 405 Method Not Allowed\r\n"
                                 "Allow: GET, HEAD\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: " + std::to_string(body.size()) + "\r\n"
                                 "Connection: close\r\n\r\n" + body;
        write_str(resp);
        close(fd);
        return;
    }
    const bool is_head = (parsed.method == "HEAD");
    const std::string &path = parsed.path;

    if (path == "/" || path == "/index.html") {
        const size_t html_len = std::strlen(html_page);
        const std::string resp = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: text/html; charset=utf-8\r\n"
                                 "Content-Length: " + std::to_string(html_len) + "\r\n"
                                 "Connection: close\r\n\r\n";
        if (write_str(resp) && !is_head) {
            write_buf(html_page, html_len);
        }
        close(fd);
    } else if (path == "/snapshot") {
        std::vector<uint8_t> frame;
        {
            std::lock_guard lock(state.mtx);
            frame = state.latest_frame;
        }
        if (frame.empty()) {
            const std::string body = "No frame available yet";
            const std::string resp = "HTTP/1.1 503 Service Unavailable\r\n"
                                     "Content-Type: text/plain\r\n"
                                     "Content-Length: " + std::to_string(body.size()) + "\r\n"
                                     "Connection: close\r\n\r\n";
            if (write_str(resp) && !is_head) {
                write_str(body);
            }
            close(fd);
            return;
        }
        const std::string resp = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: image/jpeg\r\n"
                                 "Content-Length: " + std::to_string(frame.size()) + "\r\n"
                                 "Cache-Control: no-store\r\n"
                                 "Connection: close\r\n\r\n";
        if (write_str(resp) && !is_head) {
            write_buf(reinterpret_cast<const char *>(frame.data()), frame.size());
        }
        close(fd);
    } else if (path == "/stream.raw") {
        /* Raw MJPEG stream: consecutive JPEG frames with no multipart framing.
         * ffmpeg can consume this with: ffmpeg -f mjpeg -i http://host:8080/stream.raw ... */
        if (is_head) {
            const std::string resp = "HTTP/1.1 200 OK\r\n"
                                     "Content-Type: video/x-mjpeg\r\n"
                                     "Cache-Control: no-store\r\n"
                                     "Connection: close\r\n\r\n";
            write_str(resp);
            close(fd);
            return;
        }
        const std::string resp = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: video/x-mjpeg\r\n"
                                 "Cache-Control: no-store\r\n"
                                 "Connection: keep-alive\r\n\r\n";
        if (!write_str(resp)) {
            close(fd);
            return;
        }

        uint32_t last_count = 0;
        while (!exit_program) {
            std::vector<uint8_t> frame;
            if (state.take_if_new(last_count, frame)) {
                if (!write_buf(reinterpret_cast<const char *>(frame.data()), frame.size())) {
                    break;
                }
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(30));
        }
        close(fd);
    } else if (path == "/stream") {
        if (is_head) {
            const std::string resp = "HTTP/1.1 200 OK\r\n"
                                     "Content-Type: multipart/x-mixed-replace; boundary=frame\r\n"
                                     "Cache-Control: no-store\r\n"
                                     "Connection: close\r\n\r\n";
            write_str(resp);
            close(fd);
            return;
        }
        const std::string resp = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: multipart/x-mixed-replace; boundary=frame\r\n"
                                 "Cache-Control: no-store\r\n"
                                 "Connection: keep-alive\r\n\r\n";
        if (!write_str(resp)) {
            close(fd);
            return;
        }

        uint32_t last_count = 0;
        while (!exit_program) {
            std::vector<uint8_t> frame;
            if (state.take_if_new(last_count, frame)) {
                const std::string header = "--frame\r\n"
                                           "Content-Type: image/jpeg\r\n"
                                           "Content-Length: " + std::to_string(frame.size()) + "\r\n\r\n";
                if (!write_str(header) ||
                    !write_buf(reinterpret_cast<const char *>(frame.data()), frame.size()) ||
                    !write_str("\r\n")) {
                    break;
                }
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(30));
        }
        close(fd);
    } else {
        const std::string body = "Not Found";
        const std::string resp = "HTTP/1.1 404 Not Found\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: " + std::to_string(body.size()) + "\r\n"
                                 "Connection: close\r\n\r\n";
        if (write_str(resp) && !is_head) {
            write_str(body);
        }
        close(fd);
    }
}
