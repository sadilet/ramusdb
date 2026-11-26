/*
 * rbench: a small RESP2 load generator for key-value servers (RamusDB, Redis).
 *
 * One binary, one client implementation, used unchanged for every target. It depends
 * on nothing but libc and pthreads and knows nothing about the servers it talks to
 * beyond four commands: PING, GET, SET and DEL.
 *
 * Model
 *   - N worker threads, one TCP connection each (TCP_NODELAY), closed loop: a worker
 *     sends a batch of P commands in one write, reads the P replies, repeats.
 *   - P = 1 is plain request/response. For P > 1 the recorded latency of a command is
 *     the round trip of the whole batch it was in (every command in a batch waits for
 *     the batch), recorded once per command.
 *   - Time is split into warm-up and a measured window. A batch counts toward the
 *     phase in which it COMPLETES. Warm-up results are kept separate and never mixed
 *     into the measured numbers. Throughput = measured ok ops / measured seconds.
 *   - Every reply is validated: SET -> +OK, DEL -> :1, GET -> a bulk string of exactly
 *     the right length whose first 8 bytes encode the key. Anything else is a failed
 *     operation and is counted by kind. Nothing is silently ignored.
 *
 * Workloads: set (unique keys), get, update (overwrite existing), del (each key once),
 * mixed (--read-pct GETs, the rest overwrite SETs).
 *
 * Output: progress events on stdout ("EVENT name ...") so a supervisor can sample
 * server CPU/RSS exactly around the measured window, and a JSON result file (--json).
 *
 * Build: cc -O2 -std=c11 -pthread -o rbench rbench.c       (zig cc works too)
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <inttypes.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define RBENCH_VERSION "1.0"

/* ------------------------------------------------------------------------- */
/* Configuration                                                             */
/* ------------------------------------------------------------------------- */

typedef enum { W_SET, W_GET, W_UPDATE, W_DEL, W_MIXED } workload_t;
typedef enum { OP_GET = 0, OP_SET = 1, OP_DEL = 2 } op_t;
static const char *const op_names[3] = {"get", "set", "del"};
static const char *const workload_names[5] = {"set", "get", "update", "del", "mixed"};

static struct {
    const char *host;
    int port;
    workload_t workload;
    int read_pct;
    int clients;
    int pipeline;
    uint64_t keys;
    int key_size;
    int value_size;
    double warmup_s;
    double duration_s;
    uint64_t seed;
    uint64_t max_set_keys;
    uint64_t max_set_mb;
    uint64_t max_warmup_keys;
    uint64_t del_warmup_keys;
    int verify_pct;
    int post_verify;
    int cleanup;
    int io_timeout_s;
    char run_id[8];
    int run_id_len;
    const char *json_path;
} C = {
    .host = "127.0.0.1",
    .port = 6379,
    .workload = W_GET,
    .read_pct = 50,
    .clients = 1,
    .pipeline = 1,
    .keys = 100000,
    .key_size = 16,
    .value_size = 64,
    .warmup_s = 10,
    .duration_s = 30,
    .seed = 1,
    .max_set_keys = 5000000,
    .max_set_mb = 512,
    .max_warmup_keys = 1000000,
    .del_warmup_keys = 0,
    .verify_pct = 100,
    .post_verify = 1,
    .cleanup = 0,
    .io_timeout_s = 20,
    .run_id = "",
    .run_id_len = 0,
    .json_path = NULL,
};

/* ------------------------------------------------------------------------- */
/* Small utilities                                                           */
/* ------------------------------------------------------------------------- */

static inline uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void sleep_ns(uint64_t ns) {
    struct timespec ts = {.tv_sec = (time_t)(ns / 1000000000ull), .tv_nsec = (long)(ns % 1000000000ull)};
    nanosleep(&ts, NULL);
}

static inline uint64_t mix64(uint64_t x) {
    x += 0x9E3779B97F4A7C15ull;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
    return x ^ (x >> 31);
}

