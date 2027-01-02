// Searches for an issuer account of XFN on the XRP Ledger whose address has a chosen beginning and end.
//
//   cc -O3 -pthread -o vanity deploy/vanity.c
//   vanity search <prefix or -> <suffix or -> <threads> <file for the seed>
//   vanity search-any-case <prefix or -> <suffix or -> <threads> <file for the seed>
//   vanity bench <seconds> <threads>
//   vanity test
//
// On the XRP Ledger an issued token is its currency code and the address of its issuer, so the issuer's address is
// what people see and compare. An address follows from the account's key and from nothing else. So the only way to
// choose how it looks is to make keys until one gives the pattern. Each try is a fresh 16-byte seed, the Ed25519
// key the ledger derives from it, and the hashes that give the address.
//
// An address is written in base 58 with the ledger's own alphabet: no 0, O, I or l. It always begins with r, so a
// prefix has to begin with r too. The character after r is nearly always one of pshnaf39wBUDNEGHJKLM4P; another one
// there is about 60 times rarer. Every further character of a pattern makes the search 58 times longer;
// search-any-case takes a letter in either case, which about halves that for each letter.
//
//   search   looks until an address fits, writes the account's seed to the file, which must not exist and which only
//            its owner can read, and prints the address. The seed is never printed. On standard error, every half
//            minute, how far it is. `node deploy/wallet.mjs --issuer-from <file>` then makes deploy/.env with it
//            A search can be stopped (Ctrl-C or kill) and started again with the same arguments. It keeps its count
//            in <file>.progress, every half minute and when it stops, and goes on counting from there: tries so far
//            over all runs, the time they took, and the chance that a search this long would have found one by now.
//            It holds no secret. Every try is a fresh random key, so there is no place in a list to return to and
//            no try is ever repeated or owed: what a restart carries over is the count, not a head start
//   bench    tries for <seconds> and prints `rate <tries a second>`
//   test     checks the arithmetic, the hashes and two accounts against published values and against xrpl.js;
//            search does the same before it starts
//
// Everything is in this file and needs only a C compiler with 128-bit integers, which cc on 64-bit Linux and macOS
// has: SHA-256 and SHA-512 as in FIPS 180-4, RIPEMD-160, and Ed25519 key derivation as in RFC 8032. The seeds of a
// thread come from SHA-256 of 32 bytes from the operating system's random source and a counter, so each is as
// unpredictable as those bytes. Whatever is found is also easy to check elsewhere: any wallet derives the same
// address from the seed.
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define MAX_THREADS 256

_Noreturn static void fail(const char *message) {
    fprintf(stderr, "%s\n", message);
    exit(1);
}

// ---------------------------------------------------------------- SHA-256 and SHA-512, as in FIPS 180-4

static const uint32_t K256[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be,
    0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa,
    0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85,
    0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
    0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f,
    0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

#define ROR32(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void sha256_block(uint32_t h[8], const uint8_t *p) {
    uint32_t w[64], s[8];
    for (int i = 0; i < 16; i++) w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
    for (int i = 16; i < 64; i++) {
        uint32_t a = ROR32(w[i - 15], 7) ^ ROR32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t b = ROR32(w[i - 2], 17) ^ ROR32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + a + w[i - 7] + b;
    }
    memcpy(s, h, sizeof s);
    for (int i = 0; i < 64; i++) {
        uint32_t t1 = s[7] + (ROR32(s[4], 6) ^ ROR32(s[4], 11) ^ ROR32(s[4], 25)) + ((s[4] & s[5]) ^ (~s[4] & s[6])) + K256[i] + w[i];
        uint32_t t2 = (ROR32(s[0], 2) ^ ROR32(s[0], 13) ^ ROR32(s[0], 22)) + ((s[0] & s[1]) ^ (s[0] & s[2]) ^ (s[1] & s[2]));
        s[7] = s[6], s[6] = s[5], s[5] = s[4], s[4] = s[3] + t1, s[3] = s[2], s[2] = s[1], s[1] = s[0], s[0] = t1 + t2;
    }
    for (int i = 0; i < 8; i++) h[i] += s[i];
}

/// SHA-256 of a message of at most 119 bytes, which is one or two blocks.
static void sha256(const uint8_t *message, size_t length, uint8_t out[32]) {
    uint32_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    uint8_t padded[128] = {0};
    size_t blocks = length < 56 ? 1 : 2;
    memcpy(padded, message, length);
    padded[length] = 0x80;
    uint64_t bits = (uint64_t)length * 8;
    for (int i = 0; i < 8; i++) padded[blocks * 64 - 1 - i] = (uint8_t)(bits >> (8 * i));
    for (size_t i = 0; i < blocks; i++) sha256_block(h, padded + 64 * i);
    for (int i = 0; i < 8; i++) out[4 * i] = (uint8_t)(h[i] >> 24), out[4 * i + 1] = (uint8_t)(h[i] >> 16), out[4 * i + 2] = (uint8_t)(h[i] >> 8), out[4 * i + 3] = (uint8_t)h[i];
}

