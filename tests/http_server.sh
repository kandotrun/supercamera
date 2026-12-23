#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT

cat >"$dir/test_http_server.cpp" <<'CPP'
#include "http_server.hpp"

#include <arpa/inet.h>
#include <cassert>
#include <chrono>
#include <future>
#include <netinet/in.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

static std::string read_all_until(int fd, std::chrono::steady_clock::time_point deadline) {
    std::string out;
    char buf[4096];
    for (;;) {
        const auto remaining_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            deadline - std::chrono::steady_clock::now()).count();
        assert(remaining_ms > 0 && "timed out waiting for HTTP response EOF");
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        const int ready = poll(&pfd, 1, static_cast<int>(remaining_ms));
        if (ready < 0 && errno == EINTR) {
            continue;
        }
        assert(ready > 0 && "timed out waiting for HTTP response readability");
        const ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n == 0 || (n < 0 && errno == ECONNRESET)) {
            break;
        }
        assert(n > 0);
        out.append(buf, static_cast<size_t>(n));
    }
    return out;
}

static std::string read_all(int fd, int timeout_ms = 2000) {
    return read_all_until(fd, std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms));
}

static void wait_for_http_ok_peek(int fd, int timeout_ms = 1000) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    char hdr[64];
    for (;;) {
        const ssize_t n = recv(fd, hdr, sizeof(hdr), MSG_PEEK | MSG_DONTWAIT);
        if (n >= 17) {
            assert(std::string(hdr, static_cast<size_t>(n)).starts_with("HTTP/1.1 200 OK\r\n"));
            return;
        }
        if (n == 0) {
            assert(false && "peer closed before sending HTTP 200 header");
        }
        if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
            assert(false && "unexpected recv error while waiting for HTTP header");
        }
        const auto remaining_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            deadline - std::chrono::steady_clock::now()).count();
        assert(remaining_ms > 0 && "timed out waiting for HTTP response header");
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        const int ready = poll(&pfd, 1, static_cast<int>(remaining_ms));
        if (ready < 0 && errno == EINTR) {
            continue;
        }
        assert(ready > 0 && "timed out polling for HTTP response header");
        if (n > 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }
}