static uint64_t splitmix_next(uint64_t *s) {
    *s += 0x9E3779B97F4A7C15ull;
    uint64_t z = *s;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

typedef struct {
    uint64_t s[4];
} rng_t;

static void rng_seed(rng_t *r, uint64_t seed) {
    for (int i = 0; i < 4; i++) r->s[i] = splitmix_next(&seed);
}

static inline uint64_t rotl(uint64_t x, int k) { return (x << k) | (x >> (64 - k)); }

static inline uint64_t rng_next(rng_t *r) { /* xoshiro256** */
    uint64_t *s = r->s;
    uint64_t result = rotl(s[1] * 5, 7) * 9;
    uint64_t t = s[1] << 17;
    s[2] ^= s[0];
    s[3] ^= s[1];
    s[1] ^= s[2];
    s[0] ^= s[3];
    s[2] ^= t;
    s[3] = rotl(s[3], 45);
    return result;
}

static inline uint64_t rng_below(rng_t *r, uint64_t n) {
    return (uint64_t)(((__uint128_t)rng_next(r) * n) >> 64);
}

static void die(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
static void die(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "rbench: ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
    exit(2);
}

static void event(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void event(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    printf("EVENT ");
    vprintf(fmt, ap);
    printf("\n");
    fflush(stdout);
    va_end(ap);
}

/* ------------------------------------------------------------------------- */
/* Keys, values, permutations                                                */
/* ------------------------------------------------------------------------- */

/*
 * Key = class byte ('k' dataset/measured keys, 'w' warm-up keys) + optional run id +
 * zero-padded decimal id, exactly key_size bytes.
 * Value = 8 lowercase hex digits (low 32 bits of the id) + noise taken from a shared
 * buffer at a random offset; exactly value_size bytes. The prefix lets GET check that
 * it got the value that belongs to the key; the noise offset makes every write differ.
 */
#define NOISE_LEN 65536
static char noise[NOISE_LEN];
static const char hexdigits[] = "0123456789abcdef";

static void make_key(char *out, char cls, uint64_t id) {
    out[0] = cls;
    memcpy(out + 1, C.run_id, (size_t)C.run_id_len);
    int digits = C.key_size - 1 - C.run_id_len;
    char *d = out + 1 + C.run_id_len;
    for (int i = digits - 1; i >= 0; i--) {
        d[i] = (char)('0' + id % 10);
        id /= 10;
    }
}

static void make_value(char *out, uint64_t id, uint64_t version) {
    uint32_t lo = (uint32_t)id;
    for (int i = 0; i < 8; i++) out[i] = hexdigits[(lo >> (28 - 4 * i)) & 0xf];
    size_t remaining = (size_t)C.value_size - 8;
    size_t pos = (size_t)(mix64(version) % NOISE_LEN);
    char *dst = out + 8;
    while (remaining > 0) {
        size_t chunk = NOISE_LEN - pos;
        if (chunk > remaining) chunk = remaining;
        memcpy(dst, noise + pos, chunk);
        dst += chunk;
        remaining -= chunk;
        pos = 0;
    }
}

static inline uint64_t fnv1a(const unsigned char *p, size_t n) {
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < n; i++) h = (h ^ p[i]) * 0x100000001b3ull;
    return h;
}

static inline uint64_t digest_entry(uint64_t id, const unsigned char *value, size_t n) {
    return mix64(fnv1a(value, n) ^ mix64(id));
}

/* i -> (i*a + b) mod n, a coprime to n: a bijection that scrambles the order. */
typedef struct {
    uint64_t n, a, b;
} perm_t;

static uint64_t gcd64(uint64_t a, uint64_t b) {
    while (b) {
        uint64_t t = a % b;
        a = b;
        b = t;
    }
    return a;
}

static perm_t perm_make(uint64_t n, uint64_t seed) {
    perm_t p = {.n = n, .a = 1, .b = 0};
    if (n <= 1) return p;
    uint64_t a = mix64(seed) % n;
    if (a < 2) a = 2;
    while (gcd64(a, n) != 1) a++;
    p.a = a % n;
    if (p.a == 0) p.a = 1;
    p.b = mix64(seed ^ 0xABCDEFull) % n;
    return p;
}

static inline uint64_t perm_apply(const perm_t *p, uint64_t i) {
    if (p->n <= 1) return 0;
    return (uint64_t)(((__uint128_t)i * p->a + p->b) % p->n);
}

static uint64_t id_digits_needed(uint64_t max_id) {
    uint64_t d = 1;
    while (max_id >= 10) {
        max_id /= 10;
        d++;
    }
    return d;
}

/* ------------------------------------------------------------------------- */
/* Latency histogram: log-linear, 128 sub-buckets per power of two (<= 0.8% error) */
/* ------------------------------------------------------------------------- */

#define H_BUCKETS (256 + 40 * 128)

typedef struct {
    uint64_t counts[H_BUCKETS];
    uint64_t total, sum, min, max;
} hist_t;

static inline int h_index(uint64_t v) {
    if (v < 256) return (int)v;
    int msb = 63 - __builtin_clzll(v);
    int shift = msb - 7;
    uint64_t top = v >> shift;
    int idx = 256 + (shift - 1) * 128 + (int)(top - 128);
    return idx >= H_BUCKETS ? H_BUCKETS - 1 : idx;
}

static uint64_t h_value_hi(int idx) {
    if (idx < 256) return (uint64_t)idx;
    int k = idx - 256;
    int shift = k / 128 + 1;
    uint64_t top = (uint64_t)(k % 128) + 128;
    return ((top + 1) << shift) - 1;
}

static void h_init(hist_t *h) {
    memset(h, 0, sizeof *h);
    h->min = UINT64_MAX;
}

static inline void h_add(hist_t *h, uint64_t v, uint64_t count) {
    h->counts[h_index(v)] += count;
    h->total += count;
    h->sum += v * count;
    if (v < h->min) h->min = v;
    if (v > h->max) h->max = v;
}

static void h_merge(hist_t *dst, const hist_t *src) {
    for (int i = 0; i < H_BUCKETS; i++) dst->counts[i] += src->counts[i];
    dst->total += src->total;
    dst->sum += src->sum;
    if (src->min < dst->min) dst->min = src->min;
    if (src->max > dst->max) dst->max = src->max;
}

static uint64_t h_percentile(const hist_t *h, double p) {
    if (h->total == 0) return 0;
    uint64_t target = (uint64_t)((p / 100.0) * (double)h->total + 0.999999);
    if (target < 1) target = 1;
    uint64_t cum = 0;
    for (int i = 0; i < H_BUCKETS; i++) {
        cum += h->counts[i];
        if (cum >= target) {
            uint64_t v = h_value_hi(i);
            return v > h->max ? h->max : v;
        }
    }
    return h->max;
}

/* ------------------------------------------------------------------------- */
/* Error samples (first few distinct error messages seen)                    */
/* ------------------------------------------------------------------------- */

#define MAX_ERR_SAMPLES 8
static pthread_mutex_t err_mu = PTHREAD_MUTEX_INITIALIZER;
static char err_samples[MAX_ERR_SAMPLES][128];
static atomic_int err_sample_n;

static void note_error(const char *msg, size_t len) {
    if (atomic_load_explicit(&err_sample_n, memory_order_relaxed) >= MAX_ERR_SAMPLES) return;
    if (len > 120) len = 120;
    pthread_mutex_lock(&err_mu);
    int n = atomic_load(&err_sample_n);
    int dup = 0;
    for (int i = 0; i < n; i++) {
        if (strlen(err_samples[i]) == len && memcmp(err_samples[i], msg, len) == 0) dup = 1;
    }
    if (!dup && n < MAX_ERR_SAMPLES) {
        memcpy(err_samples[n], msg, len);
        err_samples[n][len] = 0;
        atomic_store(&err_sample_n, n + 1);
    }
    pthread_mutex_unlock(&err_mu);
}

static void note_text(const char *msg) { note_error(msg, strlen(msg)); }

/* ------------------------------------------------------------------------- */
/* Connection: command building, reply parsing, batch exchange               */
/* ------------------------------------------------------------------------- */

enum { ST_OK = 0, ST_ERR = 1, ST_BAD = 2, ST_UNDONE = 3 };
enum { EX_OK = 0, EX_IO = 1, EX_PROTO = 2 };

typedef struct {
    int fd;
    char *wbuf;
    size_t wcap, wlen;
    char *rbuf;
    size_t rcap, rpos, rlen;
    uint8_t *pend_op;
    uint64_t *pend_id;
    uint8_t *status;
    int max_batch;
    /* reply interpretation flags */
    bool expect_null;  /* GET must return null */
    bool del_any;      /* DEL may return :0 or :1 */
    bool want_digest;  /* accumulate digest of GET values */
    uint64_t digest;
    char set_hdr[48], get_hdr[48], del_hdr[48], kl_hdr[24], vl_hdr[24];
    size_t set_hdr_len, get_hdr_len, del_hdr_len, kl_len, vl_len;
} conn_t;

static void conn_headers(conn_t *c) {
    c->kl_len = (size_t)snprintf(c->kl_hdr, sizeof c->kl_hdr, "$%d\r\n", C.key_size);
    c->vl_len = (size_t)snprintf(c->vl_hdr, sizeof c->vl_hdr, "$%d\r\n", C.value_size);
    c->set_hdr_len = (size_t)snprintf(c->set_hdr, sizeof c->set_hdr, "*3\r\n$3\r\nSET\r\n");
    c->get_hdr_len = (size_t)snprintf(c->get_hdr, sizeof c->get_hdr, "*2\r\n$3\r\nGET\r\n");
    c->del_hdr_len = (size_t)snprintf(c->del_hdr, sizeof c->del_hdr, "*2\r\n$3\r\nDEL\r\n");
}

static size_t max_cmd_bytes(void) { return 96 + (size_t)C.key_size + (size_t)C.value_size; }

static int conn_open(conn_t *c, int max_batch) {
    memset(c, 0, sizeof *c);
    struct addrinfo hints = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM}, *res = NULL;
    char port[16];
    snprintf(port, sizeof port, "%d", C.port);
    int rc = getaddrinfo(C.host, port, &hints, &res);
    if (rc != 0) {
        fprintf(stderr, "rbench: cannot resolve %s: %s\n", C.host, gai_strerror(rc));
        return -1;
    }
    int fd = -1;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0) break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    if (fd < 0) {
        fprintf(stderr, "rbench: cannot connect to %s:%d: %s\n", C.host, C.port, strerror(errno));
        return -1;
    }
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    struct timeval tv = {.tv_sec = C.io_timeout_s, .tv_usec = 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    c->fd = fd;
    c->max_batch = max_batch;
    c->wcap = (size_t)max_batch * max_cmd_bytes();
    size_t big = (size_t)C.value_size + 4096;
    c->rcap = big * 4 > 262144 ? big * 4 : 262144;
    c->wbuf = malloc(c->wcap);
    c->rbuf = malloc(c->rcap);
    c->pend_op = malloc((size_t)max_batch);
    c->pend_id = malloc((size_t)max_batch * sizeof(uint64_t));
    c->status = malloc((size_t)max_batch);
    if (!c->wbuf || !c->rbuf || !c->pend_op || !c->pend_id || !c->status) {
        fprintf(stderr, "rbench: out of memory allocating connection buffers\n");
        return -1;
    }
    conn_headers(c);
    return 0;
}

static void conn_close(conn_t *c) {
    if (c->fd > 0) close(c->fd);
    free(c->wbuf);
    free(c->rbuf);
    free(c->pend_op);
    free(c->pend_id);
    free(c->status);
    c->fd = -1;
}

static inline void put(conn_t *c, const char *p, size_t n) {
    memcpy(c->wbuf + c->wlen, p, n);
    c->wlen += n;
}

/* Appends one command to the batch and records what reply to expect for it. */
static void append_cmd(conn_t *c, int slot, op_t op, char cls, uint64_t id, uint64_t version) {
    char *key;
    switch (op) {
    case OP_GET:
        put(c, c->get_hdr, c->get_hdr_len);
        break;
    case OP_DEL:
        put(c, c->del_hdr, c->del_hdr_len);
        break;
    default:
        put(c, c->set_hdr, c->set_hdr_len);
        break;
    }
    put(c, c->kl_hdr, c->kl_len);
    key = c->wbuf + c->wlen;
    make_key(key, cls, id);
    c->wlen += (size_t)C.key_size;
    put(c, "\r\n", 2);
    if (op == OP_SET) {
        put(c, c->vl_hdr, c->vl_len);
        make_value(c->wbuf + c->wlen, id, version);
        c->wlen += (size_t)C.value_size;
        put(c, "\r\n", 2);
    }
    c->pend_op[slot] = (uint8_t)op;
    c->pend_id[slot] = id;
}

/* returns 1 = one reply parsed (status set), 0 = need more bytes, -1 = protocol error */
static int parse_one(conn_t *c, int slot, int *status) {
    char *p = c->rbuf + c->rpos;
    size_t avail = c->rlen - c->rpos;
    if (avail < 3) return 0;
    char *nl = memchr(p, '\n', avail);
    if (!nl) {
        if (avail > 4096) {
            note_text("protocol: reply header line too long");
            return -1;
        }
        return 0;
    }
    size_t line = (size_t)(nl - p) + 1;
    if (line < 3 || p[line - 2] != '\r') {
        note_text("protocol: line not terminated by CRLF");
        return -1;
    }
    op_t op = (op_t)c->pend_op[slot];
    uint64_t id = c->pend_id[slot];
    switch (p[0]) {
    case '+':
        *status = (op == OP_SET && line == 5 && memcmp(p, "+OK\r\n", 5) == 0) ? ST_OK : ST_BAD;
        c->rpos += line;
        return 1;
    case '-':
        note_error(p + 1, line - 3);
        *status = ST_ERR;
        c->rpos += line;
        return 1;
    case ':': {
        long long v = 0;
        int neg = 0;
        size_t i = 1;
        if (p[i] == '-') neg = 1, i++;
        for (; i < line - 2; i++) v = v * 10 + (p[i] - '0');
        if (neg) v = -v;
        if (op == OP_DEL && (v == 1 || (c->del_any && v == 0))) *status = ST_OK;
        else *status = ST_BAD;
        c->rpos += line;
        return 1;
    }
    case '$': {
        long long len = 0;
        int neg = 0;
        size_t i = 1;
        if (p[i] == '-') neg = 1, i++;
        for (; i < line - 2; i++) {
            if (p[i] < '0' || p[i] > '9') {
                note_text("protocol: bad bulk length");
                return -1;
            }
            len = len * 10 + (p[i] - '0');
        }
        if (neg) {
            if (len != 1) {
                note_text("protocol: negative bulk length");
                return -1;
            }
            *status = (op == OP_GET && c->expect_null) ? ST_OK : ST_BAD;
            c->rpos += line;
            return 1;
        }
        size_t need = line + (size_t)len + 2;
        if (avail < need) {
            if (need > c->rcap) {
                note_text("protocol: bulk reply larger than client buffer");
                return -1;
            }
            return 0;
        }
        const char *body = p + line;
        if (body[len] != '\r' || body[len + 1] != '\n') {
            note_text("protocol: bulk reply not terminated by CRLF");
            return -1;
        }
        if (op != OP_GET || c->expect_null) {
            *status = ST_BAD;
        } else if (len != C.value_size) {
            *status = ST_BAD;
        } else {
            uint32_t lo = (uint32_t)id;
            int ok = 1;
            for (int k = 0; k < 8; k++) {
                if (body[k] != hexdigits[(lo >> (28 - 4 * k)) & 0xf]) {
                    ok = 0;
                    break;
                }
            }
            *status = ok ? ST_OK : ST_BAD;
            if (ok && c->want_digest) c->digest ^= digest_entry(id, (const unsigned char *)body, (size_t)len);
        }
        c->rpos += need;
        return 1;
    }
    default:
        note_text("protocol: unexpected reply type");
        return -1;
    }
}

/*
 * Sends the batch in c->wbuf and reads exactly n replies. Sending and receiving are
 * interleaved when a batch is bigger than the socket buffers, so a big pipeline can
 * never deadlock against a server that is itself blocked writing replies.
 */
static int exchange(conn_t *c, int n) {
    size_t sent = 0;
    int done = 0;
    for (int i = 0; i < n; i++) c->status[i] = ST_UNDONE;
    while (done < n) {
        if (sent < c->wlen) {
            ssize_t k = send(c->fd, c->wbuf + sent, c->wlen - sent, MSG_DONTWAIT);
            if (k > 0) sent += (size_t)k;
            else if (k < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                note_text(strerror(errno));
                return EX_IO;
            }
        }
        for (;;) {
            int st = ST_BAD;
            int r = parse_one(c, done, &st);
            if (r == 0) break;
            if (r < 0) return EX_PROTO;
            c->status[done++] = (uint8_t)st;
            if (done == n) break;
        }
        if (done == n) break;
        if (c->rpos > 0 && c->rlen == c->rcap) {
            memmove(c->rbuf, c->rbuf + c->rpos, c->rlen - c->rpos);
            c->rlen -= c->rpos;
            c->rpos = 0;
        } else if (c->rpos == c->rlen) {
            c->rpos = c->rlen = 0;
        }
        if (c->rlen == c->rcap) {
            note_text("protocol: reply does not fit in client buffer");
            return EX_PROTO;
        }
        if (sent < c->wlen) {
            ssize_t k = recv(c->fd, c->rbuf + c->rlen, c->rcap - c->rlen, MSG_DONTWAIT);
            if (k > 0) {
                c->rlen += (size_t)k;
            } else if (k == 0) {
                note_text("connection closed by server");
                return EX_IO;
            } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct pollfd pfd = {.fd = c->fd, .events = POLLIN | POLLOUT};
                int pr = poll(&pfd, 1, C.io_timeout_s * 1000);
                if (pr == 0) {
                    note_text("timeout waiting for server");
                    return EX_IO;
                }
            } else if (errno != EINTR) {
                note_text(strerror(errno));
                return EX_IO;
            }
        } else {
            ssize_t k = recv(c->fd, c->rbuf + c->rlen, c->rcap - c->rlen, 0);
            if (k > 0) {
                c->rlen += (size_t)k;
            } else if (k == 0) {
                note_text("connection closed by server");
                return EX_IO;
            } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                note_text("timeout waiting for server");
                return EX_IO;
            } else if (errno != EINTR) {
                note_text(strerror(errno));
                return EX_IO;
            }
        }
    }
    if (c->rlen != c->rpos) {
        note_text("protocol: unexpected extra bytes after replies");
        c->rpos = c->rlen = 0;
        return EX_PROTO;
    }
    c->rpos = c->rlen = 0;
    return EX_OK;
}