static const uint64_t K512[80] = {
    0x428a2f98d728ae22ULL, 0x7137449123ef65cdULL, 0xb5c0fbcfec4d3b2fULL, 0xe9b5dba58189dbbcULL, 0x3956c25bf348b538ULL, 0x59f111f1b605d019ULL,
    0x923f82a4af194f9bULL, 0xab1c5ed5da6d8118ULL, 0xd807aa98a3030242ULL, 0x12835b0145706fbeULL, 0x243185be4ee4b28cULL, 0x550c7dc3d5ffb4e2ULL,
    0x72be5d74f27b896fULL, 0x80deb1fe3b1696b1ULL, 0x9bdc06a725c71235ULL, 0xc19bf174cf692694ULL, 0xe49b69c19ef14ad2ULL, 0xefbe4786384f25e3ULL,
    0x0fc19dc68b8cd5b5ULL, 0x240ca1cc77ac9c65ULL, 0x2de92c6f592b0275ULL, 0x4a7484aa6ea6e483ULL, 0x5cb0a9dcbd41fbd4ULL, 0x76f988da831153b5ULL,
    0x983e5152ee66dfabULL, 0xa831c66d2db43210ULL, 0xb00327c898fb213fULL, 0xbf597fc7beef0ee4ULL, 0xc6e00bf33da88fc2ULL, 0xd5a79147930aa725ULL,
    0x06ca6351e003826fULL, 0x142929670a0e6e70ULL, 0x27b70a8546d22ffcULL, 0x2e1b21385c26c926ULL, 0x4d2c6dfc5ac42aedULL, 0x53380d139d95b3dfULL,
    0x650a73548baf63deULL, 0x766a0abb3c77b2a8ULL, 0x81c2c92e47edaee6ULL, 0x92722c851482353bULL, 0xa2bfe8a14cf10364ULL, 0xa81a664bbc423001ULL,
    0xc24b8b70d0f89791ULL, 0xc76c51a30654be30ULL, 0xd192e819d6ef5218ULL, 0xd69906245565a910ULL, 0xf40e35855771202aULL, 0x106aa07032bbd1b8ULL,
    0x19a4c116b8d2d0c8ULL, 0x1e376c085141ab53ULL, 0x2748774cdf8eeb99ULL, 0x34b0bcb5e19b48a8ULL, 0x391c0cb3c5c95a63ULL, 0x4ed8aa4ae3418acbULL,
    0x5b9cca4f7763e373ULL, 0x682e6ff3d6b2b8a3ULL, 0x748f82ee5defb2fcULL, 0x78a5636f43172f60ULL, 0x84c87814a1f0ab72ULL, 0x8cc702081a6439ecULL,
    0x90befffa23631e28ULL, 0xa4506cebde82bde9ULL, 0xbef9a3f7b2c67915ULL, 0xc67178f2e372532bULL, 0xca273eceea26619cULL, 0xd186b8c721c0c207ULL,
    0xeada7dd6cde0eb1eULL, 0xf57d4f7fee6ed178ULL, 0x06f067aa72176fbaULL, 0x0a637dc5a2c898a6ULL, 0x113f9804bef90daeULL, 0x1b710b35131c471bULL,
    0x28db77f523047d84ULL, 0x32caab7b40c72493ULL, 0x3c9ebe0a15c9bebcULL, 0x431d67c49c100d4cULL, 0x4cc5d4becb3e42b6ULL, 0x597f299cfc657e2aULL,
    0x5fcb6fab3ad6faecULL, 0x6c44198c4a475817ULL,
};

#define ROR64(x, n) (((x) >> (n)) | ((x) << (64 - (n))))

/// SHA-512 of a message of at most 111 bytes, which is one block.
static void sha512(const uint8_t *message, size_t length, uint8_t out[64]) {
    uint64_t h[8] = {0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
                     0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL};
    uint8_t block[128] = {0};
    uint64_t w[80], s[8];
    memcpy(block, message, length);
    block[length] = 0x80;
    block[126] = (uint8_t)(length * 8 >> 8), block[127] = (uint8_t)(length * 8);
    for (int i = 0; i < 16; i++) {
        w[i] = 0;
        for (int j = 0; j < 8; j++) w[i] = w[i] << 8 | block[8 * i + j];
    }
    for (int i = 16; i < 80; i++) {
        uint64_t a = ROR64(w[i - 15], 1) ^ ROR64(w[i - 15], 8) ^ (w[i - 15] >> 7);
        uint64_t b = ROR64(w[i - 2], 19) ^ ROR64(w[i - 2], 61) ^ (w[i - 2] >> 6);
        w[i] = w[i - 16] + a + w[i - 7] + b;
    }
    memcpy(s, h, sizeof s);
    for (int i = 0; i < 80; i++) {
        uint64_t t1 = s[7] + (ROR64(s[4], 14) ^ ROR64(s[4], 18) ^ ROR64(s[4], 41)) + ((s[4] & s[5]) ^ (~s[4] & s[6])) + K512[i] + w[i];
        uint64_t t2 = (ROR64(s[0], 28) ^ ROR64(s[0], 34) ^ ROR64(s[0], 39)) + ((s[0] & s[1]) ^ (s[0] & s[2]) ^ (s[1] & s[2]));
        s[7] = s[6], s[6] = s[5], s[5] = s[4], s[4] = s[3] + t1, s[3] = s[2], s[2] = s[1], s[1] = s[0], s[0] = t1 + t2;
    }
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++) out[8 * i + j] = (uint8_t)((h[i] + s[i]) >> (56 - 8 * j));
}

// ---------------------------------------------------------------- numbers modulo 2^255 - 19, in five limbs of 51 bits

typedef uint64_t fe[5];
typedef unsigned __int128 u128;
#define MASK 0x7ffffffffffffULL