static void assert_stream_exits_on_disconnect(const char *request) {
    int fds[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
    SharedFrameState state;
    std::atomic_bool exit_flag{false};

    auto done = std::async(std::launch::async, [&] {
        handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
    });

    assert(send_all(fds[1], std::string(request)));

    // Receive initial HTTP response headers.
    char hdr[512];
    ssize_t n = recv(fds[1], hdr, sizeof(hdr), 0);
    assert(n > 0);
    assert(std::string(hdr, static_cast<size_t>(n)).find("200 OK") != std::string::npos);

    // Half-closing the client write direction (SHUT_WR) must NOT stop streaming.
    assert(shutdown(fds[1], SHUT_WR) == 0);
    std::this_thread::sleep_for(std::chrono::milliseconds(80));

    // Push one frame and verify half-closed client still receives bytes.
    state.update({0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9});
    n = recv(fds[1], hdr, sizeof(hdr), 0);
    assert(n > 0);

    // Fully close the client while exit_flag remains false; next frame write must exit cleanly.
    close(fds[1]);
    state.update({0xFF, 0xD8, 0x03, 0x04, 0xFF, 0xD9});

    auto status = done.wait_for(std::chrono::seconds(2));
    assert(status == std::future_status::ready);
    done.get();
}

int main() {
    // Request-line parsing handles valid, missing-space, and multiline edge cases safely.
    assert(parse_request_path("GET /snapshot HTTP/1.1\r\nHost: local\r\n\r\n") == "/snapshot");
    assert(parse_request_path("GET /snapshot?t=123 HTTP/1.1\r\n") == "/snapshot");
    assert(parse_request_path("GET /index.html? HTTP/1.1\r\n") == "/index.html");
    assert(parse_request_path("GET /other%3Fpath HTTP/1.1\r\n") == "/other%3Fpath");
    assert(parse_request_path("MALFORMED_WITHOUT_SPACES\r\n") == "/");
    assert(parse_request_path("GET /only-one-space\r\nHost: a b\r\n") == "/");

    // 503 snapshot response reports exact Content-Length matching body ("No frame available yet" = 22 bytes).
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        SharedFrameState state;
        std::atomic_bool exit_flag{false};

        std::thread srv([&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
        });
        assert(send_all(fds[1], std::string("GET /snapshot HTTP/1.1\r\n\r\n")));
        const std::string resp = read_all(fds[1]);
        close(fds[1]);
        srv.join();

        const size_t sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos);
        const std::string headers = resp.substr(0, sep);
        const std::string body = resp.substr(sep + 4);
        assert(headers.find("HTTP/1.1 503 Service Unavailable") != std::string::npos);
        assert(headers.find("Content-Length: 22") != std::string::npos);
        assert(body == "No frame available yet");
        assert(body.size() == 22);
    }

    // A snapshot must preserve binary data, including bytes after an embedded NUL.
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        SharedFrameState state;
        state.update({0xff, 0xd8, 0x00, 0x42, 0xff, 0xd9});
        std::atomic_bool exit_flag{false};
        std::thread srv([&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
        });
        assert(send_all(fds[1], std::string("GET /snapshot HTTP/1.1\r\n\r\n")));
        const std::string resp = read_all(fds[1]);
        close(fds[1]);
        srv.join();

        const size_t sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos);
        const std::string headers = resp.substr(0, sep + 2);
        assert(headers.starts_with("HTTP/1.1 200 OK\r\n"));
        assert(headers.find("\r\nContent-Type: image/jpeg\r\n") != std::string::npos);
        assert(headers.find("\r\nContent-Length: 6\r\n") != std::string::npos);
        assert(resp.substr(sep + 4) == std::string("\xff\xd8\x00\x42\xff\xd9", 6));
    }

    // Fragmented request lines must still route to the full path instead of falling back to "/".
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        SharedFrameState state;
        state.update({0xff, 0xd8, 0x11, 0x22, 0xff, 0xd9});
        std::atomic_bool exit_flag{false};
        std::thread srv([&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
        });
        assert(send_all(fds[1], std::string("GET /snap")));
        std::this_thread::sleep_for(std::chrono::milliseconds(30));
        assert(send_all(fds[1], std::string("shot?v=1 HTTP/1.1\r\nHost: local\r\n\r\n")));
        const std::string resp = read_all(fds[1]);
        close(fds[1]);
        srv.join();

        const size_t sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos);
        const std::string headers = resp.substr(0, sep + 2);
        assert(headers.starts_with("HTTP/1.1 200 OK\r\n"));
        assert(headers.find("\r\nContent-Type: image/jpeg\r\n") != std::string::npos);
        assert(resp.substr(sep + 4) == std::string("\xff\xd8\x11\x22\xff\xd9", 6));
    }

    // An overlong request line without a newline must return 414 instead of misrouting to "/".
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        SharedFrameState state;
        std::atomic_bool exit_flag{false};
        std::thread srv([&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
        });
        const std::string huge = "GET /" + std::string(5000, 'a') + " HTTP/1.1\r\n\r\n";
        (void)send_all(fds[1], huge);
        const std::string resp = read_all(fds[1]);
        close(fds[1]);
        srv.join();

        const size_t sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos);
        const std::string headers = resp.substr(0, sep + 2);
        const std::string body = resp.substr(sep + 4);
        assert(headers.starts_with("HTTP/1.1 414 URI Too Long\r\n"));
        assert(headers.find("\r\nContent-Length: " + std::to_string(body.size()) + "\r\n") != std::string::npos);
        assert(body == "URI Too Long");
    }

    // A request line of exactly 4096 bytes ending in LF is accepted, not 414.
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        SharedFrameState state;
        state.update({0xff, 0xd8, 0xaa, 0xbb, 0xff, 0xd9});
        std::atomic_bool exit_flag{false};
        std::thread srv([&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
        });
        const std::string prefix = "GET /snapshot?";
        const std::string suffix = " HTTP/1.1\r\n";
        const std::string exact_line = prefix + std::string(4096 - prefix.size() - suffix.size(), 'q') + suffix;
        assert(exact_line.size() == 4096);
        assert(send_all(fds[1], exact_line + "\r\n"));
        const std::string resp = read_all(fds[1]);
        close(fds[1]);
        srv.join();

        const size_t sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos);
        assert(resp.substr(0, sep + 2).starts_with("HTTP/1.1 200 OK\r\n"));
        assert(resp.substr(sep + 4) == std::string("\xff\xd8\xaa\xbb\xff\xd9", 6));
    }

    // Large headers (> 1024 bytes, e.g. Cookie) over real loopback TCP must be fully drained
    // so closing the socket after a multi-KB snapshot never sends TCP RST and truncates the JPEG.
    {
        int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
        assert(listen_fd >= 0);
        struct sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        assert(bind(listen_fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) == 0);
        assert(listen(listen_fd, 1) == 0);
        socklen_t addr_len = sizeof(addr);
        assert(getsockname(listen_fd, reinterpret_cast<struct sockaddr *>(&addr), &addr_len) == 0);

        std::vector<uint8_t> big_frame(24000, 0x5A);
        big_frame[0] = 0xFF;
        big_frame[1] = 0xD8;
        big_frame[big_frame.size() - 2] = 0xFF;
        big_frame[big_frame.size() - 1] = 0xD9;
        SharedFrameState state;
        state.update(big_frame);
        std::atomic_bool exit_flag{false};

        std::thread srv([&] {
            int accepted = accept(listen_fd, nullptr, nullptr);
            assert(accepted >= 0);
            handle_http_client(accepted, state, exit_flag, "<html>ok</html>");
            close(listen_fd);
        });

        int client_fd = socket(AF_INET, SOCK_STREAM, 0);
        assert(client_fd >= 0);
        int rcvbuf = 4096;
        (void)setsockopt(client_fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
        assert(connect(client_fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) == 0);
        const std::string req = "GET /snapshot HTTP/1.1\r\nHost: 127.0.0.1\r\nCookie: a=" +
                                std::string(2000, 'c') + "\r\n\r\n";
        assert(send_all(client_fd, req));
        const std::string resp = read_all(client_fd);
        close(client_fd);
        srv.join();

        const size_t sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos);
        assert(resp.substr(0, sep + 2).starts_with("HTTP/1.1 200 OK\r\n"));
        assert(resp.substr(sep + 4).size() == big_frame.size());
    }

    // Oversized header blocks (> 16 KiB without blank line) return 431 cleanly.
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        SharedFrameState state;
        std::atomic_bool exit_flag{false};
        std::thread srv([&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
        });
        const std::string huge_headers = "GET /snapshot HTTP/1.1\r\nX-Big: " + std::string(17000, 'h') + "\r\n\r\n";
        (void)send_all(fds[1], huge_headers);
        const std::string resp = read_all(fds[1]);
        close(fds[1]);
        srv.join();

        const size_t sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos);
        assert(resp.substr(0, sep + 2).starts_with("HTTP/1.1 431 Request Header Fields Too Large\r\n"));
        assert(resp.substr(sep + 4) == "Request Header Fields Too Large");
    }

    // A stalled client that never finishes the request line must time out and close cleanly.
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        SharedFrameState state;
        std::atomic_bool exit_flag{false};
        auto done = std::async(std::launch::async, [&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>", 100);
        });
        assert(send_all(fds[1], std::string("GET /snap")));
        auto status = done.wait_for(std::chrono::seconds(2));
        assert(status == std::future_status::ready);
        done.get();
        const std::string resp = read_all(fds[1]);
        close(fds[1]);
        assert(resp.empty());
    }

    // Both streaming endpoints terminate cleanly when the client disconnects.
    assert_stream_exits_on_disconnect("GET /stream HTTP/1.1\r\n\r\n");
    assert_stream_exits_on_disconnect("GET /stream.raw HTTP/1.1\r\n\r\n");

    // take_if_new() copies a frame only when it is newer than the caller's last seen count.
    {
        SharedFrameState state;
        uint32_t last = 0;
        std::vector<uint8_t> out{0xAA};
        assert(!state.take_if_new(last, out));      // nothing captured yet
        assert(out == std::vector<uint8_t>{0xAA});

        state.update({0xFF, 0xD8, 0x01, 0xFF, 0xD9});
        assert(state.take_if_new(last, out));       // first frame is delivered
        assert((out == std::vector<uint8_t>{0xFF, 0xD8, 0x01, 0xFF, 0xD9}));
        assert(last == 1);

        out.assign({0xBB});
        const uint8_t *data_before = out.data();
        assert(!state.take_if_new(last, out));      // idle poll: no copy, no change
        assert(out == std::vector<uint8_t>{0xBB});
        assert(out.data() == data_before);
        assert(last == 1);

        state.update({0xFF, 0xD8, 0x02, 0xFF, 0xD9});
        assert(state.take_if_new(last, out));       // newer frame is delivered once
        assert((out == std::vector<uint8_t>{0xFF, 0xD8, 0x02, 0xFF, 0xD9}));
        assert(last == 2);
        assert(!state.take_if_new(last, out));

        SharedFrameState empty_update;              // an empty frame is never emitted or consumed
        uint32_t empty_last = 0;
        std::vector<uint8_t> empty_out;
        empty_update.update({});
        assert(!empty_update.take_if_new(empty_last, empty_out));
        assert(empty_last == 0);
    }

    // /stream.raw sends each frame exactly once, even while idle polls repeat.
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        SharedFrameState state;
        std::atomic_bool exit_flag{false};
        const std::string f1("\xFF\xD8\x01\x02\xFF\xD9", 6);
        const std::string f2("\xFF\xD8\x03\x04\xFF\xD9", 6);
        state.update({0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9});
        auto done = std::async(std::launch::async, [&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
        });
        assert(send_all(fds[1], std::string("GET /stream.raw HTTP/1.1\r\n\r\n")));
        wait_for_http_ok_peek(fds[1]);
        std::this_thread::sleep_for(std::chrono::milliseconds(200));  // several idle polls
        state.update({0xFF, 0xD8, 0x03, 0x04, 0xFF, 0xD9});
        // Wait (bounded) until both frames reached the client, then allow more idle polls.
        std::string resp;
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        for (;;) {
            struct pollfd pfd{};
            pfd.fd = fds[1];
            pfd.events = POLLIN;
            if (poll(&pfd, 1, 50) > 0) {
                char buf[512];
                const ssize_t n = recv(fds[1], buf, sizeof(buf), MSG_DONTWAIT);
                assert(n > 0);
                resp.append(buf, static_cast<size_t>(n));
            }
            const size_t sep = resp.find("\r\n\r\n");
            if (sep != std::string::npos && resp.size() >= sep + 4 + f1.size() + f2.size()) {
                break;
            }
            assert(std::chrono::steady_clock::now() < deadline && "frames not delivered in time");
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(150));  // a duplicate would show up here
        exit_flag = true;
        assert(done.wait_for(std::chrono::seconds(2)) == std::future_status::ready);
        done.get();
        resp += read_all(fds[1]);
        close(fds[1]);
        const size_t body = resp.find("\r\n\r\n");
        assert(body != std::string::npos);
        assert(resp.substr(body + 4) == f1 + f2);
    }

    // HEAD requests return status and headers with empty bodies and never block on streams.
    {
        auto send_request = [](const std::string &req, SharedFrameState &state, bool shutdown_wr = false) {
            int fds[2];
            assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
            std::atomic_bool exit_flag{false};
            auto done = std::async(std::launch::async, [&] {
                handle_http_client(fds[0], state, exit_flag, "<html>ok</html>");
            });
            if (!req.empty()) {
                assert(send_all(fds[1], req));
            }
            if (shutdown_wr) {
                assert(shutdown(fds[1], SHUT_WR) == 0);
            }
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            const std::string resp = read_all_until(fds[1], deadline);
            close(fds[1]);
            assert(done.wait_until(deadline) == std::future_status::ready);
            done.get();
            return resp;
        };

        SharedFrameState empty_state;
        SharedFrameState populated_state;
        populated_state.update({0xff, 0xd8, 0x01, 0x02, 0xff, 0xd9});

        // HEAD /
        {
            const std::string r = send_request("HEAD / HTTP/1.1\r\n\r\n", empty_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 200 OK\r\n"));
            assert(hdrs.find("\r\nContent-Length: 15\r\n") != std::string::npos);
            assert(r.substr(sep + 4).empty());
        }
        // HEAD /snapshot (503 empty & 200 populated)
        {
            const std::string r = send_request("HEAD /snapshot HTTP/1.1\r\n\r\n", empty_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 503 Service Unavailable\r\n"));
            assert(hdrs.find("\r\nContent-Length: 22\r\n") != std::string::npos);
            assert(r.substr(sep + 4).empty());
        }
        {
            const std::string r = send_request("HEAD /snapshot HTTP/1.1\r\n\r\n", populated_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 200 OK\r\n"));
            assert(hdrs.find("\r\nContent-Type: image/jpeg\r\n") != std::string::npos);
            assert(hdrs.find("\r\nContent-Length: 6\r\n") != std::string::npos);
            assert(r.substr(sep + 4).empty());
        }
        // HEAD /stream and HEAD /stream.raw finish immediately with no body.
        {
            const std::string r = send_request("HEAD /stream HTTP/1.1\r\n\r\n", populated_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 200 OK\r\n"));
            assert(hdrs.find("\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\n") != std::string::npos);
            assert(r.substr(sep + 4).empty());
        }
        {
            const std::string r = send_request("HEAD /stream.raw HTTP/1.1\r\n\r\n", populated_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 200 OK\r\n"));
            assert(hdrs.find("\r\nContent-Type: video/x-mjpeg\r\n") != std::string::npos);
            assert(r.substr(sep + 4).empty());
        }
        // HEAD /unknown -> 404 with Content-Length: 9 and empty body.
        {
            const std::string r = send_request("HEAD /unknown HTTP/1.1\r\n\r\n", empty_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 404 Not Found\r\n"));
            assert(hdrs.find("\r\nContent-Length: 9\r\n") != std::string::npos);
            assert(r.substr(sep + 4).empty());
        }
        // Unsupported methods return 405 Method Not Allowed with Allow: GET, HEAD.
        for (const char *req : {"POST /snapshot HTTP/1.1\r\n\r\n", "PUT / HTTP/1.1\r\n\r\n", "DELETE /stream HTTP/1.1\r\n\r\n"}) {
            const std::string r = send_request(req, populated_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 405 Method Not Allowed\r\n"));
            assert(hdrs.find("\r\nAllow: GET, HEAD\r\n") != std::string::npos);
            assert(r.substr(sep + 4) == "Method Not Allowed");
        }
        // Malformed request lines and truncated requests at EOF return 400 Bad Request.
        for (const char *bad : {
                 "MALFORMED\r\n\r\n",
                 "GET no-leading-slash HTTP/1.1\r\n\r\n",
                 "GET / BADPROTO\r\n\r\n",
                 "GET / extra HTTP/1.1\r\n\r\n",
                 "GET /snap\tshot HTTP/1.1\r\n\r\n",
                 "GET /snap\x7fshot HTTP/1.1\r\n\r\n",
                 "GET /snapshot HTTP/11.0\r\n\r\n",
                 "GET /snapshot HTTP/1.10\r\n\r\n",
             }) {
            const std::string r = send_request(bad, empty_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            assert(r.substr(0, sep + 2).starts_with("HTTP/1.1 400 Bad Request\r\n"));
            assert(r.substr(sep + 4) == "Bad Request");
        }
        {
            const std::string r = send_request("GET /snap", empty_state, true);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            assert(r.substr(0, sep + 2).starts_with("HTTP/1.1 400 Bad Request\r\n"));
            assert(r.substr(sep + 4) == "Bad Request");
        }
        // 400 responses for identifiable HEAD requests omit the response body (RFC 9110 §9.3.2).
        for (const char *bad_head : {
                 "HEAD /snap\tshot HTTP/1.1\r\n\r\n",
                 "HEAD /snapshot HTTP/11.0\r\n\r\n",
                 "HEAD no-leading-slash HTTP/1.1\r\n\r\n",
             }) {
            const std::string r = send_request(bad_head, empty_state);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 400 Bad Request\r\n"));
            assert(hdrs.find("\r\nContent-Length: 11\r\n") != std::string::npos);
            assert(r.substr(sep + 4).empty());
        }
        {
            const std::string r = send_request("HEAD /snapshot HTTP/1.1\r\nHost: local\r\n", empty_state, true);
            const size_t sep = r.find("\r\n\r\n");
            assert(sep != std::string::npos);
            const std::string hdrs = r.substr(0, sep + 2);
            assert(hdrs.starts_with("HTTP/1.1 400 Bad Request\r\n"));
            assert(hdrs.find("\r\nContent-Length: 11\r\n") != std::string::npos);
            assert(r.substr(sep + 4).empty());
        }
        // Empty EOF closes quietly without a response.
        {
            const std::string r = send_request("", empty_state, true);
            assert(r.empty());
        }
    }

    // Stalled clients that stop reading must wait up to send_timeout_ms and then time out cleanly.
    for (const char *req : {"GET /snapshot HTTP/1.1\r\n\r\n", "GET /stream HTTP/1.1\r\n\r\n",
                            "GET /stream.raw HTTP/1.1\r\n\r\n"}) {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        int buf_sz = 4096;
        (void)setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &buf_sz, sizeof(buf_sz));
        (void)setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &buf_sz, sizeof(buf_sz));

        SharedFrameState state;
        std::vector<uint8_t> big_frame(512 * 1024, 0xAB);
        big_frame[0] = 0xFF;
        big_frame[1] = 0xD8;
        big_frame[big_frame.size() - 2] = 0xFF;
        big_frame[big_frame.size() - 1] = 0xD9;
        state.update(big_frame);
        std::atomic_bool exit_flag{false};

        auto done = std::async(std::launch::async, [&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>", 1000, 150);
        });
        assert(send_all(fds[1], std::string(req)));
        // Confirm the handler started sending headers (without draining) before asserting wait duration.
        wait_for_http_ok_peek(fds[1]);
        // Must still be waiting before send_timeout_ms elapses (not aborting on the first EAGAIN).
        assert(done.wait_for(std::chrono::milliseconds(60)) == std::future_status::timeout);
        assert(done.wait_for(std::chrono::seconds(2)) == std::future_status::ready);
        done.get();
        close(fds[1]);
    }

    // Setting exit_program interrupts an in-progress blocked send promptly.
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        int buf_sz = 4096;
        (void)setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &buf_sz, sizeof(buf_sz));
        (void)setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &buf_sz, sizeof(buf_sz));

        SharedFrameState state;
        std::vector<uint8_t> big_frame(512 * 1024, 0xCD);
        big_frame[0] = 0xFF;
        big_frame[1] = 0xD8;
        big_frame[big_frame.size() - 2] = 0xFF;
        big_frame[big_frame.size() - 1] = 0xD9;
        state.update(big_frame);
        std::atomic_bool exit_flag{false};

        auto done = std::async(std::launch::async, [&] {
            handle_http_client(fds[0], state, exit_flag, "<html>ok</html>", 1000, 10000);
        });
        assert(send_all(fds[1], std::string("GET /snapshot HTTP/1.1\r\n\r\n")));
        // Confirm the handler started sending headers (without draining) and stays blocked until exit.
        wait_for_http_ok_peek(fds[1]);
        assert(done.wait_for(std::chrono::milliseconds(80)) == std::future_status::timeout);
        exit_flag = true;
        assert(done.wait_for(std::chrono::milliseconds(500)) == std::future_status::ready);
        done.get();
        close(fds[1]);
    }

    return 0;
}
CPP

g++ -std=c++20 -Wall -Wextra -Werror -I. "$dir/test_http_server.cpp" -o "$dir/test_http_server" -pthread
"$dir/test_http_server"
