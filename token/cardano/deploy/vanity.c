// Tries nonces until XFN's policy on Cardano has an ID of a wanted form. This is the part of `vanity.mjs` that takes
// the time; that script builds what is hashed, runs this, and checks what it finds. See there for what it is for.
//
//   cc -O3 -pthread -o vanity vanity.c
//   vanity <search|bench|id> <prefix or -> <suffix or -> <threads> <from>      the script, in hexadecimal, on standard input
//
// The ID of a policy is BLAKE2b-224 of the byte 3, for Plutus V3, and the script. The script on standard input has
// eight marked bytes where the nonce goes, near its end. Everything before them is hashed once; each nonce then costs
// the one or two blocks that are left.
//
//   search   prints `found <number> <nonce> <id>` for the first number from <from> whose nonce fits, and on standard
//            error, every half minute, how far it is: all numbers below `reached` are done
//   bench    tries for <from> seconds and prints `rate <nonces a second>`
//   id       prints `id <id>` for the nonce of the number <from>, so that the hashing here can be compared

#include <inttypes.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define BLOCK 128
#define ID_BYTES 28
#define NONCE_BYTES 8
#define MAX_THREADS 256

static const uint8_t MARK[NONCE_BYTES] = {0xa5, 0x5a, 0x0f, 0xf0, 0xc3, 0x3c, 0x96, 0x69};

// ---------------------------------------------------------------- BLAKE2b, as in RFC 7693

static const uint64_t IV[8] = {
    0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
    0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL,
};

static const uint8_t SIGMA[12][16] = {
    {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}, {14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3},
    {11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4}, {7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8},
    {9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13}, {2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9},
    {12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11}, {13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10},
    {6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5}, {10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0},
    {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}, {14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3},
};

#define ROTR(x, n) (((x) >> (n)) | ((x) << (64 - (n))))
#define G(a, b, c, d, x, y)  \
    a = a + b + (x);         \
    d = ROTR(d ^ a, 32);     \
    c = c + d;               \
    b = ROTR(b ^ c, 24);     \
    a = a + b + (y);         \
    d = ROTR(d ^ a, 16);     \
    c = c + d;               \
    b = ROTR(b ^ c, 63);

static inline uint64_t load64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, 8);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    v = __builtin_bswap64(v);
#endif
    return v;
}

// Takes one block into `h`. `bytes` is how many bytes are hashed up to the end of this block.
static inline void compress(uint64_t h[8], const uint8_t *block, uint64_t bytes, int is_last) {
    uint64_t m[16], v[16];
    for (int i = 0; i < 16; i++) m[i] = load64(block + 8 * i);
    for (int i = 0; i < 8; i++) {
        v[i] = h[i];
        v[i + 8] = IV[i];
    }
    v[12] ^= bytes;
    if (is_last) v[14] = ~v[14];
    for (int r = 0; r < 12; r++) {
        const uint8_t *s = SIGMA[r];
        G(v[0], v[4], v[8], v[12], m[s[0]], m[s[1]]);
        G(v[1], v[5], v[9], v[13], m[s[2]], m[s[3]]);
        G(v[2], v[6], v[10], v[14], m[s[4]], m[s[5]]);
        G(v[3], v[7], v[11], v[15], m[s[6]], m[s[7]]);
        G(v[0], v[5], v[10], v[15], m[s[8]], m[s[9]]);
        G(v[1], v[6], v[11], v[12], m[s[10]], m[s[11]]);
        G(v[2], v[7], v[8], v[13], m[s[12]], m[s[13]]);
        G(v[3], v[4], v[9], v[14], m[s[14]], m[s[15]]);
    }
    for (int i = 0; i < 8; i++) h[i] ^= v[i] ^ v[i + 8];
}

// ---------------------------------------------------------------- what is hashed

static uint64_t midway[8];   // After every block that no nonce changes.
static uint64_t hashed_before; // How many bytes those blocks hold.
static uint8_t *rest;        // The blocks from the one the nonce begins in, padded with zeros.
static size_t rest_bytes;    // What of them is the script.
static size_t rest_blocks;
static size_t nonce_at;      // Where in `rest` the nonce goes.