static uint64_t load64(const uint8_t *p) {
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = v << 8 | p[i];
    return v;
}

static void fe_frombytes(fe h, const uint8_t *s) {
    h[0] = load64(s) & MASK;
    h[1] = (load64(s + 6) >> 3) & MASK;
    h[2] = (load64(s + 12) >> 6) & MASK;
    h[3] = (load64(s + 19) >> 1) & MASK;
    h[4] = (load64(s + 24) >> 12) & MASK;
}

static void fe_carry(fe t) {
    t[1] += t[0] >> 51, t[0] &= MASK;
    t[2] += t[1] >> 51, t[1] &= MASK;
    t[3] += t[2] >> 51, t[2] &= MASK;
    t[4] += t[3] >> 51, t[3] &= MASK;
    t[0] += 19 * (t[4] >> 51), t[4] &= MASK;
}

/// The one representation below 2^255 - 19, as 32 bytes.
static void fe_tobytes(uint8_t *s, const fe h) {
    fe t;
    memcpy(t, h, sizeof t);
    fe_carry(t);
    fe_carry(t);
    // Adding 19 carries out of the top exactly when the number is at least 2^255 - 19.
    t[0] += 19;
    fe_carry(t);
    // Now it is offset by 19. Adding 2^255 - 19 takes the offset away and leaves 2^255 to drop.
    t[0] += MASK + 1 - 19;
    t[1] += MASK, t[2] += MASK, t[3] += MASK, t[4] += MASK;
    t[1] += t[0] >> 51, t[0] &= MASK;
    t[2] += t[1] >> 51, t[1] &= MASK;
    t[3] += t[2] >> 51, t[2] &= MASK;
    t[4] += t[3] >> 51, t[3] &= MASK;
    t[4] &= MASK;
    uint64_t words[4] = {t[0] | t[1] << 51, t[1] >> 13 | t[2] << 38, t[2] >> 26 | t[3] << 25, t[3] >> 39 | t[4] << 12};
    for (int i = 0; i < 32; i++) s[i] = (uint8_t)(words[i / 8] >> (8 * (i % 8)));
}

static void fe_add(fe h, const fe f, const fe g) {
    for (int i = 0; i < 5; i++) h[i] = f[i] + g[i];
}

/// f - g, kept positive by adding twice the modulus first.
static void fe_sub(fe h, const fe f, const fe g) {
    h[0] = f[0] + 0xfffffffffffdaULL - g[0];
    for (int i = 1; i < 5; i++) h[i] = f[i] + 0xffffffffffffeULL - g[i];
}

static void fe_mul(fe h, const fe f, const fe g) {
    u128 f0 = f[0], f1 = f[1], f2 = f[2], f3 = f[3], f4 = f[4];
    uint64_t g0 = g[0], g1 = g[1], g2 = g[2], g3 = g[3], g4 = g[4];
    uint64_t g1_19 = 19 * g1, g2_19 = 19 * g2, g3_19 = 19 * g3, g4_19 = 19 * g4;
    u128 r0 = f0 * g0 + f1 * g4_19 + f2 * g3_19 + f3 * g2_19 + f4 * g1_19;
    u128 r1 = f0 * g1 + f1 * g0 + f2 * g4_19 + f3 * g3_19 + f4 * g2_19;
    u128 r2 = f0 * g2 + f1 * g1 + f2 * g0 + f3 * g4_19 + f4 * g3_19;
    u128 r3 = f0 * g3 + f1 * g2 + f2 * g1 + f3 * g0 + f4 * g4_19;
    u128 r4 = f0 * g4 + f1 * g3 + f2 * g2 + f3 * g1 + f4 * g0;
    r1 += (uint64_t)(r0 >> 51), h[0] = (uint64_t)r0 & MASK;
    r2 += (uint64_t)(r1 >> 51), h[1] = (uint64_t)r1 & MASK;
    r3 += (uint64_t)(r2 >> 51), h[2] = (uint64_t)r2 & MASK;
    r4 += (uint64_t)(r3 >> 51), h[3] = (uint64_t)r3 & MASK;
    h[0] += 19 * (uint64_t)(r4 >> 51), h[4] = (uint64_t)r4 & MASK;
    h[1] += h[0] >> 51, h[0] &= MASK;
}

static void fe_sq(fe h, const fe f) {
    fe_mul(h, f, f);
}

static void fe_sqn(fe h, const fe f, int n) {
    fe_sq(h, f);
    for (int i = 1; i < n; i++) fe_sq(h, h);
}

/// 1/z, as z to the power 2^255 - 21.
static void fe_invert(fe out, const fe z) {
    fe t0, t1, t2, t3;
    fe_sq(t0, z);
    fe_sqn(t1, t0, 2);
    fe_mul(t1, z, t1);
    fe_mul(t0, t0, t1);
    fe_sq(t2, t0);
    fe_mul(t1, t1, t2);
    fe_sqn(t2, t1, 5);
    fe_mul(t1, t2, t1);
    fe_sqn(t2, t1, 10);
    fe_mul(t2, t2, t1);
    fe_sqn(t3, t2, 20);
    fe_mul(t2, t3, t2);
    fe_sqn(t2, t2, 10);
    fe_mul(t1, t2, t1);
    fe_sqn(t2, t1, 50);
    fe_mul(t2, t2, t1);
    fe_sqn(t3, t2, 100);
    fe_mul(t2, t3, t2);
    fe_sqn(t2, t2, 50);
    fe_mul(t1, t2, t1);
    fe_sqn(t1, t1, 5);
    fe_mul(out, t1, t0);
}

