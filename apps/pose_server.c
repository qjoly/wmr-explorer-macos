/* pose_server.c — streams the head pose over a local WebSocket (JSON, ~60 Hz) so any app can
 * use the headset, e.g. the Three.js page in web/.
 *
 *   {"type":"pose","mode":1,"p":[x,y,z],"q":[x,y,z,w],"ipd":0.0624,"imu_hz":1000,"cam_hz":0,"worn":1,"ts":...}
 * Frame: y up, -z forward (OpenXR). */
#include "../runtime/wmr_rt.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <math.h>
#include <signal.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <errno.h>
#include <CommonCrypto/CommonDigest.h>

static volatile int g_run = 1;

static const char b64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
static int b64_encode(const uint8_t *in, int len, char *out)
{
    int o = 0;
    for (int i = 0; i < len; i += 3) {
        uint32_t v = in[i] << 16 | (i + 1 < len ? in[i + 1] << 8 : 0) | (i + 2 < len ? in[i + 2] : 0);
        out[o++] = b64[(v >> 18) & 63];
        out[o++] = b64[(v >> 12) & 63];
        out[o++] = i + 1 < len ? b64[(v >> 6) & 63] : '=';
        out[o++] = i + 2 < len ? b64[v & 63] : '=';
    }
    out[o] = 0;
    return o;
}

static int ws_handshake(int fd)
{
    char buf[4096];
    int n = recv(fd, buf, sizeof(buf) - 1, 0);
    if (n <= 0) return -1;
    buf[n] = 0;
    char *key = strstr(buf, "Sec-WebSocket-Key:");
    if (!key) return -1;
    key += strlen("Sec-WebSocket-Key:");
    while (*key == ' ') key++;
    char wskey[64];
    int k = 0;
    while (key[k] && key[k] != '\r' && key[k] != '\n' && k < 63) { wskey[k] = key[k]; k++; }
    wskey[k] = 0;

    char combined[256];
    snprintf(combined, sizeof(combined), "%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", wskey);
    uint8_t sha[20];
    CC_SHA1(combined, (CC_LONG)strlen(combined), sha);
    char accept[64];
    b64_encode(sha, 20, accept);

    char resp[512];
    int r = snprintf(resp, sizeof(resp),
                     "HTTP/1.1 101 Switching Protocols\r\n"
                     "Upgrade: websocket\r\n"
                     "Connection: Upgrade\r\n"
                     "Sec-WebSocket-Accept: %s\r\n\r\n", accept);
    return send(fd, resp, r, 0) == r ? 0 : -1;
}

/* Server-to-client text frame: never masked. */
static int ws_send_text(int fd, const char *msg, int len)
{
    uint8_t hdr[10];
    int hl = 0;
    hdr[hl++] = 0x81; /* FIN + text */
    if (len < 126) {
        hdr[hl++] = (uint8_t)len;
    } else if (len < 65536) {
        hdr[hl++] = 126;
        hdr[hl++] = (len >> 8) & 0xff;
        hdr[hl++] = len & 0xff;
    } else return -1;
    if (send(fd, hdr, hl, 0) != hl) return -1;
    return send(fd, msg, len, 0) == len ? 0 : -1;
}

static uint64_t now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

int main(int argc, char **argv)
{
    int port = argc > 1 ? atoi(argv[1]) : 8765;
    signal(SIGPIPE, SIG_IGN);
    if (wmr_rt_init() != 0) return 1;

    int srv = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(srv, 4) < 0) {
        perror("bind/listen");
        return 1;
    }
    printf("[pose_server] listening on ws://localhost:%d (open web/index.html)\n", port);

    while (g_run) {
        int fd = accept(srv, NULL, NULL);
        if (fd < 0) continue;
        printf("[pose_server] client connected\n");
        if (ws_handshake(fd) != 0) { close(fd); continue; }
        uint64_t last = 0;
        while (g_run) {
            uint64_t now = now_ns();
            if (now - last < 16000000ULL) { usleep(2000); continue; } /* ~60 Hz */
            last = now;
            wmr_state s;
            wmr_rt_get_state(&s);
            /* Pose predicted one browser frame ahead. */
            wmr_rt_predict(wmr_rt_now_ns() + 16000000ULL, &s.head);
            char msg[512];
            int len = snprintf(msg, sizeof(msg),
                               "{\"type\":\"pose\",\"mode\":%d,"
                               "\"p\":[%.4f,%.4f,%.4f],\"q\":[%.5f,%.5f,%.5f,%.5f],"
                               "\"ipd\":%.4f,\"imu_hz\":%.0f,\"cam_hz\":%.0f,\"worn\":%d,\"ts\":%llu}",
                               s.mode, s.head.position.x, s.head.position.y, s.head.position.z,
                               s.head.orientation.x, s.head.orientation.y, s.head.orientation.z,
                               s.head.orientation.w, s.ipd, s.imu_hz, s.cam_hz, s.worn,
                               (unsigned long long)s.ts_ns);
            if (ws_send_text(fd, msg, len) != 0) break;
            /* Drain client frames without blocking; a close frame ends the session. */
            struct timeval tv = {0, 1000};
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            uint8_t tmp[256];
            int r = recv(fd, tmp, sizeof(tmp), MSG_DONTWAIT);
            if (r > 0 && (tmp[0] & 0x0f) == 0x8) break; /* close */
            if (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK) break;
        }
        close(fd);
        printf("[pose_server] client disconnected\n");
    }
    wmr_rt_shutdown();
    return 0;
}