static uint8_t want[ID_BYTES], want_mask[ID_BYTES];

static void fail(const char *why) {
    fprintf(stderr, "%s\n", why);
    exit(2);
}

static int digit(int c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static void read_script(void) {
    size_t room = 1 << 16, length = 0;
    uint8_t *bytes = malloc(room);
    if (!bytes) fail("No memory");
    int high = -1, c;
    while ((c = getchar()) != EOF) {
        int d = digit(c);
        if (d < 0) continue;
        if (high < 0) {
            high = d;
            continue;
        }
        if (length == room && !(bytes = realloc(bytes, room *= 2))) fail("No memory");
        bytes[length++] = (uint8_t)(high << 4 | d);
        high = -1;
    }
    // A CBOR byte string: what it holds is the script the ledger hashes, after the language's tag.
    size_t header = length == 0 ? 0 : bytes[0] == 0x58 ? 2 : bytes[0] == 0x59 ? 3 : bytes[0] == 0x5a ? 5 : 0;
    if (header == 0 || length <= header) fail("Not a script");
    size_t total = length - header + 1;
    uint8_t *all = calloc(total + 2 * BLOCK, 1);
    if (!all) fail("No memory");
    all[0] = 3;
    memcpy(all + 1, bytes + header, length - header);
    free(bytes);

    size_t place = 0, places = 0;
    for (size_t i = 0; i + NONCE_BYTES <= total; i++) {
        if (memcmp(all + i, MARK, NONCE_BYTES) == 0) {
            place = i;
            places++;
        }
    }
    if (places != 1) fail("The place of the nonce is not clear");

    // BLAKE2b-224: the parameters go into the first word.
    for (int i = 0; i < 8; i++) midway[i] = IV[i];
    midway[0] ^= 0x01010000ULL ^ ID_BYTES;
    // A block is only taken in once more is known to follow, because the last one is marked. More always follows
    // the blocks before the nonce: the nonce itself.
    size_t fixed = place / BLOCK;
    for (size_t b = 0; b < fixed; b++) compress(midway, all + b * BLOCK, (b + 1) * BLOCK, 0);
    hashed_before = fixed * BLOCK;
    rest = all + hashed_before;
    rest_bytes = total - hashed_before;
    rest_blocks = (rest_bytes + BLOCK - 1) / BLOCK;
    nonce_at = place - hashed_before;
}

static inline void id_of(uint64_t number, uint8_t *blocks, uint8_t id[ID_BYTES]) {
    for (int i = 0; i < NONCE_BYTES; i++) blocks[nonce_at + i] = (uint8_t)(number >> (56 - 8 * i));
    uint64_t h[8];
    memcpy(h, midway, sizeof h);
    for (size_t b = 0; b + 1 < rest_blocks; b++) compress(h, blocks + b * BLOCK, hashed_before + (b + 1) * BLOCK, 0);
    compress(h, blocks + (rest_blocks - 1) * BLOCK, hashed_before + rest_bytes, 1);
    for (int i = 0; i < ID_BYTES; i++) id[i] = (uint8_t)(h[i / 8] >> (8 * (i % 8)));
}

static void read_wanted(const char *prefix, const char *suffix) {
    size_t head = strcmp(prefix, "-") ? strlen(prefix) : 0, tail = strcmp(suffix, "-") ? strlen(suffix) : 0;
    if (head + tail > 2 * ID_BYTES) fail("More digits than an ID has");
    for (size_t i = 0; i < head + tail; i++) {
        int d = digit(i < head ? prefix[i] : suffix[i - head]);
        if (d < 0) fail("The prefix and the suffix are hexadecimal digits");
        size_t at = i < head ? i : 2 * ID_BYTES - tail + (i - head);
        int shift = at % 2 ? 0 : 4;
        want[at / 2] |= (uint8_t)(d << shift);
        want_mask[at / 2] |= (uint8_t)(15 << shift);
    }
}

static inline int fits(const uint8_t id[ID_BYTES]) {
    for (int i = 0; i < ID_BYTES; i++) {
        if ((id[i] & want_mask[i]) != want[i]) return 0;
    }
    return 1;
}

static void print_hex(const uint8_t *bytes, size_t length) {
    for (size_t i = 0; i < length; i++) printf("%02x", bytes[i]);
}

// ---------------------------------------------------------------- the search

typedef struct {
    pthread_t thread;
    uint64_t from, step;
    _Atomic uint64_t tried, next;
    char pad[64];
} Worker;

static Worker workers[MAX_THREADS];
static atomic_int stop;
static atomic_flag is_found = ATOMIC_FLAG_INIT;

static void *work(void *arg) {
    Worker *w = arg;
    uint8_t *blocks = malloc(rest_blocks * BLOCK);
    if (!blocks) fail("No memory");
    memcpy(blocks, rest, rest_blocks * BLOCK);
    uint8_t id[ID_BYTES];
    uint64_t number = w->from;
    while (!atomic_load_explicit(&stop, memory_order_relaxed)) {
        for (int i = 0; i < 4096; i++, number += w->step) {
            id_of(number, blocks, id);
            if (!fits(id)) continue;
            if (!atomic_flag_test_and_set(&is_found)) {
                uint8_t nonce[NONCE_BYTES];
                for (int k = 0; k < NONCE_BYTES; k++) nonce[k] = (uint8_t)(number >> (56 - 8 * k));
                printf("found %" PRIu64 " ", number);
                print_hex(nonce, NONCE_BYTES);
                printf(" ");
                print_hex(id, ID_BYTES);
                printf("\n");
                fflush(stdout);
            }
            atomic_store(&stop, 1);
            break;
        }
        atomic_fetch_add_explicit(&w->tried, 4096, memory_order_relaxed);
        atomic_store_explicit(&w->next, number, memory_order_relaxed);
    }
    free(blocks);
    return NULL;
}

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
    if (argc != 6) fail("Usage: vanity <search|bench|id> <prefix or -> <suffix or -> <threads> <from>, with the script on standard input");
    const char *mode = argv[1];
    int threads = atoi(argv[4]);
    uint64_t from = strtoull(argv[5], NULL, 10);
    if (threads < 1 || threads > MAX_THREADS) fail("From 1 to 256 threads");
    read_wanted(argv[2], argv[3]);
    read_script();

    if (strcmp(mode, "id") == 0) {
        uint8_t id[ID_BYTES];
        id_of(from, rest, id);
        printf("id ");
        print_hex(id, ID_BYTES);
        printf("\n");
        return 0;
    }
    int is_bench = strcmp(mode, "bench") == 0;
    if (!is_bench && strcmp(mode, "search") != 0) fail("search, bench or id");

    double started = now(), reported = started;
    for (int i = 0; i < threads; i++) {
        // Each thread tries every `threads`-th number.
        workers[i].from = is_bench ? (uint64_t)i : from + (uint64_t)i;
        workers[i].step = (uint64_t)threads;
        atomic_store(&workers[i].next, workers[i].from);
        if (pthread_create(&workers[i].thread, NULL, work, &workers[i])) fail("No thread");
    }
    while (!atomic_load(&stop)) {
        struct timespec nap = {0, 50 * 1000 * 1000};
        nanosleep(&nap, NULL);
        double at = now();
        uint64_t tried = 0, reached = UINT64_MAX;
        for (int i = 0; i < threads; i++) {
            tried += atomic_load(&workers[i].tried);
            uint64_t next = atomic_load(&workers[i].next) - (uint64_t)i;
            if (next < reached) reached = next;
        }
        if (is_bench && at - started >= (double)from) {
            atomic_store(&stop, 1);
            // A wanted form that nothing fits keeps the threads trying for the whole time.
            printf("rate %.0f\n", (double)tried / (at - started));
        } else if (!is_bench && at - reported >= 30) {
            reported = at;
            fprintf(stderr, "tried %" PRIu64 " rate %.0f reached %" PRIu64 "\n", tried, (double)tried / (at - started), reached);
        }
    }
    for (int i = 0; i < threads; i++) pthread_join(workers[i].thread, NULL);
    return 0;
}