/* ------------------------------------------------------------------------- */
/* Shared run state                                                          */
/* ------------------------------------------------------------------------- */

typedef struct {
    uint64_t ok[3], failed[3];
    uint64_t err_replies, bad_replies, io_errors, proto_errors;
} phase_stats_t;

typedef struct {
    phase_stats_t warm, meas;
    hist_t hist;
    uint64_t last_done_ns;
    uint64_t late_ops;
    bool exhausted, fatal;
} tstats_t;

typedef struct {
    int idx;
    conn_t *conn;
    rng_t rng;
    tstats_t *st;
    pthread_t th;
} worker_t;

static struct {
    uint64_t t_start, t_measure, t_end;
    _Atomic uint64_t meas_ok_ops;
    _Atomic int active;
    _Atomic int fatal;
    _Atomic uint64_t set_ctr, set_warm_ctr, del_ctr, del_warm_ctr;
    uint64_t set_limit, set_warm_limit;
    const char *set_reason;
    uint64_t del_n, del_warm_n;
    perm_t del_perm, del_warm_perm;
} G;

static const char *invalid_reasons[16];
static int n_invalid;
static void mark_invalid(const char *reason) {
    if (n_invalid < 16) invalid_reasons[n_invalid++] = reason;
}

static inline void account(phase_stats_t *ps, conn_t *c, int n, int rc) {
    for (int i = 0; i < n; i++) {
        op_t op = (op_t)c->pend_op[i];
        switch (c->status[i]) {
        case ST_OK:
            ps->ok[op]++;
            break;
        case ST_ERR:
            ps->failed[op]++;
            ps->err_replies++;
            break;
        case ST_BAD:
            ps->failed[op]++;
            ps->bad_replies++;
            break;
        default: /* never answered because the connection failed */
            ps->failed[op]++;
            break;
        }
    }
    if (rc == EX_IO) ps->io_errors++;
    else if (rc == EX_PROTO) ps->proto_errors++;
}

