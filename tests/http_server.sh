#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT

cat >"$dir/test_http_server.cpp" <<'CPP'
#include "http_server.hpp"

#include <cassert>
#include <chrono>
#include <future>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

static std::string read_all(int fd) {
    std::string out;
    char buf[4096];
    for (;;) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        out.append(buf, static_cast<size_t>(n));
    }
    return out;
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

    // Both streaming endpoints terminate cleanly when the client disconnects.
    assert_stream_exits_on_disconnect("GET /stream HTTP/1.1\r\n\r\n");
    assert_stream_exits_on_disconnect("GET /stream.raw HTTP/1.1\r\n\r\n");

    return 0;
}
CPP

g++ -std=c++20 -Wall -Wextra -Werror -I. "$dir/test_http_server.cpp" -o "$dir/test_http_server" -pthread
"$dir/test_http_server"
