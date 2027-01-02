// Searches for an issuer account whose asset contract for XFN on Stellar has a chosen beginning and end.
//
//   cc -O3 -pthread -o vanity vanity.c
//   vanity search <prefix or -> <suffix or -> <threads> <file for the secret key> [network passphrase]
//   vanity bench <seconds> <threads>
//   vanity check <issuer G...> [network passphrase]
//   vanity test
//
// On Stellar the address of an asset's contract follows from the network, the asset's code and its issuer, and from
// nothing else. So the only way to choose how it looks is to make issuer keys until one gives the pattern. Each try
// is a fresh secret seed, its Ed25519 public key, and the SHA-256 that gives the contract's ID.
//
// An address is written in base 32: A-Z and 2-7. A contract's begins with C and then one of A-D. Every further
// character of a pattern makes the search 32 times longer.
//
//   search   looks until an issuer fits, writes its secret key to the file, which must not exist and which only its
//            owner can read, and prints the issuer and the asset contract. The secret key is never printed. On
//            standard error, every half minute, how far it is. `node deploy/wallet.mjs --issuer-from <file>` then
//            gives the key to the Stellar CLI
//   bench    tries for <seconds> and prints `rate <tries a second>`
//   check    prints the asset contract of an issuer, to compare with `stellar contract id asset --asset XFN:<issuer>`
//   test     checks the arithmetic and the hashes against published values; search does the same before it starts
//
// Everything is in this file and needs only a C compiler with 128-bit integers, which cc on 64-bit Linux and macOS
// has: SHA-256 and SHA-512 as in FIPS 180-4, and Ed25519 key derivation as in RFC 8032. The seeds of a thread are
// SHA-256 of 32 bytes from the operating system's random source and a counter, so each is as unpredictable as those
// bytes. Whatever is found is also easy to check elsewhere: the Stellar CLI derives the same address from the key.

#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define MAX_THREADS 256
#define PUBLIC_NETWORK "Public Global Stellar Network ; September 2015"
// The first byte of an address says what it is: an account (G), a contract (C) or a secret seed (S).
#define ACCOUNT (6 << 3)
#define CONTRACT (2 << 3)
#define SEED (18 << 3)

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