// ---------------------------------------------------------------- the curve of Ed25519, as in RFC 8032

/// A point as (X : Y : Z : T) with x = X/Z, y = Y/Z and x y = T/Z.
typedef struct {
    fe x, y, z, t;
} point;

/// A point of the table, ready to be added: y + x, y - x and 2 d x y.
typedef struct {
    fe yplusx, yminusx, xy2d;
} entry;

// The base point and the curve's d, as 32 bytes each, lowest first.
static const uint8_t BASE_X[32] = {0x1a, 0xd5, 0x25, 0x8f, 0x60, 0x2d, 0x56, 0xc9, 0xb2, 0xa7, 0x25, 0x95, 0x60, 0xc7, 0x2c, 0x69,
                                   0x5c, 0xdc, 0xd6, 0xfd, 0x31, 0xe2, 0xa4, 0xc0, 0xfe, 0x53, 0x6e, 0xcd, 0xd3, 0x36, 0x69, 0x21};
static const uint8_t BASE_Y[32] = {0x58, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66,
                                   0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66};
static const uint8_t CURVE_D[32] = {0xa3, 0x78, 0x59, 0x13, 0xca, 0x4d, 0xeb, 0x75, 0xab, 0xd8, 0x41, 0x41, 0x4d, 0x0a, 0x70, 0x00,
                                    0x98, 0xe8, 0x79, 0x77, 0x79, 0x40, 0xc7, 0x8c, 0x73, 0xfe, 0x6f, 0x2b, 0xee, 0x6c, 0x03, 0x52};

static fe D2;
// TABLE[i][j] is (j + 1) * 16^i times the base point: a secret number is 64 digits of four bits, so its multiple of
// the base point is a sum of at most 64 entries.
static entry TABLE[64][15];

static void point_double(point *r, const point *p) {
    fe a, b, c, e, f, g, h, s;
    fe_sq(a, p->x);
    fe_sq(b, p->y);
    fe_sq(c, p->z);
    fe_add(c, c, c);
    fe_add(h, a, b);
    fe_add(s, p->x, p->y);
    fe_sq(s, s);
    fe_sub(e, h, s);
    fe_sub(g, a, b);
    fe_add(f, c, g);
    fe_carry(f);
    fe_mul(r->x, e, f);
    fe_mul(r->y, g, h);
    fe_mul(r->t, e, h);
    fe_mul(r->z, f, g);
}

static void point_add(point *r, const point *p, const point *q) {
    fe a, b, c, d, e, f, g, h, s, u;
    fe_sub(s, p->y, p->x);
    fe_sub(u, q->y, q->x);
    fe_mul(a, s, u);
    fe_add(s, p->y, p->x);
    fe_add(u, q->y, q->x);
    fe_mul(b, s, u);
    fe_mul(c, p->t, q->t);
    fe_mul(c, c, D2);
    fe_mul(d, p->z, q->z);
    fe_add(d, d, d);
    fe_sub(e, b, a);
    fe_sub(f, d, c);
    fe_add(g, d, c);
    fe_add(h, b, a);
    fe_mul(r->x, e, f);
    fe_mul(r->y, g, h);
    fe_mul(r->t, e, h);
    fe_mul(r->z, f, g);
}

/// p + an entry of the table, whose Z is one.
static void point_add_entry(point *p, const entry *q) {
    fe a, b, c, d, e, f, g, h, s;
    fe_sub(s, p->y, p->x);
    fe_mul(a, s, q->yminusx);
    fe_add(s, p->y, p->x);
    fe_mul(b, s, q->yplusx);
    fe_mul(c, p->t, q->xy2d);
    fe_add(d, p->z, p->z);
    fe_sub(e, b, a);
    fe_sub(f, d, c);
    fe_add(g, d, c);
    fe_add(h, b, a);
    fe_mul(p->x, e, f);
    fe_mul(p->y, g, h);
    fe_mul(p->t, e, h);
    fe_mul(p->z, f, g);
}

static void build_table(void) {
    fe d;
    point power;
    fe_frombytes(d, CURVE_D);
    fe_add(D2, d, d);
    fe_carry(D2);
    fe_frombytes(power.x, BASE_X);
    fe_frombytes(power.y, BASE_Y);
    memset(power.z, 0, sizeof power.z);
    power.z[0] = 1;
    fe_mul(power.t, power.x, power.y);
    for (int i = 0; i < 64; i++) {
        point multiple = power;
        for (int j = 0; j < 15; j++) {
            fe inverse, x, y;
            fe_invert(inverse, multiple.z);
            fe_mul(x, multiple.x, inverse);
            fe_mul(y, multiple.y, inverse);
            fe_add(TABLE[i][j].yplusx, y, x);
            fe_carry(TABLE[i][j].yplusx);
            fe_sub(TABLE[i][j].yminusx, y, x);
            fe_carry(TABLE[i][j].yminusx);
            fe_mul(TABLE[i][j].xy2d, x, y);
            fe_mul(TABLE[i][j].xy2d, TABLE[i][j].xy2d, D2);
            point_add(&multiple, &multiple, &power);
        }
        for (int k = 0; k < 4; k++) point_double(&power, &power);
    }
}

