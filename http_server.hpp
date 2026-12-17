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

#include <sys/socket.h>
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
};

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
    return std::string(line.substr(sp1 + 1, sp2 - sp1 - 1));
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

inline bool peer_disconnected(int fd) {
    char peek = 0;
    const ssize_t n = recv(fd, &peek, 1, MSG_PEEK | MSG_DONTWAIT);
    if (n == 0) {
        return true;
    }
    if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        return true;
    }
    return false;
}

inline void handle_http_client(int fd, SharedFrameState &state,
                               const std::atomic_bool &exit_program,
                               const char *html_page) {
    char buf[4096];
    const ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    if (n <= 0) {
        close(fd);
        return;
    }
    buf[n] = '\0';
    const std::string path = parse_request_path(std::string_view(buf, static_cast<size_t>(n)));

    if (path == "/" || path == "/index.html") {
        const size_t html_len = std::strlen(html_page);
        const std::string resp = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: text/html; charset=utf-8\r\n"
                                 "Content-Length: " + std::to_string(html_len) + "\r\n"
                                 "Connection: close\r\n\r\n";
        if (send_all(fd, resp)) {
            send_all(fd, html_page, html_len);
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
                                     "Connection: close\r\n\r\n" + body;
            send_all(fd, resp);
            close(fd);
            return;
        }
        const std::string resp = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: image/jpeg\r\n"
                                 "Content-Length: " + std::to_string(frame.size()) + "\r\n"
                                 "Cache-Control: no-store\r\n"
                                 "Connection: close\r\n\r\n";
        if (send_all(fd, resp)) {
            send_all(fd, reinterpret_cast<const char *>(frame.data()), frame.size());
        }
        close(fd);
    } else if (path == "/stream.raw") {
        /* Raw MJPEG stream: consecutive JPEG frames with no multipart framing.
         * ffmpeg can consume this with: ffmpeg -f mjpeg -i http://host:8080/stream.raw ... */
        const std::string resp = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: video/x-mjpeg\r\n"
                                 "Cache-Control: no-store\r\n"
                                 "Connection: keep-alive\r\n\r\n";
        if (!send_all(fd, resp)) {
            close(fd);
            return;
        }

        uint32_t last_count = 0;
        while (!exit_program) {
            std::vector<uint8_t> frame;
            uint32_t count;
            {
                std::lock_guard lock(state.mtx);
                frame = state.latest_frame;
                count = state.frame_count.load();
            }
            if (!frame.empty() && count != last_count) {
                last_count = count;
                if (!send_all(fd, reinterpret_cast<const char *>(frame.data()), frame.size())) {
                    break;
                }
            } else if (peer_disconnected(fd)) {
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(30));
        }
        close(fd);
    } else if (path == "/stream") {
        const std::string resp = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: multipart/x-mixed-replace; boundary=frame\r\n"
                                 "Cache-Control: no-store\r\n"
                                 "Connection: keep-alive\r\n\r\n";
        if (!send_all(fd, resp)) {
            close(fd);
            return;
        }

        uint32_t last_count = 0;
        while (!exit_program) {
            std::vector<uint8_t> frame;
            uint32_t count;
            {
                std::lock_guard lock(state.mtx);
                frame = state.latest_frame;
                count = state.frame_count.load();
            }
            if (!frame.empty() && count != last_count) {
                last_count = count;
                const std::string header = "--frame\r\n"
                                           "Content-Type: image/jpeg\r\n"
                                           "Content-Length: " + std::to_string(frame.size()) + "\r\n\r\n";
                if (!send_all(fd, header) ||
                    !send_all(fd, reinterpret_cast<const char *>(frame.data()), frame.size()) ||
                    !send_all(fd, "\r\n")) {
                    break;
                }
            } else if (peer_disconnected(fd)) {
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(30));
        }
        close(fd);
    } else {
        const std::string body = "Not Found";
        const std::string resp = "HTTP/1.1 404 Not Found\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: " + std::to_string(body.size()) + "\r\n"
                                 "Connection: close\r\n\r\n" + body;
        send_all(fd, resp);
        close(fd);
    }
}