/* Like account(), but only records what went wrong (for batches that end after the window). */
static inline void account_failures_only(phase_stats_t *ps, conn_t *c, int n, int rc) {
    for (int i = 0; i < n; i++) {
        op_t op = (op_t)c->pend_op[i];
        switch (c->status[i]) {
        case ST_OK:
            break;
        case ST_ERR:
            ps->failed[op]++;
            ps->err_replies++;
            break;
        case ST_BAD:
            ps->failed[op]++;
            ps->bad_replies++;
            break;
        default:
            ps->failed[op]++;
            break;
        }
    }
    if (rc == EX_IO) ps->io_errors++;
    else if (rc == EX_PROTO) ps->proto_errors++;
}

static inline uint64_t count_ok(const conn_t *c, int n) {
    uint64_t k = 0;
    for (int i = 0; i < n; i++) k += c->status[i] == ST_OK;
    return k;
}

/* ------------------------------------------------------------------------- */
/* The measured workload                                                     */
/* ------------------------------------------------------------------------- */

/* Fills the batch. Returns n > 0, 0 = no work in this phase yet (warm-up stream spent),
 * -1 = measured budget exhausted. */
static int build_batch(worker_t *w, bool warm) {
    conn_t *c = w->conn;
    int P = C.pipeline;
    c->wlen = 0;
    switch (C.workload) {
    case W_GET:
        for (int i = 0; i < P; i++) append_cmd(c, i, OP_GET, 'k', rng_below(&w->rng, C.keys), 0);
        return P;
    case W_UPDATE:
        for (int i = 0; i < P; i++) {
            uint64_t id = rng_below(&w->rng, C.keys);
            append_cmd(c, i, OP_SET, 'k', id, rng_next(&w->rng));
        }
        return P;
    case W_MIXED:
        for (int i = 0; i < P; i++) {
            uint64_t id = rng_below(&w->rng, C.keys);
            if ((int)rng_below(&w->rng, 100) < C.read_pct) append_cmd(c, i, OP_GET, 'k', id, 0);
            else append_cmd(c, i, OP_SET, 'k', id, rng_next(&w->rng));
        }
        return P;
    case W_SET: {
        _Atomic uint64_t *ctr = warm ? &G.set_warm_ctr : &G.set_ctr;
        uint64_t limit = warm ? G.set_warm_limit : G.set_limit;
        uint64_t base = atomic_fetch_add(ctr, (uint64_t)P);
        if (base >= limit) return warm ? 0 : -1;
        int n = (int)((limit - base) < (uint64_t)P ? (limit - base) : (uint64_t)P);
        for (int i = 0; i < n; i++) append_cmd(c, i, OP_SET, warm ? 'w' : 'k', base + (uint64_t)i, rng_next(&w->rng));
        return n;
    }
    case W_DEL: {
        _Atomic uint64_t *ctr = warm ? &G.del_warm_ctr : &G.del_ctr;
        uint64_t limit = warm ? G.del_warm_n : G.del_n;
        const perm_t *perm = warm ? &G.del_warm_perm : &G.del_perm;
        uint64_t base = atomic_fetch_add(ctr, (uint64_t)P);
        if (base >= limit) return warm ? 0 : -1;
        int n = (int)((limit - base) < (uint64_t)P ? (limit - base) : (uint64_t)P);
        for (int i = 0; i < n; i++) append_cmd(c, i, OP_DEL, warm ? 'w' : 'k', perm_apply(perm, base + (uint64_t)i), 0);
        return n;
    }
    }
    return 0;
}