/// The Ed25519 public key of a secret seed: SHA-512 of the seed gives the secret number, whose multiple of the base
/// point is the key. RFC 8032, section 5.1.5.
static void public_key(const uint8_t seed[32], uint8_t out[32]) {
    uint8_t hash[64], xs[32];
    sha512(seed, 32, hash);
    hash[0] &= 248;
    hash[31] &= 127;
    hash[31] |= 64;
    point p = {{0}, {1}, {1}, {0}};
    for (int i = 0; i < 64; i++) {
        int digit = (hash[i / 2] >> (4 * (i % 2))) & 15;
        if (digit) point_add_entry(&p, &TABLE[i][digit - 1]);
    }
    fe inverse, x, y;
    fe_invert(inverse, p.z);
    fe_mul(x, p.x, inverse);
    fe_mul(y, p.y, inverse);
    fe_tobytes(out, y);
    fe_tobytes(xs, x);
    out[31] |= (uint8_t)((xs[0] & 1) << 7);
}


// ---------------------------------------------------------------- RIPEMD-160

#define ROL32(x, n) (((x) << (n)) | ((x) >> (32 - (n))))

/// RIPEMD-160 of 32 bytes, which is one block.
static void ripemd160_of_hash(const uint8_t message[32], uint8_t out[20]) {
    static const uint8_t RL[80] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 7, 4, 13, 1, 10, 6, 15, 3, 12, 0, 9, 5, 2, 14, 11, 8,
                                   3, 10, 14, 4, 9, 15, 8, 1, 2, 7, 0, 6, 13, 11, 5, 12, 1, 9, 11, 10, 0, 8, 12, 4, 13, 3, 7, 15, 14, 5, 6, 2,
                                   4, 0, 5, 9, 7, 12, 2, 10, 14, 1, 3, 8, 11, 6, 15, 13};
    static const uint8_t RR[80] = {5, 14, 7, 0, 9, 2, 11, 4, 13, 6, 15, 8, 1, 10, 3, 12, 6, 11, 3, 7, 0, 13, 5, 10, 14, 15, 8, 12, 4, 9, 1, 2,
                                   15, 5, 1, 3, 7, 14, 6, 9, 11, 8, 12, 2, 10, 0, 4, 13, 8, 6, 4, 1, 3, 11, 15, 0, 5, 12, 2, 13, 9, 7, 10, 14,
                                   12, 15, 10, 4, 1, 5, 8, 7, 6, 2, 13, 14, 0, 3, 9, 11};
    static const uint8_t SL[80] = {11, 14, 15, 12, 5, 8, 7, 9, 11, 13, 14, 15, 6, 7, 9, 8, 7, 6, 8, 13, 11, 9, 7, 15, 7, 12, 15, 9, 11, 7, 13, 12,
                                   11, 13, 6, 7, 14, 9, 13, 15, 14, 8, 13, 6, 5, 12, 7, 5, 11, 12, 14, 15, 14, 15, 9, 8, 9, 14, 5, 6, 8, 6, 5, 12,
                                   9, 15, 5, 11, 6, 8, 13, 12, 5, 12, 13, 14, 11, 8, 5, 6};
    static const uint8_t SR[80] = {8, 9, 9, 11, 13, 15, 15, 5, 7, 7, 8, 11, 14, 14, 12, 6, 9, 13, 15, 7, 12, 8, 9, 11, 7, 7, 12, 7, 6, 15, 13, 11,
                                   9, 7, 15, 11, 8, 6, 6, 14, 12, 13, 5, 14, 13, 13, 7, 5, 15, 5, 8, 11, 14, 14, 6, 14, 6, 9, 12, 9, 12, 5, 15, 8,
                                   8, 5, 12, 9, 12, 5, 14, 6, 8, 13, 6, 5, 15, 13, 11, 11};
    static const uint32_t KL[5] = {0x00000000, 0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xa953fd4e};
    static const uint32_t KR[5] = {0x50a28be6, 0x5c4dd124, 0x6d703ef3, 0x7a6d76e9, 0x00000000};
    uint32_t h[5] = {0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0}, x[16] = {0};
    for (int i = 0; i < 32; i++) x[i / 4] |= (uint32_t)message[i] << (8 * (i % 4));
    x[8] = 0x80;
    x[14] = 256; // bits
    uint32_t al = h[0], bl = h[1], cl = h[2], dl = h[3], el = h[4], ar = al, br = bl, cr = cl, dr = dl, er = el, t;
    for (int i = 0; i < 80; i++) {
        int round = i / 16;
        uint32_t fl = round == 0 ? bl ^ cl ^ dl : round == 1 ? (bl & cl) | (~bl & dl) : round == 2 ? (bl | ~cl) ^ dl : round == 3 ? (bl & dl) | (cl & ~dl) : bl ^ (cl | ~dl);
        uint32_t fr = round == 0 ? br ^ (cr | ~dr) : round == 1 ? (br & dr) | (cr & ~dr) : round == 2 ? (br | ~cr) ^ dr : round == 3 ? (br & cr) | (~br & dr) : br ^ cr ^ dr;
        t = ROL32(al + fl + x[RL[i]] + KL[round], SL[i]) + el;
        al = el, el = dl, dl = ROL32(cl, 10), cl = bl, bl = t;
        t = ROL32(ar + fr + x[RR[i]] + KR[round], SR[i]) + er;
        ar = er, er = dr, dr = ROL32(cr, 10), cr = br, br = t;
    }
    t = h[1] + cl + dr, h[1] = h[2] + dl + er, h[2] = h[3] + el + ar, h[3] = h[4] + al + br, h[4] = h[0] + bl + cr, h[0] = t;
    for (int i = 0; i < 20; i++) out[i] = (uint8_t)(h[i / 4] >> (8 * (i % 4)));
}