/// SHA-512 of 32 bytes, which is one block.
static void sha512_of_seed(const uint8_t seed[32], uint8_t out[64]) {
    uint64_t h[8] = {0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
                     0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL};
    uint8_t block[128] = {0};
    uint64_t w[80], s[8];
    memcpy(block, seed, 32);
    block[32] = 0x80;
    block[126] = 1; // 256 bits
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
    sha512_of_seed(seed, hash);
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

// ---------------------------------------------------------------- Stellar: the asset contract and addresses

static const char ALPHABET[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

/// The ID of the contract of the asset XFN of `issuer` on a network: SHA-256 of the XDR of a HashIDPreimage for a
/// contract ID that comes from an asset.
static void asset_contract(const uint8_t network[32], const uint8_t issuer[32], uint8_t out[32]) {
    uint8_t preimage[84] = {0};
    preimage[3] = 8; // ENVELOPE_TYPE_CONTRACT_ID
    memcpy(preimage + 4, network, 32);
    preimage[39] = 1; // CONTRACT_ID_PREIMAGE_FROM_ASSET
    preimage[43] = 1; // ASSET_TYPE_CREDIT_ALPHANUM4
    memcpy(preimage + 44, "XFN", 3);
    // PUBLIC_KEY_TYPE_ED25519 is zero.
    memcpy(preimage + 52, issuer, 32);
    sha256(preimage, sizeof preimage, out);
}

/// CRC-16/XMODEM, which closes every Stellar address.
static uint16_t crc16(const uint8_t *data, size_t length) {
    uint16_t crc = 0;
    for (size_t i = 0; i < length; i++) {
        crc ^= (uint16_t)(data[i] << 8);
        for (int bit = 0; bit < 8; bit++) crc = (uint16_t)(crc & 0x8000 ? (crc << 1) ^ 0x1021 : crc << 1);
    }
    return crc;
}

/// Character `i` of the 56 that 35 bytes make in base 32.
static char base32_at(const uint8_t raw[35], int i) {
    int bit = 5 * i;
    unsigned pair = (unsigned)raw[bit / 8] << 8 | (bit / 8 + 1 < 35 ? raw[bit / 8 + 1] : 0);
    return ALPHABET[(pair >> (11 - bit % 8)) & 31];
}

/// An address: the version byte, 32 bytes and the checksum, in base 32. 56 characters and a closing zero.
static void strkey(uint8_t version, const uint8_t payload[32], char out[57]) {
    uint8_t raw[35];
    raw[0] = version;
    memcpy(raw + 1, payload, 32);
    uint16_t crc = crc16(raw, 33);
    raw[33] = (uint8_t)crc, raw[34] = (uint8_t)(crc >> 8);
    for (int i = 0; i < 56; i++) out[i] = base32_at(raw, i);
    out[56] = 0;
}

/// Reads an address of the kind `version` into its 32 bytes. Refuses one that is mistyped.
static int decode(const char *address, uint8_t version, uint8_t payload[32]) {
    uint8_t raw[36] = {0};
    char again[57];
    if (strlen(address) != 56) return 0;
    for (int i = 0; i < 56; i++) {
        const char *found = strchr(ALPHABET, address[i]);
        if (!found || !address[i]) return 0;
        unsigned shifted = (unsigned)(found - ALPHABET) << (11 - (5 * i) % 8);
        raw[5 * i / 8] |= (uint8_t)(shifted >> 8);
        raw[5 * i / 8 + 1] |= (uint8_t)shifted;
    }
    memcpy(payload, raw + 1, 32);
    strkey(version, payload, again);
    return raw[0] == version && strcmp(again, address) == 0;
}

// ---------------------------------------------------------------- the search

static char prefix[57], suffix[57];
static size_t prefix_length, suffix_length;
static uint8_t network_id[32];
static atomic_int stop;
static pthread_mutex_t found_lock = PTHREAD_MUTEX_INITIALIZER;
static int found;
static uint8_t found_seed[32], found_issuer[32];

typedef struct {
    pthread_t thread;
    _Atomic uint64_t tried;
} worker;
static worker workers[MAX_THREADS];

/// Whether the asset contract with this ID has the wanted beginning and end.
static int fits(const uint8_t id[32]) {
    uint8_t raw[35];
    raw[0] = CONTRACT;
    memcpy(raw + 1, id, 32);
    // The first 52 characters do not depend on the checksum, so most tries end before it is computed.
    raw[33] = raw[34] = 0;
    for (size_t i = 0; i < prefix_length && i < 52; i++)
        if (base32_at(raw, (int)i) != prefix[i]) return 0;
    uint16_t crc = crc16(raw, 33);
    raw[33] = (uint8_t)crc, raw[34] = (uint8_t)(crc >> 8);
    for (size_t i = 52; i < prefix_length; i++)
        if (base32_at(raw, (int)i) != prefix[i]) return 0;
    for (size_t i = 0; i < suffix_length; i++)
        if (base32_at(raw, (int)(56 - suffix_length + i)) != suffix[i]) return 0;
    return 1;
}

static void *work(void *argument) {
    worker *w = argument;
    // 32 bytes from the operating system, then a counter: each seed is the SHA-256 of both.
    uint8_t secret[40], seed[32], issuer[32], id[32];
    FILE *random = fopen("/dev/urandom", "rb");
    if (!random || fread(secret, 1, 32, random) != 32) fail("The operating system gave no random bytes");
    fclose(random);
    for (uint64_t counter = 0; !atomic_load_explicit(&stop, memory_order_relaxed);) {
        for (int i = 0; i < 256; i++, counter++) {
            memcpy(secret + 32, &counter, 8);
            sha256(secret, sizeof secret, seed);
            public_key(seed, issuer);
            asset_contract(network_id, issuer, id);
            if (!fits(id)) continue;
            pthread_mutex_lock(&found_lock);
            if (!found) {
                found = 1;
                memcpy(found_seed, seed, 32);
                memcpy(found_issuer, issuer, 32);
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

static void read_hex(const char *text, uint8_t out[32]) {
    for (int i = 0; i < 32; i++) {
        unsigned byte = 0;
        sscanf(text + 2 * i, "%2x", &byte);
        out[i] = (uint8_t)byte;
    }
}

/// Published values that every part of this file has to reproduce. Returns how many it does not.
static int self_test(void) {
    int failures = 0;
    uint8_t seed[32], wanted[32], key[32], network[32], id[32];
    char address[57];
    // RFC 8032, section 7.1, tests 1 and 2: a secret seed and its public key.
    const char *vectors[2][2] = {
        {"9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60", "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"},
        {"4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb", "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"},
    };
    for (int i = 0; i < 2; i++) {
        read_hex(vectors[i][0], seed);
        read_hex(vectors[i][1], wanted);
        public_key(seed, key);
        if (memcmp(key, wanted, 32)) failures++, fprintf(stderr, "FAIL the public key of RFC 8032 test %d\n", i + 1);
    }
    // FIPS 180-4: SHA-256 of "abc", and of a message of two blocks.
    sha256((const uint8_t *)"abc", 3, id);
    read_hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", wanted);
    if (memcmp(id, wanted, 32)) failures++, fprintf(stderr, "FAIL SHA-256 of one block\n");
    sha256((const uint8_t *)"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", 56, id);
    read_hex("248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", wanted);
    if (memcmp(id, wanted, 32)) failures++, fprintf(stderr, "FAIL SHA-256 of two blocks\n");
    // What `stellar contract id asset --asset XFN:<issuer>` gives for one issuer, on the public and the test network.
    const char *issuer = "GCX375DTODEVQVJZT4WRGG622B5VZYSO33ZFLU2I35K7E4MBIYZEPYYB";
    const char *networks[2][2] = {
        {PUBLIC_NETWORK, "CAN2ADKKV7SUBX3VX3D6DWTHWXG5EXUC64MBMDTOCE64M746FXARCSYQ"},
        {"Test SDF Network ; September 2015", "CABZCUSKDTGZMYBL4GJHXVNWLMTZRQGME42SQKSOFX2O6ZZPLLGIUODY"},
    };
    if (!decode(issuer, ACCOUNT, key)) failures++, fprintf(stderr, "FAIL an address is not read back\n");
    for (int i = 0; i < 2; i++) {
        sha256((const uint8_t *)networks[i][0], strlen(networks[i][0]), network);
        asset_contract(network, key, id);
        strkey(CONTRACT, id, address);
        if (strcmp(address, networks[i][1])) failures++, fprintf(stderr, "FAIL the asset contract on network %d\n", i + 1);
    }
    // A mistyped address and an address of another kind are refused.
    if (decode("GCX375ETODEVQVJZT4WRGG622B5VZYSO33ZFLU2I35K7E4MBIYZEPYYB", ACCOUNT, key) || decode(issuer, CONTRACT, key)) {
        failures++, fprintf(stderr, "FAIL a wrong address is accepted\n");
    }
    return failures;
}

static void read_pattern(const char *text, char *into, size_t *length) {
    *length = strcmp(text, "-") == 0 ? 0 : strlen(text);
    if (*length > 56) fail("A pattern is at most 56 characters");
    memcpy(into, text, *length);
    for (size_t i = 0; i < *length; i++)
        if (!strchr(ALPHABET, into[i])) fail("A pattern has only the characters A-Z and 2-7");
}

static int thread_count(const char *text) {
    int threads = atoi(text);
    if (threads < 1 || threads > MAX_THREADS) fail("From 1 to 256 threads");
    return threads;
}

int main(int argc, char **argv) {
    const char *usage = "Usage: vanity search <prefix or -> <suffix or -> <threads> <file for the secret key> [network passphrase]\n"
                        "       vanity bench <seconds> <threads>\n       vanity check <issuer G...> [network passphrase]\n       vanity test";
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

    if (strcmp(mode, "check") == 0) {
        uint8_t issuer[32], id[32];
        char address[57];
        if (argc < 3 || argc > 4 || !decode(argv[2], ACCOUNT, issuer)) fail("check needs an account address (G...), typed exactly");
        const char *passphrase = argc == 4 ? argv[3] : PUBLIC_NETWORK;
        sha256((const uint8_t *)passphrase, strlen(passphrase), network_id);
        asset_contract(network_id, issuer, id);
        strkey(CONTRACT, id, address);
        printf("%s\n", address);
        return 0;
    }

    int is_bench = strcmp(mode, "bench") == 0, threads;
    double seconds = 0;
    const char *passphrase = PUBLIC_NETWORK, *out = NULL;
    if (is_bench) {
        if (argc != 4) fail(usage);
        seconds = atof(argv[2]);
        threads = thread_count(argv[3]);
        // A beginning that no contract has keeps the threads trying for the whole time.
        read_pattern("G", prefix, &prefix_length);
    } else if (strcmp(mode, "search") == 0) {
        if (argc < 6 || argc > 7) fail(usage);
        read_pattern(argv[2], prefix, &prefix_length);
        read_pattern(argv[3], suffix, &suffix_length);
        threads = thread_count(argv[4]);
        out = argv[5];
        if (argc == 7) passphrase = argv[6];
        if (prefix_length + suffix_length > 56) fail("The beginning and the end together are at most 56 characters");
        if (prefix_length && (prefix[0] != 'C' || (prefix_length > 1 && !strchr("ABCD", prefix[1])))) {
            fail("A contract's address begins with C and then one of A, B, C or D");
        }
        if (access(out, F_OK) == 0) fail("The file for the secret key exists already. Nothing was changed.");
        // C is fixed and the second character has four values of 32.
        int bits = 5 * (int)(prefix_length + suffix_length) - (prefix_length == 0 ? 0 : prefix_length == 1 ? 5 : 8);
        fprintf(stderr, "Looking for %s...%s: one try in %.0f fits.\n", prefix, suffix, (double)(1ULL << (bits > 62 ? 62 : bits)));
    } else {
        fail(usage);
    }
    sha256((const uint8_t *)passphrase, strlen(passphrase), network_id);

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
            fprintf(stderr, "tried %" PRIu64 " rate %.0f minutes %.0f\n", tried, (double)tried / (at - started), (at - started) / 60);
        }
    }
    for (int i = 0; i < threads; i++) pthread_join(workers[i].thread, NULL);
    if (is_bench) return 0;

    uint8_t id[32];
    char issuer[57], contract[57], secret[57];
    asset_contract(network_id, found_issuer, id);
    strkey(ACCOUNT, found_issuer, issuer);
    strkey(CONTRACT, id, contract);
    strkey(SEED, found_seed, secret);
    // Only its owner reads the file, and it is made new or not at all.
    int file = open(out, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (file < 0) fail("Could not write the file for the secret key");
    dprintf(file, "# XFN on Stellar: the issuer found for the asset contract %s.\n# Secret until the issuer is locked.\n\n# Address: %s\nXFN_ISSUER_KEY=%s\n",
            contract, issuer, secret);
    close(file);
    memset(secret, 0, sizeof secret);
    printf("Found after %.0f minutes.\nIssuer          %s\nAsset contract  %s\nThe issuer's secret key is in %s, which only you can read.\n",
           (now() - started) / 60, issuer, contract, out);
    return 0;
}