static void *run_worker(void *arg) {
    worker_t *w = arg;
    tstats_t *st = w->st;
    conn_t *c = w->conn;
    c->expect_null = false;
    c->del_any = false;
    c->want_digest = false;
    while (now_ns() < G.t_start) sleep_ns(100000);
    for (;;) {
        uint64_t t0 = now_ns();
        if (t0 >= G.t_end || atomic_load_explicit(&G.fatal, memory_order_relaxed)) break;
        bool warm = t0 < G.t_measure;
        int n = build_batch(w, warm);
        if (n < 0) {
            st->exhausted = true;
            break;
        }
        if (n == 0) { /* warm-up stream spent: idle until the measured window */
            sleep_ns(1000000);
            continue;
        }
        int rc = exchange(c, n);
        uint64_t t1 = now_ns();
        if (t1 < G.t_measure) {
            account(&st->warm, c, n, rc);
        } else if (t1 < G.t_end) {
            account(&st->meas, c, n, rc);
            uint64_t ok = count_ok(c, n);
            if (ok) {
                h_add(&st->hist, t1 - t0, ok);
                atomic_fetch_add_explicit(&G.meas_ok_ops, ok, memory_order_relaxed);
            }
            st->last_done_ns = t1;
        } else {
            /* Finished after the window: its successes are not counted, but its failures
             * must never be dropped, so they are added to the measured failure counts. */
            st->late_ops += (uint64_t)n;
            account_failures_only(&st->meas, c, n, rc);
        }
        if (rc != EX_OK) {
            st->fatal = true;
            atomic_store(&G.fatal, 1);
            break;
        }
    }
    atomic_fetch_sub(&G.active, 1);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Range jobs: populate, verify, cleanup (outside the measured window)       */
/* ------------------------------------------------------------------------- */

typedef struct {
    op_t op;
    char cls;
    uint64_t start, count;
    const perm_t *perm; /* id = perm(start+i) when set, else start+i */
    uint32_t ppm;       /* process an id only if selected: parts per million */
    uint32_t digest_ppm;
    bool expect_null, del_any, want_digest;
    int nthreads;
    uint64_t version_seed;
    /* results */
    _Atomic uint64_t processed, failed, io_failed;
    _Atomic uint64_t digest;
} range_job_t;

typedef struct {
    range_job_t *job;
    conn_t *conn;
    int t;
    pthread_t th;
} rw_t;

static inline bool selected(uint64_t id, char cls, uint32_t ppm) {
    if (ppm >= 1000000u) return true;
    return (mix64(id * 0x9E3779B97F4A7C15ull ^ C.seed ^ (uint64_t)cls) % 1000000u) < ppm;
}

static void *range_worker(void *arg) {
    rw_t *r = arg;
    range_job_t *j = r->job;
    conn_t *c = r->conn;
    uint64_t lo = j->count * (uint64_t)r->t / (uint64_t)j->nthreads;
    uint64_t hi = j->count * (uint64_t)(r->t + 1) / (uint64_t)j->nthreads;
    c->expect_null = j->expect_null;
    c->del_any = j->del_any;
    c->want_digest = j->want_digest;
    c->digest = 0;
    uint64_t local_digest = 0;
    uint64_t i = lo;
    while (i < hi) {
        int nb = 0;
        c->wlen = 0;
        while (i < hi && nb < c->max_batch) {
            uint64_t idx = j->start + i;
            uint64_t id = j->perm ? perm_apply(j->perm, idx) : idx;
            i++;
            if (!selected(id, j->cls, j->ppm)) continue;
            uint64_t version = mix64(j->version_seed ^ id);
            if (j->op == OP_SET && selected(id, j->cls, j->digest_ppm) && j->want_digest) {
                /* digest of the value we are about to store (regenerated; it is deterministic) */
                char tmp[8192];
                if ((size_t)C.value_size <= sizeof tmp) {
                    make_value(tmp, id, version);
                    local_digest ^= digest_entry(id, (const unsigned char *)tmp, (size_t)C.value_size);
                } else {
                    char *big = malloc((size_t)C.value_size);
                    make_value(big, id, version);
                    local_digest ^= digest_entry(id, (const unsigned char *)big, (size_t)C.value_size);
                    free(big);
                }
            }
            append_cmd(c, nb, j->op, j->cls, id, version);
            nb++;
        }
        if (nb == 0) break;
        int rc = exchange(c, nb);
        uint64_t bad = 0;
        for (int k = 0; k < nb; k++) bad += c->status[k] != ST_OK;
        atomic_fetch_add(&j->processed, (uint64_t)nb);
        if (bad) atomic_fetch_add(&j->failed, bad);
        if (rc != EX_OK) {
            atomic_fetch_add(&j->io_failed, 1);
            break;
        }
    }
    uint64_t d = c->digest ^ local_digest;
    atomic_fetch_xor(&j->digest, d);
    c->expect_null = c->del_any = c->want_digest = false;
    return NULL;
}

static void run_job(range_job_t *j, conn_t *conns, int nconns) {
    if (j->count == 0) return;
    int nt = j->nthreads < nconns ? j->nthreads : nconns;
    if ((uint64_t)nt > j->count) nt = (int)j->count;
    j->nthreads = nt;
    rw_t *rws = calloc((size_t)nt, sizeof *rws);
    for (int t = 0; t < nt; t++) {
        rws[t].job = j;
        rws[t].conn = &conns[t];
        rws[t].t = t;
        pthread_create(&rws[t].th, NULL, range_worker, &rws[t]);
    }
    for (int t = 0; t < nt; t++) pthread_join(rws[t].th, NULL);
    free(rws);
}

/* ------------------------------------------------------------------------- */
/* JSON output helpers                                                       */
/* ------------------------------------------------------------------------- */

static void jstr(FILE *f, const char *s) {
    fputc('"', f);
    for (; *s; s++) {
        unsigned char ch = (unsigned char)*s;
        if (ch == '"' || ch == '\\') fprintf(f, "\\%c", ch);
        else if (ch < 0x20) fprintf(f, "\\u%04x", ch);
        else fputc(ch, f);
    }
    fputc('"', f);
}

static double us(uint64_t ns) { return (double)ns / 1000.0; }

/* ------------------------------------------------------------------------- */
/* CLI                                                                       */
/* ------------------------------------------------------------------------- */

static void usage(void) {
    fputs(
        "Usage: rbench [options]\n"
        "  --host H              server host (default 127.0.0.1)\n"
        "  --port N              server port (default 6379)\n"
        "  --workload W          set | get | update | del | mixed   (default get)\n"
        "  --read-pct N          GET percentage for mixed, 0-100 (default 50)\n"
        "  --clients N           concurrent connections / threads (default 1)\n"
        "  --pipeline N          commands per batch (default 1)\n"
        "  --keys N              dataset size / key range (default 100000)\n"
        "  --key-size N          key bytes (default 16)\n"
        "  --value-size N        value bytes, >= 8 (default 64)\n"
        "  --warmup S            warm-up seconds (default 10)\n"
        "  --duration S          measured seconds (default 30)\n"
        "  --seed N              PRNG seed (default 1)\n"
        "  --run-id STR          up to 6 chars inserted into every key (isolates runs)\n"
        "  --max-set-keys N      set: key budget of the measured phase (default 5000000)\n"
        "  --max-set-mb N        set: memory budget (key+value payload MiB) (default 512)\n"
        "  --max-warmup-keys N   set: warm-up key cap (default 1000000, <= budget/4)\n"
        "  --del-warmup-keys N   del: extra keys deleted during warm-up (default max(1000, keys/10))\n"
        "  --verify-pct N        percent of the dataset GET-verified before the run (default 100)\n"
        "  --no-post-verify      skip the integrity check after the run\n"
        "  --cleanup             DEL every key this run created (for shared servers)\n"
        "  --io-timeout S        per-IO timeout seconds (default 20)\n"
        "  --json FILE           write the result as JSON\n"
        "  --version\n",
        stderr);
}

static const char *need_arg(int argc, char **argv, int *i) {
    if (*i + 1 >= argc) die("option %s needs a value", argv[*i]);
    return argv[++*i];
}

static uint64_t parse_u64(const char *s, const char *what) {
    char *end;
    errno = 0;
    unsigned long long v = strtoull(s, &end, 10);
    if (errno || *end || end == s) die("invalid %s: %s", what, s);
    return v;
}

static double parse_dbl(const char *s, const char *what) {
    char *end;
    double v = strtod(s, &end);
    if (*end || end == s || v < 0) die("invalid %s: %s", what, s);
    return v;
}

static void parse_args(int argc, char **argv) {
    bool del_warm_set = false;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "--host")) C.host = need_arg(argc, argv, &i);
        else if (!strcmp(a, "--port")) C.port = (int)parse_u64(need_arg(argc, argv, &i), "port");
        else if (!strcmp(a, "--workload")) {
            const char *v = need_arg(argc, argv, &i);
            int found = -1;
            for (int k = 0; k < 5; k++) if (!strcmp(v, workload_names[k])) found = k;
            if (found < 0) die("unknown workload '%s'", v);
            C.workload = (workload_t)found;
        } else if (!strcmp(a, "--read-pct")) {
            C.read_pct = (int)parse_u64(need_arg(argc, argv, &i), "read-pct");
            if (C.read_pct > 100) die("read-pct must be 0-100");
        } else if (!strcmp(a, "--clients")) C.clients = (int)parse_u64(need_arg(argc, argv, &i), "clients");
        else if (!strcmp(a, "--pipeline")) C.pipeline = (int)parse_u64(need_arg(argc, argv, &i), "pipeline");
        else if (!strcmp(a, "--keys")) C.keys = parse_u64(need_arg(argc, argv, &i), "keys");
        else if (!strcmp(a, "--key-size")) C.key_size = (int)parse_u64(need_arg(argc, argv, &i), "key-size");
        else if (!strcmp(a, "--value-size")) C.value_size = (int)parse_u64(need_arg(argc, argv, &i), "value-size");
        else if (!strcmp(a, "--warmup")) C.warmup_s = parse_dbl(need_arg(argc, argv, &i), "warmup");
        else if (!strcmp(a, "--duration")) C.duration_s = parse_dbl(need_arg(argc, argv, &i), "duration");
        else if (!strcmp(a, "--seed")) C.seed = parse_u64(need_arg(argc, argv, &i), "seed");
        else if (!strcmp(a, "--run-id")) {
            const char *v = need_arg(argc, argv, &i);
            if (strlen(v) > 6) die("run-id is at most 6 characters");
            strcpy(C.run_id, v);
            C.run_id_len = (int)strlen(v);
        } else if (!strcmp(a, "--max-set-keys")) C.max_set_keys = parse_u64(need_arg(argc, argv, &i), "max-set-keys");
        else if (!strcmp(a, "--max-set-mb")) C.max_set_mb = parse_u64(need_arg(argc, argv, &i), "max-set-mb");
        else if (!strcmp(a, "--max-warmup-keys")) C.max_warmup_keys = parse_u64(need_arg(argc, argv, &i), "max-warmup-keys");
        else if (!strcmp(a, "--del-warmup-keys")) {
            C.del_warmup_keys = parse_u64(need_arg(argc, argv, &i), "del-warmup-keys");
            del_warm_set = true;
        } else if (!strcmp(a, "--verify-pct")) {
            C.verify_pct = (int)parse_u64(need_arg(argc, argv, &i), "verify-pct");
            if (C.verify_pct > 100) die("verify-pct must be 0-100");
        } else if (!strcmp(a, "--no-post-verify")) C.post_verify = 0;
        else if (!strcmp(a, "--cleanup")) C.cleanup = 1;
        else if (!strcmp(a, "--io-timeout")) C.io_timeout_s = (int)parse_u64(need_arg(argc, argv, &i), "io-timeout");
        else if (!strcmp(a, "--json")) C.json_path = need_arg(argc, argv, &i);
        else if (!strcmp(a, "--version")) {
            printf("rbench %s\n", RBENCH_VERSION);
            exit(0);
        } else if (!strcmp(a, "-h") || !strcmp(a, "--help")) {
            usage();
            exit(0);
        } else {
            usage();
            die("unknown option %s", a);
        }
    }
    if (C.clients < 1 || C.clients > 4096) die("clients must be 1-4096");
    if (C.pipeline < 1 || C.pipeline > 100000) die("pipeline must be 1-100000");
    if (C.keys < 1) die("keys must be >= 1");
    if (C.value_size < 8) die("value-size must be >= 8");
    if (C.duration_s <= 0) die("duration must be > 0");
    if (!del_warm_set) {
        C.del_warmup_keys = C.keys / 10;
        if (C.del_warmup_keys < 1000) C.del_warmup_keys = 1000;
    }
}