// ---------------------------------------------------------------- the XRP Ledger: keys and addresses

static const char ALPHABET[] = "rpshnaf39wBUDNEGHJKLM4PQRST7VWXYZ2bcdeCg65jkm8oFqi1tuvAxyz";

/// `length` bytes, at most 32, and the four bytes that close them, in the ledger's base 58. Returns the length.
static size_t base58check(const uint8_t *payload, size_t length, char out[64]) {
    uint8_t raw[36], once[32], twice[32];
    memcpy(raw, payload, length);
    sha256(raw, length, once);
    sha256(once, 32, twice);
    memcpy(raw + length, twice, 4);
    length += 4;
    char reversed[64];
    size_t digits = 0, zeros = 0;
    while (zeros < length && raw[zeros] == 0) zeros++;
    for (size_t start = zeros; start < length;) {
        unsigned remainder = 0;
        for (size_t i = start; i < length; i++) {
            unsigned value = remainder * 256 + raw[i];
            raw[i] = (uint8_t)(value / 58);
            remainder = value % 58;
        }
        reversed[digits++] = ALPHABET[remainder];
        while (start < length && raw[start] == 0) start++;
    }
    size_t n = 0;
    for (size_t i = 0; i < zeros; i++) out[n++] = ALPHABET[0];
    while (digits) out[n++] = reversed[--digits];
    out[n] = 0;
    return n;
}

/// The address of the Ed25519 account that the ledger derives from a 16-byte seed: the key's secret is the first
/// half of SHA-512 of the seed, and the account is RIPEMD-160 of SHA-256 of 0xED and the public key.
static size_t address_of(const uint8_t seed[16], char out[64]) {
    uint8_t half[64], key[33], hash[32], account[21];
    sha512(seed, 16, half);
    key[0] = 0xED;
    public_key(half, key + 1);
    sha256(key, 33, hash);
    account[0] = 0; // an account's address
    ripemd160_of_hash(hash, account + 1);
    return base58check(account, 21, out);
}

/// The seed as wallets import it: it begins with sEd.
static void family_seed(const uint8_t seed[16], char out[64]) {
    uint8_t raw[19] = {0x01, 0xE1, 0x4B};
    memcpy(raw + 3, seed, 16);
    base58check(raw, 19, out);
}

// ---------------------------------------------------------------- the search

static char prefix[64], suffix[64];
static size_t prefix_length, suffix_length;
static int any_case;
static atomic_int stop;
static pthread_mutex_t found_lock = PTHREAD_MUTEX_INITIALIZER;
static int found;
static uint8_t found_seed[16];

typedef struct {
    pthread_t thread;
    _Atomic uint64_t tried;
} worker;
static worker workers[MAX_THREADS];

static char fold(char c) { return c >= 'A' && c <= 'Z' ? (char)(c + 32) : c; }
static int alike(char a, char b) { return a == b || (any_case && fold(a) == fold(b)); }

/// Whether an address has the wanted beginning and end.
static int fits(const char *address, size_t length) {
    if (length < prefix_length + suffix_length) return 0;
    for (size_t i = 0; i < suffix_length; i++)
        if (!alike(address[length - suffix_length + i], suffix[i])) return 0;
    for (size_t i = 0; i < prefix_length; i++)
        if (!alike(address[i], prefix[i])) return 0;
    return 1;
}

static void *work(void *argument) {
    worker *w = argument;
    // 32 bytes from the operating system, then a counter: each seed is the first half of the SHA-256 of both.
    uint8_t secret[40], hash[32];
    char address[64];
    FILE *random = fopen("/dev/urandom", "rb");
    if (!random || fread(secret, 1, 32, random) != 32) fail("The operating system gave no random bytes");
    fclose(random);
    for (uint64_t counter = 0; !atomic_load_explicit(&stop, memory_order_relaxed);) {
        for (int i = 0; i < 256; i++, counter++) {
            memcpy(secret + 32, &counter, 8);
            sha256(secret, sizeof secret, hash);
            if (!fits(address, address_of(hash, address))) continue;
            pthread_mutex_lock(&found_lock);
            if (!found) {
                found = 1;
                memcpy(found_seed, hash, 16);
            }
            pthread_mutex_unlock(&found_lock);
            atomic_store(&stop, 1);
            break;
        }
        atomic_fetch_add_explicit(&w->tried, 256, memory_order_relaxed);
    }
    return NULL;
}

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static void read_hex(const char *text, uint8_t *out, size_t length) {
    for (size_t i = 0; i < length; i++) {
        unsigned byte = 0;
        sscanf(text + 2 * i, "%2x", &byte);
        out[i] = (uint8_t)byte;
    }
}

