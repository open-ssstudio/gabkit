// Non-blocking loopback TCP for the host's live control (docs/host.md "Agent control: live"). std.Io only offers
// blocking sockets and the host is single-threaded, so the socket calls live here. POSIX and Winsock.
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <process.h>
typedef SOCKET gk_socket;
#define GK_INVALID INVALID_SOCKET
#else
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>
typedef int gk_socket;
#define GK_INVALID (-1)
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif
#endif

static int would_block(void)
{
#ifdef _WIN32
    int e = WSAGetLastError();
    return e == WSAEWOULDBLOCK || e == WSAEINTR;
#else
    return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR;
#endif
}

static int set_nonblocking(gk_socket s)
{
#ifdef _WIN32
    u_long on = 1;
    return ioctlsocket(s, FIONBIO, &on) == 0;
#else
    int flags = fcntl(s, F_GETFL, 0);
    return flags >= 0 && fcntl(s, F_SETFL, flags | O_NONBLOCK) == 0;
#endif
}

static void drop(gk_socket s)
{
#ifdef _WIN32
    closesocket(s);
#else
    close(s);
#endif
}

// Listens on 127.0.0.1:port (0 picks one) and stores the port in `bound`. Returns -1 on failure.
int64_t gk_net_listen(uint16_t port, uint16_t *bound)
{
#ifdef _WIN32
    WSADATA data;
    if (WSAStartup(MAKEWORD(2, 2), &data) != 0) return -1;
#endif
    gk_socket s = socket(AF_INET, SOCK_STREAM, 0);
    if (s == GK_INVALID) return -1;
#ifndef _WIN32
    int on = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char *)&on, sizeof on);
#ifdef SO_NOSIGPIPE
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, (const char *)&on, sizeof on);
#endif
#endif
    struct sockaddr_in addr = { 0 };
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t len = sizeof addr;
    if (bind(s, (struct sockaddr *)&addr, sizeof addr) != 0 || listen(s, 4) != 0 ||
        getsockname(s, (struct sockaddr *)&addr, &len) != 0 || !set_nonblocking(s)) {
        drop(s);
        return -1;
    }
    *bound = ntohs(addr.sin_port);
    return (int64_t)s;
}

// A pending connection as a non-blocking socket, or -1 when none is waiting.
int64_t gk_net_accept(int64_t listener)
{
    gk_socket s = accept((gk_socket)listener, NULL, NULL);
    if (s == GK_INVALID) return -1;
    int on = 1;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&on, sizeof on);
#if !defined(_WIN32) && defined(SO_NOSIGPIPE)
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, (const char *)&on, sizeof on);
#endif
    if (!set_nonblocking(s)) {
        drop(s);
        return -1;
    }
    return (int64_t)s;
}

// Bytes read (> 0), 0 when nothing is waiting, -1 when the peer closed or the socket failed.
int64_t gk_net_recv(int64_t s, void *buf, size_t len)
{
    int64_t n = (int64_t)recv((gk_socket)s, (char *)buf, (int)len, 0);
    if (n > 0) return n;
    if (n == 0) return -1;
    return would_block() ? 0 : -1;
}

// Bytes sent (possibly 0 when the buffer is full), or -1 when the socket failed.
int64_t gk_net_send(int64_t s, const void *buf, size_t len)
{
    int64_t n = (int64_t)send((gk_socket)s, (const char *)buf, (int)len, MSG_NOSIGNAL);
    if (n >= 0) return n;
    return would_block() ? 0 : -1;
}

void gk_net_close(int64_t s)
{
    drop((gk_socket)s);
}

uint32_t gk_net_pid(void)
{
#ifdef _WIN32
    return (uint32_t)_getpid();
#else
    return (uint32_t)getpid();
#endif
}

// Writes `data` to `path`, readable by the current user only where the platform has modes: it holds the token.
int gk_net_write_private(const char *path, const void *data, size_t len)
{
#ifdef _WIN32
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    int ok = fwrite(data, 1, len, f) == len;
    return (fclose(f) == 0 && ok) ? 0 : -1;
#else
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return -1;
    const char *p = (const char *)data;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n <= 0) {
            close(fd);
            return -1;
        }
        p += n;
        len -= (size_t)n;
    }
    return close(fd);
#endif
}