/* ------------------------------------------------------------------------- */
/* Main                                                                      */
/* ------------------------------------------------------------------------- */

static double cpu_secs(const struct rusage *a) {
    return (double)a->ru_utime.tv_sec + (double)a->ru_utime.tv_usec / 1e6 + (double)a->ru_stime.tv_sec +
           (double)a->ru_stime.tv_usec / 1e6;
}

#define MAX_TIMELINE 4096
static double tl_t[MAX_TIMELINE], tl_ops[MAX_TIMELINE], tl_dt[MAX_TIMELINE];
static int tl_n;

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    parse_args(argc, argv);

    /* ---- derived limits and validation ---- */
    bool need_dataset = C.workload == W_GET || C.workload == W_UPDATE || C.workload == W_MIXED || C.workload == W_DEL;
    uint64_t by_keys = C.max_set_keys;
    uint64_t by_mem = (C.max_set_mb << 20) / (uint64_t)(C.key_size + C.value_size);
    G.set_limit = by_keys <= by_mem ? by_keys : by_mem;
    G.set_reason = by_keys <= by_mem ? "key_budget" : "memory_budget";
    if (G.set_limit < 1) G.set_limit = 1;
    G.set_warm_limit = C.max_warmup_keys < G.set_limit / 4 ? C.max_warmup_keys : G.set_limit / 4;
    G.del_n = C.keys;
    G.del_warm_n = C.del_warmup_keys;
    G.del_perm = perm_make(G.del_n, C.seed ^ 0x1111);
    G.del_warm_perm = perm_make(G.del_warm_n, C.seed ^ 0x2222);

    uint64_t max_id = C.keys;
    if (G.set_limit > max_id) max_id = G.set_limit;
    if (G.del_warm_n > max_id) max_id = G.del_warm_n;
    int digits = C.key_size - 1 - C.run_id_len;
    if (digits < 1 || (uint64_t)digits < id_digits_needed(max_id))
        die("key-size %d (with run-id '%s') cannot hold ids up to %" PRIu64 " (needs %" PRIu64 " digits)", C.key_size,
            C.run_id, max_id, id_digits_needed(max_id));

    uint64_t buf_total = (uint64_t)C.clients * (uint64_t)C.pipeline * max_cmd_bytes();
    if (buf_total > (3ull << 30)) die("clients*pipeline*command size = %" PRIu64 " MiB of client buffers; reduce", buf_total >> 20);

    uint64_t ns_state = C.seed;
    for (int i = 0; i < NOISE_LEN; i++) noise[i] = (char)('a' + splitmix_next(&ns_state) % 26);

    /* ---- connect ---- */
    int batch_cap = C.pipeline < 128 ? 128 : C.pipeline;
    {
        size_t cmd = max_cmd_bytes();
        uint64_t cap4 = 4ull << 20;
        uint64_t by_size = cap4 / cmd;
        if (by_size < 1) by_size = 1;
        if ((uint64_t)batch_cap > by_size && (uint64_t)C.pipeline <= by_size) batch_cap = (int)by_size;
        if (batch_cap < C.pipeline) batch_cap = C.pipeline;
    }
    conn_t *conns = calloc((size_t)C.clients, sizeof *conns);
    for (int i = 0; i < C.clients; i++) {
        if (conn_open(&conns[i], batch_cap) != 0) {
            fprintf(stderr, "rbench: connection %d of %d failed\n", i + 1, C.clients);
            return 1;
        }
    }
    {
        static const char ping[] = "*1\r\n$4\r\nPING\r\n";
        char buf[64];
        ssize_t k = send(conns[0].fd, ping, sizeof ping - 1, 0);
        ssize_t r = k > 0 ? recv(conns[0].fd, buf, sizeof buf, 0) : -1;
        if (r < 7 || memcmp(buf, "+PONG\r\n", 7) != 0) {
            fprintf(stderr, "rbench: server did not answer PING with +PONG\n");
            return 1;
        }
    }
    event("connected clients=%d", C.clients);

    /* ---- dataset ---- */
    uint32_t verify_ppm = (uint32_t)C.verify_pct * 10000u;
    uint64_t populate_n = 0, populate_failed = 0, verify_checked = 0, verify_failed = 0;
    uint64_t expected_digest = 0, actual_digest = 0;
    double populate_s = 0, verify_s = 0;
    bool setup_ok = true;
    if (need_dataset) {
        int pop_threads = C.clients < 8 ? C.clients : 8;
        event("populate_start keys=%" PRIu64, C.keys);
        uint64_t p0 = now_ns();
        range_job_t pj = {.op = OP_SET, .cls = 'k', .start = 0, .count = C.keys, .ppm = 1000000, .digest_ppm = verify_ppm,
                          .want_digest = true, .nthreads = pop_threads, .version_seed = C.seed};
        run_job(&pj, conns, C.clients);
        populate_n = atomic_load(&pj.processed);
        populate_failed = atomic_load(&pj.failed) + atomic_load(&pj.io_failed);
        expected_digest = atomic_load(&pj.digest);
        if (C.workload == W_DEL && populate_failed == 0) {
            range_job_t wj = {.op = OP_SET, .cls = 'w', .start = 0, .count = G.del_warm_n, .ppm = 1000000,
                              .nthreads = pop_threads, .version_seed = C.seed};
            run_job(&wj, conns, C.clients);
            populate_failed += atomic_load(&wj.failed) + atomic_load(&wj.io_failed);
            populate_n += atomic_load(&wj.processed);
        }
        populate_s = (double)(now_ns() - p0) / 1e9;
        event("populate_done keys=%" PRIu64 " failed=%" PRIu64 " seconds=%.3f", populate_n, populate_failed, populate_s);
        if (populate_failed) {
            mark_invalid("prepopulation had failed operations");
            setup_ok = false;
        }
        if (setup_ok && C.verify_pct > 0) {
            uint64_t v0 = now_ns();
            range_job_t vj = {.op = OP_GET, .cls = 'k', .start = 0, .count = C.keys, .ppm = verify_ppm, .want_digest = true,
                              .nthreads = pop_threads, .version_seed = C.seed};
            run_job(&vj, conns, C.clients);
            verify_checked = atomic_load(&vj.processed);
            verify_failed = atomic_load(&vj.failed) + atomic_load(&vj.io_failed);
            actual_digest = atomic_load(&vj.digest);
            verify_s = (double)(now_ns() - v0) / 1e9;
            event("verify_done checked=%" PRIu64 " failed=%" PRIu64 " digest_match=%d", verify_checked, verify_failed,
                  expected_digest == actual_digest);
            if (verify_failed) {
                mark_invalid("dataset verification found missing or wrong values");
                setup_ok = false;
            } else if (expected_digest != actual_digest) {
                mark_invalid("dataset digest mismatch after prepopulation");
                setup_ok = false;
            }
        }
    }

    /* ---- measured run ---- */
    tstats_t *stats = calloc((size_t)C.clients, sizeof *stats);
    worker_t *workers = calloc((size_t)C.clients, sizeof *workers);
    for (int i = 0; i < C.clients; i++) h_init(&stats[i].hist);
    double actual_s = 0, client_cpu_s = 0, client_cpu_pct = 0;
    struct rusage ru0, ru1;
    memset(&ru0, 0, sizeof ru0);
    memset(&ru1, 0, sizeof ru1);
    uint64_t t_stop = 0;
    bool ran = false;

    if (setup_ok) {
        uint64_t base = now_ns() + 100000000ull;
        G.t_start = base;
        G.t_measure = base + (uint64_t)(C.warmup_s * 1e9);
        G.t_end = G.t_measure + (uint64_t)(C.duration_s * 1e9);
        atomic_store(&G.active, C.clients);
        for (int i = 0; i < C.clients; i++) {
            workers[i].idx = i;
            workers[i].conn = &conns[i];
            workers[i].st = &stats[i];
            rng_seed(&workers[i].rng, mix64(C.seed + 0x1000ull + (uint64_t)i));
            pthread_create(&workers[i].th, NULL, run_worker, &workers[i]);
        }
        ran = true;
        while (now_ns() < G.t_start) sleep_ns(1000000);
        event("warmup_start seconds=%.3f", C.warmup_s);
        while (now_ns() < G.t_measure) sleep_ns(500000);
        getrusage(RUSAGE_SELF, &ru0);
        uint64_t m0 = now_ns();
        uint64_t last_tl = m0, last_ops = atomic_load(&G.meas_ok_ops);
        event("measure_start seconds=%.3f", C.duration_s);
        while (atomic_load(&G.active) > 0 && now_ns() < G.t_end) {
            sleep_ns(5000000);
            uint64_t t = now_ns();
            if (t - last_tl >= 1000000000ull && tl_n < MAX_TIMELINE && t <= G.t_end) {
                uint64_t ops = atomic_load(&G.meas_ok_ops);
                tl_t[tl_n] = (double)(t - m0) / 1e9;
                tl_ops[tl_n] = (double)(ops - last_ops);
                tl_dt[tl_n] = (double)(t - last_tl) / 1e9;
                tl_n++;
                last_tl = t;
                last_ops = ops;
            }
        }
        getrusage(RUSAGE_SELF, &ru1);
        uint64_t m1 = now_ns();
        event("measure_end");
        for (int i = 0; i < C.clients; i++) pthread_join(workers[i].th, NULL);

        bool any_exhausted = false;
        uint64_t last_done = 0;
        for (int i = 0; i < C.clients; i++) {
            any_exhausted |= stats[i].exhausted;
            if (stats[i].last_done_ns > last_done) last_done = stats[i].last_done_ns;
        }
        bool early = any_exhausted && (C.workload == W_SET || C.workload == W_DEL) && m1 < G.t_end;
        if (early) {
            t_stop = last_done > G.t_measure ? last_done : G.t_measure;
            actual_s = (double)(t_stop - G.t_measure) / 1e9;
        } else {
            actual_s = (double)(G.t_end - G.t_measure) / 1e9;
        }
        double cpu_wall = (double)(m1 - m0) / 1e9;
        client_cpu_s = cpu_secs(&ru1) - cpu_secs(&ru0);
        client_cpu_pct = cpu_wall > 0 ? 100.0 * client_cpu_s / cpu_wall : 0;
    }

    /* ---- aggregate ---- */
    phase_stats_t W = {0}, M = {0};
    hist_t H;
    h_init(&H);
    uint64_t late = 0;
    int fatal_threads = 0;
    bool exhausted_any = false;
    for (int i = 0; i < C.clients; i++) {
        for (int o = 0; o < 3; o++) {
            W.ok[o] += stats[i].warm.ok[o];
            W.failed[o] += stats[i].warm.failed[o];
            M.ok[o] += stats[i].meas.ok[o];
            M.failed[o] += stats[i].meas.failed[o];
        }
        W.err_replies += stats[i].warm.err_replies;
        W.bad_replies += stats[i].warm.bad_replies;
        W.io_errors += stats[i].warm.io_errors;
        W.proto_errors += stats[i].warm.proto_errors;
        M.err_replies += stats[i].meas.err_replies;
        M.bad_replies += stats[i].meas.bad_replies;
        M.io_errors += stats[i].meas.io_errors;
        M.proto_errors += stats[i].meas.proto_errors;
        h_merge(&H, &stats[i].hist);
        late += stats[i].late_ops;
        fatal_threads += stats[i].fatal;
        exhausted_any |= stats[i].exhausted;
    }
    uint64_t m_ok = M.ok[0] + M.ok[1] + M.ok[2];
    uint64_t m_failed = M.failed[0] + M.failed[1] + M.failed[2];
    uint64_t w_ok = W.ok[0] + W.ok[1] + W.ok[2];
    uint64_t w_failed = W.failed[0] + W.failed[1] + W.failed[2];
    if (ran && fatal_threads) mark_invalid("a client connection failed during the run");
    if (ran && m_failed + w_failed > 0) mark_invalid("failed operations during the run (see failures)");
    if (ran && m_ok == 0) mark_invalid("no successful operations in the measured window");

    bool early = ran && exhausted_any && (C.workload == W_SET || C.workload == W_DEL) && !fatal_threads &&
                 t_stop != 0;
    const char *reason = "duration_elapsed";
    uint64_t issued = 0, budget_limit_keys = 0;
    if (C.workload == W_SET) {
        issued = atomic_load(&G.set_ctr);
        if (issued > G.set_limit) issued = G.set_limit;
        budget_limit_keys = G.set_limit;
        if (early) reason = G.set_reason;
    } else if (C.workload == W_DEL) {
        issued = atomic_load(&G.del_ctr);
        if (issued > G.del_n) issued = G.del_n;
        budget_limit_keys = G.del_n;
        if (early) reason = "key_budget";
    }
    bool warm_truncated =
        ran && ((C.workload == W_SET && atomic_load(&G.set_warm_ctr) >= G.set_warm_limit) ||
                (C.workload == W_DEL && atomic_load(&G.del_warm_ctr) >= G.del_warm_n));

    /* ---- post-run integrity check and cleanup (not measured) ---- */
    uint64_t pv_checked = 0, pv_failed = 0;
    bool pv_done = false;
    uint64_t cleanup_n = 0, cleanup_failed = 0;
    if (ran && C.post_verify) {
        int nt = C.clients < 8 ? C.clients : 8;
        pv_done = true;
        const uint64_t cap = 200000;
        if (C.workload == W_SET) {
            uint64_t n = issued;
            uint32_t ppm = n <= cap ? 1000000u : (uint32_t)((double)cap / (double)n * 1e6);
            range_job_t j = {.op = OP_GET, .cls = 'k', .start = 0, .count = n, .ppm = ppm, .nthreads = nt};
            run_job(&j, conns, C.clients);
            pv_checked += atomic_load(&j.processed);
            pv_failed += atomic_load(&j.failed) + atomic_load(&j.io_failed);
        } else if (C.workload == W_DEL) {
            uint64_t del_done = issued;
            uint64_t rest = G.del_n - del_done;
            uint32_t ppm1 = del_done <= cap ? 1000000u : (uint32_t)((double)cap / (double)del_done * 1e6);
            range_job_t j1 = {.op = OP_GET, .cls = 'k', .start = 0, .count = del_done, .perm = &G.del_perm, .ppm = ppm1,
                              .expect_null = true, .nthreads = nt};
            run_job(&j1, conns, C.clients);
            pv_checked += atomic_load(&j1.processed);
            pv_failed += atomic_load(&j1.failed) + atomic_load(&j1.io_failed);
            uint32_t ppm2 = rest <= cap ? 1000000u : (uint32_t)((double)cap / (double)rest * 1e6);
            range_job_t j2 = {.op = OP_GET, .cls = 'k', .start = del_done, .count = rest, .perm = &G.del_perm, .ppm = ppm2,
                              .nthreads = nt};
            run_job(&j2, conns, C.clients);
            pv_checked += atomic_load(&j2.processed);
            pv_failed += atomic_load(&j2.failed) + atomic_load(&j2.io_failed);
        } else {
            uint32_t ppm = C.keys <= cap ? 1000000u : (uint32_t)((double)cap / (double)C.keys * 1e6);
            range_job_t j = {.op = OP_GET, .cls = 'k', .start = 0, .count = C.keys, .ppm = ppm, .nthreads = nt};
            run_job(&j, conns, C.clients);
            pv_checked += atomic_load(&j.processed);
            pv_failed += atomic_load(&j.failed) + atomic_load(&j.io_failed);
        }
        event("post_verify checked=%" PRIu64 " failed=%" PRIu64, pv_checked, pv_failed);
        if (pv_failed) mark_invalid("post-run integrity check failed");
    }
    if (C.cleanup && (ran || populate_n > 0)) {
        int nt = C.clients < 8 ? C.clients : 8;
        struct crange {
            char cls;
            uint64_t n;
        } ranges[3];
        int nr = 0;
        if (C.workload == W_SET) {
            uint64_t a = atomic_load(&G.set_ctr), b = atomic_load(&G.set_warm_ctr);
            ranges[nr++] = (struct crange){'k', a > G.set_limit ? G.set_limit : a};
            ranges[nr++] = (struct crange){'w', b > G.set_warm_limit ? G.set_warm_limit : b};
        } else {
            ranges[nr++] = (struct crange){'k', C.keys};
            if (C.workload == W_DEL) ranges[nr++] = (struct crange){'w', G.del_warm_n};
        }
        for (int r = 0; r < nr; r++) {
            range_job_t j = {.op = OP_DEL, .cls = ranges[r].cls, .start = 0, .count = ranges[r].n, .ppm = 1000000,
                             .del_any = true, .nthreads = nt};
            run_job(&j, conns, C.clients);
            cleanup_n += atomic_load(&j.processed);
            cleanup_failed += atomic_load(&j.failed) + atomic_load(&j.io_failed);
        }
        event("cleanup deleted=%" PRIu64 " failed=%" PRIu64, cleanup_n, cleanup_failed);
    }

    /* ---- JSON ---- */
    FILE *f = C.json_path ? fopen(C.json_path, "w") : stdout;
    if (!f) die("cannot write %s: %s", C.json_path, strerror(errno));
    double ops_s = actual_s > 0 ? (double)m_ok / actual_s : 0;
    double att_s = actual_s > 0 ? (double)(m_ok + m_failed) / actual_s : 0;
    fprintf(f, "{\n \"tool\": \"rbench\", \"version\": \"%s\",\n", RBENCH_VERSION);
    fprintf(f, " \"config\": {\"host\": ");
    jstr(f, C.host);
    fprintf(f, ", \"port\": %d, \"workload\": \"%s\", \"read_pct\": %d, \"clients\": %d, \"pipeline\": %d, \"keys\": %" PRIu64
               ", \"key_size\": %d, \"value_size\": %d, \"warmup_s\": %.3f, \"duration_s\": %.3f, \"seed\": %" PRIu64
               ", \"run_id\": ",
            C.port, workload_names[C.workload], C.workload == W_MIXED ? C.read_pct : (C.workload == W_GET ? 100 : 0),
            C.clients, C.pipeline, C.keys, C.key_size, C.value_size, C.warmup_s, C.duration_s, C.seed);
    jstr(f, C.run_id);
    fprintf(f, ", \"io_timeout_s\": %d, \"latency_scope\": \"batch round trip, recorded once per command\"},\n", C.io_timeout_s);

    fprintf(f, " \"valid\": %s, \"invalid_reasons\": [", n_invalid ? "false" : "true");
    for (int i = 0; i < n_invalid; i++) {
        if (i) fputs(", ", f);
        jstr(f, invalid_reasons[i]);
    }
    fprintf(f, "],\n");

    fprintf(f, " \"termination\": {\"early_terminated\": %s, \"termination_reason\": \"%s\", \"planned_duration_s\": %.3f, "
               "\"actual_duration_s\": %.4f, \"successful_ops\": %" PRIu64 ",\n",
            early ? "true" : "false", reason, C.duration_s, actual_s, m_ok);
    fprintf(f, "   \"budget\": {\"applies\": %s, \"key_budget\": %" PRIu64 ", \"memory_budget_bytes\": %" PRIu64
               ", \"effective_key_limit\": %" PRIu64 ", \"keys_issued\": %" PRIu64 ", \"bytes_issued\": %" PRIu64
               ", \"limit_reached\": ",
            (C.workload == W_SET || C.workload == W_DEL) ? "true" : "false",
            C.workload == W_DEL ? G.del_n : C.max_set_keys, C.workload == W_SET ? (C.max_set_mb << 20) : 0,
            budget_limit_keys, issued, issued * (uint64_t)(C.key_size + C.value_size));
    if (early) fprintf(f, "\"%s\"", reason);
    else fputs("null", f);
    fprintf(f, ", \"warmup_truncated\": %s}},\n", warm_truncated ? "true" : "false");

    fprintf(f, " \"warmup\": {\"ok_ops\": %" PRIu64 ", \"failed_ops\": %" PRIu64 ", \"error_replies\": %" PRIu64
               ", \"bad_replies\": %" PRIu64 ", \"io_errors\": %" PRIu64 ", \"protocol_errors\": %" PRIu64
               ", \"configured_s\": %.3f},\n",
            w_ok, w_failed, W.err_replies, W.bad_replies, W.io_errors, W.proto_errors, C.warmup_s);

    fprintf(f, " \"measure\": {\n  \"total_ops\": %" PRIu64 ", \"ok_ops\": %" PRIu64 ", \"failed_ops\": %" PRIu64
               ", \"duration_s\": %.4f, \"ops_per_sec\": %.1f, \"attempted_ops_per_sec\": %.1f,\n",
            m_ok + m_failed, m_ok, m_failed, actual_s, ops_s, att_s);
    fprintf(f, "  \"by_op\": {");
    for (int o = 0; o < 3; o++)
        fprintf(f, "%s\"%s\": {\"ok\": %" PRIu64 ", \"failed\": %" PRIu64 "}", o ? ", " : "", op_names[o], M.ok[o], M.failed[o]);
    fprintf(f, "},\n  \"failures\": {\"error_replies\": %" PRIu64 ", \"bad_replies\": %" PRIu64 ", \"io_errors\": %" PRIu64
               ", \"protocol_errors\": %" PRIu64 ", \"ops_finished_after_window\": %" PRIu64 "},\n",
            M.err_replies, M.bad_replies, M.io_errors, M.proto_errors, late);
    fprintf(f, "  \"error_samples\": [");
    int ne = atomic_load(&err_sample_n);
    for (int i = 0; i < ne; i++) {
        if (i) fputs(", ", f);
        jstr(f, err_samples[i]);
    }
    fprintf(f, "],\n");
    fprintf(f, "  \"latency_us\": {\"count\": %" PRIu64 ", \"avg\": %.3f, \"min\": %.3f, \"p50\": %.3f, \"p95\": %.3f, "
               "\"p99\": %.3f, \"p99_9\": %.3f, \"max\": %.3f},\n",
            H.total, H.total ? us(H.sum / H.total) : 0.0, H.total ? us(H.min) : 0.0, us(h_percentile(&H, 50)),
            us(h_percentile(&H, 95)), us(h_percentile(&H, 99)), us(h_percentile(&H, 99.9)), us(H.max));
    fprintf(f, "  \"timeline\": [");
    for (int i = 0; i < tl_n; i++)
        fprintf(f, "%s{\"t\": %.2f, \"ops_per_sec\": %.1f}", i ? ", " : "", tl_t[i], tl_dt[i] > 0 ? tl_ops[i] / tl_dt[i] : 0.0);
    fprintf(f, "]\n },\n");

    fprintf(f, " \"client\": {\"threads\": %d, \"cpu_seconds\": %.3f, \"cpu_percent_of_one_core\": %.1f},\n", C.clients,
            client_cpu_s, client_cpu_pct);
    fprintf(f, " \"dataset\": {\"needed\": %s, \"keys\": %" PRIu64 ", \"populated\": %" PRIu64 ", \"populate_failed\": %" PRIu64
               ", \"populate_s\": %.3f, \"verify_pct\": %d, \"verify_checked\": %" PRIu64 ", \"verify_failed\": %" PRIu64
               ", \"verify_s\": %.3f, \"digest\": \"%016" PRIx64 "\", \"digest_match\": %s},\n",
            need_dataset ? "true" : "false", C.keys, populate_n, populate_failed, populate_s, C.verify_pct, verify_checked,
            verify_failed, verify_s, actual_digest, (need_dataset && C.verify_pct > 0 && actual_digest == expected_digest) ? "true" : "false");
    fprintf(f, " \"post_verify\": {\"done\": %s, \"checked\": %" PRIu64 ", \"failed\": %" PRIu64 "},\n", pv_done ? "true" : "false",
            pv_checked, pv_failed);
    fprintf(f, " \"cleanup\": {\"done\": %s, \"deleted\": %" PRIu64 ", \"failed\": %" PRIu64 "}\n}\n", C.cleanup ? "true" : "false",
            cleanup_n, cleanup_failed);
    if (C.json_path) fclose(f);

    for (int i = 0; i < C.clients; i++) conn_close(&conns[i]);
    free(conns);
    free(stats);
    free(workers);
    return setup_ok ? 0 : 3;
}