/// Published values that every part of this file has to reproduce. Returns how many it does not.
static int self_test(void) {
    int failures = 0;
    uint8_t seed[32], wanted[32], key[32], hash[32], short_hash[20];
    char text[64];
    // RFC 8032, section 7.1, tests 1 and 2: a secret seed and its public key.
    const char *vectors[2][2] = {
        {"9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60", "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"},
        {"4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb", "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"},
    };
    for (int i = 0; i < 2; i++) {
        read_hex(vectors[i][0], seed, 32);
        read_hex(vectors[i][1], wanted, 32);
        public_key(seed, key);
        if (memcmp(key, wanted, 32)) failures++, fprintf(stderr, "FAIL the public key of RFC 8032 test %d\n", i + 1);
    }
    // FIPS 180-4: SHA-256 of "abc", and of a message of two blocks.
    sha256((const uint8_t *)"abc", 3, hash);
    read_hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", wanted, 32);
    if (memcmp(hash, wanted, 32)) failures++, fprintf(stderr, "FAIL SHA-256 of one block\n");
    sha256((const uint8_t *)"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", 56, hash);
    read_hex("248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", wanted, 32);
    if (memcmp(hash, wanted, 32)) failures++, fprintf(stderr, "FAIL SHA-256 of two blocks\n");
    // RIPEMD-160 of the 32 bytes that are SHA-256 of "abc", as OpenSSL gives it.
    sha256((const uint8_t *)"abc", 3, hash);
    ripemd160_of_hash(hash, short_hash);
    read_hex("bb1be98c142444d7a56aa3981c3942a978e4dc33", wanted, 20);
    if (memcmp(short_hash, wanted, 20)) failures++, fprintf(stderr, "FAIL RIPEMD-160\n");
    // Two seeds with the family seed and the address that xrpl.js 6.0.0 gives for them.
    const char *accounts[2][3] = {
        {"000102030405060708090a0b0c0d0e0f", "sEdSJHdnVumf99WfaHTnU8DaQkx5Q4n", "rGMTQpyhaDwWTqmw4dcYHj5NPJhtWNhtRW"},
        {"ffffffffffffffffffffffffffffffff", "sEdV19BLfeQeKdEXyYA4NhjPJe6XBfG", "r3ofWfcM2UoBw6fnP7BFbsY5XneivkGyrY"},
    };
    for (int i = 0; i < 2; i++) {
        read_hex(accounts[i][0], seed, 16);
        family_seed(seed, text);
        if (strcmp(text, accounts[i][1])) failures++, fprintf(stderr, "FAIL the family seed of account %d\n", i + 1);
        address_of(seed, text);
        if (strcmp(text, accounts[i][2])) failures++, fprintf(stderr, "FAIL the address of account %d\n", i + 1);
    }
    return failures;
}

static void read_pattern(const char *text, char *into, size_t *length) {
    *length = strcmp(text, "-") == 0 ? 0 : strlen(text);
    if (*length > 30) fail("A pattern is at most 30 characters");
    memcpy(into, text, *length);
    into[*length] = 0;
    for (size_t i = 0; i < *length; i++) {
        int known = 0;
        for (const char *c = ALPHABET; *c; c++) known |= alike(*c, into[i]);
        if (!known) fail("A pattern has only the characters of an address: no 0, O, I or l");
    }
}

/// How many tries one fit takes on average: 58 for every character, less for a letter that may be in either case.
///
/// The character after r is the exception. An address is a number below 2^192 written in base 58, and 2^192 is
/// 23.3 times 58^32. So that character is nearly always one of the 22 that follow r in the alphabet,
/// "pshnaf39wBUDNEGHJKLM4P", each about once in 23 addresses. Any other one appears only in the few addresses that
/// are a character shorter, about once in 1,350.
static double odds(const char *pattern, size_t length, size_t from, int is_prefix) {
    const double top = 23.338, shorter = 1 / top / 58;
    double tries = 1;
    for (size_t i = from; i < length; i++) {
        double chance = 0;
        for (int c = 0; c < 58; c++) {
            if (!alike(ALPHABET[c], pattern[i])) continue;
            if (is_prefix && i == 1) chance += c >= 1 && c <= 22 ? 1 / top + shorter : c == 23 ? (top - 23) / top + shorter : shorter;
            else chance += 1.0 / 58;
        }
        tries /= chance;
    }
    return tries;
}

static void interrupt(int signal_number) {
    (void)signal_number;
    atomic_store(&stop, 1);
}

/// Writes the count of a search next to its seed file: a new file that then takes the old one's place, so a stop in
/// the middle leaves the old count.
static void save_progress(const char *file, const char *mode, const char *first, const char *last, uint64_t tried, double seconds) {
    char fresh[1110];
    snprintf(fresh, sizeof fresh, "%s.new", file);
    FILE *to = fopen(fresh, "w");
    if (!to) return;
    fprintf(to, "%s %s %s %" PRIu64 " %.0f\n", mode, first, last, tried, seconds);
    if (fclose(to) == 0) rename(fresh, file);
}

/// The chance that a search has found an address after `ratio` times the average number of tries: 1 - e^-ratio.
static double chance_by_now(double ratio) {
    double y = ratio / 1024, e = 1 - y + y * y / 2 - y * y * y / 6;
    for (int i = 0; i < 10; i++) e *= e;
    return 1 - e;
}

static int thread_count(const char *text) {
    int threads = atoi(text);
    if (threads < 1 || threads > MAX_THREADS) fail("From 1 to 256 threads");
    return threads;
}

int main(int argc, char **argv) {
    const char *usage = "Usage: vanity search <prefix or -> <suffix or -> <threads> <file for the seed>\n"
                        "       vanity search-any-case <prefix or -> <suffix or -> <threads> <file for the seed>\n"
                        "       vanity bench <seconds> <threads>\n       vanity test";
    if (argc < 2) fail(usage);
    const char *mode = argv[1];
    build_table();
    int failures = self_test();
    if (strcmp(mode, "test") == 0) {
        if (argc != 2) fail(usage);
        printf(failures ? "%d check(s) failed\n" : "all checks passed\n", failures);
        return failures ? 1 : 0;
    }
    if (failures) fail("This build does not compute what the standards say. Nothing was searched.");

    int is_bench = strcmp(mode, "bench") == 0, threads;
    double seconds = 0;
    const char *out = NULL;
    if (is_bench) {
        if (argc != 4) fail(usage);
        seconds = atof(argv[2]);
        threads = thread_count(argv[3]);
        // A beginning that no address has keeps the threads trying for the whole time.
        read_pattern("p", prefix, &prefix_length);
    } else if (strcmp(mode, "search") == 0 || strcmp(mode, "search-any-case") == 0) {
        if (argc != 6) fail(usage);
        any_case = strcmp(mode, "search") != 0;
        read_pattern(argv[2], prefix, &prefix_length);
        read_pattern(argv[3], suffix, &suffix_length);
        threads = thread_count(argv[4]);
        out = argv[5];
        if (prefix_length && prefix[0] != 'r') fail("Every address begins with r, so a prefix has to as well");
        if (access(out, F_OK) == 0) fail("The file for the seed exists already. Nothing was changed.");
        fprintf(stderr, "Looking for %s...%s: about one try in %.3g fits.\n", prefix, suffix,
                odds(prefix, prefix_length, 1, 1) * odds(suffix, suffix_length, 0, 0));
    } else {
        fail(usage);
    }

    // What earlier runs of this same search counted.
    char progress[1100] = "", kind[32] = "", had_prefix[64] = "", had_suffix[64] = "";
    uint64_t earlier_tried = 0;
    double earlier_seconds = 0, expected = 1;
    if (!is_bench) {
        if (strlen(out) > 1000) fail("The file's name is too long");
        snprintf(progress, sizeof progress, "%s.progress", out);
        expected = odds(prefix, prefix_length, 1, 1) * odds(suffix, suffix_length, 0, 0);
        FILE *kept = fopen(progress, "r");
        if (kept) {
            int read = fscanf(kept, "%31s %63s %63s %" SCNu64 " %lf", kind, had_prefix, had_suffix, &earlier_tried, &earlier_seconds);
            fclose(kept);
            if (read != 5 || strcmp(kind, mode) || strcmp(had_prefix, argv[2]) || strcmp(had_suffix, argv[3])) {
                fail("The .progress file next to the seed file is of another search. Delete it, or name another file.");
            }
            fprintf(stderr, "Going on after %" PRIu64 " tries in %.0f minutes of earlier runs.\n", earlier_tried, earlier_seconds / 60);
        }
        signal(SIGINT, interrupt);
        signal(SIGTERM, interrupt);
    }

    double started = now(), reported = started;
    for (int i = 0; i < threads; i++)
        if (pthread_create(&workers[i].thread, NULL, work, &workers[i])) fail("No thread");
    uint64_t tried = 0;
    while (!atomic_load(&stop)) {
        struct timespec nap = {0, 50 * 1000 * 1000};
        nanosleep(&nap, NULL);
        double at = now();
        tried = 0;
        for (int i = 0; i < threads; i++) tried += atomic_load(&workers[i].tried);
        if (is_bench && at - started >= seconds) {
            atomic_store(&stop, 1);
            printf("rate %.0f\n", (double)tried / (at - started));
        } else if (!is_bench && at - reported >= 30) {
            reported = at;
            uint64_t all = earlier_tried + tried;
            save_progress(progress, mode, argv[2], argv[3], all, earlier_seconds + at - started);
            fprintf(stderr, "tried %" PRIu64 " rate %.0f minutes %.0f chance-by-now %.1f%%\n", all, (double)tried / (at - started),
                    (earlier_seconds + at - started) / 60, 100 * chance_by_now((double)all / expected));
        }
    }
    for (int i = 0; i < threads; i++) pthread_join(workers[i].thread, NULL);
    if (is_bench) return 0;
    tried = 0;
    for (int i = 0; i < threads; i++) tried += atomic_load(&workers[i].tried);
    double total_seconds = earlier_seconds + now() - started;
    if (!found) {
        save_progress(progress, mode, argv[2], argv[3], earlier_tried + tried, total_seconds);
        fprintf(stderr, "Stopped after %" PRIu64 " tries in %.0f minutes. The same command goes on from this count.\n", earlier_tried + tried, total_seconds / 60);
        return 2;
    }

    char address[64], secret[64];
    address_of(found_seed, address);
    family_seed(found_seed, secret);
    // Only its owner reads the file, and it is made new or not at all.
    int file = open(out, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (file < 0) fail("Could not write the file for the seed");
    dprintf(file, "# XFN on the XRP Ledger: an issuer found by deploy/vanity.c. Whoever has this seed can create XFN.\n# issuer address: %s\nXFN_ISSUER_SEED=%s\n", address, secret);
    close(file);
    memset(secret, 0, sizeof secret);
    unlink(progress);
    printf("Found after %" PRIu64 " tries in %.0f minutes.\nIssuer  %s\nIts seed is in %s, which only you can read.\n",
           earlier_tried + tried, total_seconds / 60, address, out);
    return 0;
}
