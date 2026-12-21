// tm_mock.c - deterministic, zero-dependency mock data loader for the Task
// Manager replica. See tm_mock.h for the API and extra UI-state categories.
//
// Design notes:
//   * The JSON document (<= 4 MB) is parsed into an arena-allocated DOM. The
//     arena owns every string the typed row tables point at; freeing the arena
//     (tm_mock_free) releases the DOM and all strings at once.
//   * Typed row arrays, history buffers and icon pixels are plain heap arrays
//     owned by MockState and freed individually.
//   * Strings are validated/sanitised to UTF-8 at parse time (invalid raw
//     sequences reject the document, unpaired \uD800..\uDFFF escapes become
//     U+FFFD, \u0000 truncates the string), so every getter can truncate on a
//     code-point boundary without ever producing an embedded NUL.
//   * All numeric inputs are clamped before storage, so hostile JSON can
//     never drive an out-of-range row index, icon slot or heat bucket.
//
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#include "tm_mock.h"
#include "tm_abi.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

// ============================================================================
// Limits and numeric helpers
// ============================================================================
#define M_JSON_MAX_BYTES (4u * 1024u * 1024u)
#define M_MAX_DEPTH      64
#define M_ARENA_BLOCK    16384u
#define M_ICON_FILE_MAX  4096u
#define M_MAX_PID_OV     1024u
#define M_ACT_END_GROUP  72u
#define M_ACT_SWITCH_TO  73u
#define M_ACT_GOTO_SVC   99u

static int64_t m_clamp_i64(int64_t v, int64_t lo, int64_t hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static bool m_is_digit(unsigned char c) {
    return c >= '0' && c <= '9';
}

static int64_t m_d_to_i64(double d, int64_t def) {
    if (d != d) return def; // NaN
    if (d >= 9223372036854775808.0) return INT64_MAX;
    if (d < -9223372036854775808.0) return INT64_MIN;
    return (int64_t)d;
}

// ============================================================================
// Arena allocator (bump pointer over singly linked malloc blocks)
// ============================================================================
typedef struct MBlock {
    struct MBlock *next;
    size_t used;
    size_t cap;
    unsigned char *base; // 8-byte aligned payload start inside this block
} MBlock;

typedef struct {
    MBlock *head;
} Arena;

static void arena_free(Arena *a) {
    MBlock *b = a->head;
    while (b) {
        MBlock *nx = b->next;
        free(b);
        b = nx;
    }
    a->head = NULL;
}

static void *arena_alloc(Arena *a, size_t n) {
    if (n == 0) n = 1;
    const size_t align = 8u;
    if (n > ((size_t)-1) - align) return NULL;
    n = (n + (align - 1u)) & ~(align - 1u);
    MBlock *b = a->head;
    if (!b || b->cap - b->used < n) {
        size_t cap = M_ARENA_BLOCK;
        if (cap < n) cap = n;
        if (cap > ((size_t)-1) - sizeof(MBlock) - align) return NULL;
        MBlock *nb = (MBlock *)malloc(sizeof(MBlock) + cap + align);
        if (!nb) return NULL;
        nb->next = a->head;
        nb->used = 0;
        nb->cap = cap;
        nb->base = (unsigned char *)(((uintptr_t)(void *)(nb + 1) + (align - 1u)) & ~(uintptr_t)(align - 1u));
        a->head = nb;
        b = nb;
    }
    void *p = b->base + b->used;
    b->used += n;
    return p;
}

// ============================================================================
// UTF-8 and string helpers
// ============================================================================

// Length in bytes of the valid UTF-8 sequence starting at s[0], or 0 when the
// byte is not a valid lead/sequence byte (overlongs, surrogates and >U+10FFFF
// are rejected).
static size_t utf8_seq_len(const unsigned char *s, size_t avail) {
    if (avail == 0) return 0;
    unsigned char c = s[0];
    if (c < 0x80) return 1;
    if (c >= 0xC2 && c <= 0xDF) {
        if (avail < 2 || (s[1] & 0xC0) != 0x80) return 0;
        return 2;
    }
    if (c == 0xE0) {
        if (avail < 3 || s[1] < 0xA0 || s[1] > 0xBF || (s[2] & 0xC0) != 0x80) return 0;
        return 3;
    }
    if ((c >= 0xE1 && c <= 0xEC) || c == 0xEE || c == 0xEF) {
        if (avail < 3 || (s[1] & 0xC0) != 0x80 || (s[2] & 0xC0) != 0x80) return 0;
        return 3;
    }
    if (c == 0xED) {
        if (avail < 3 || s[1] < 0x80 || s[1] > 0x9F || (s[2] & 0xC0) != 0x80) return 0;
        return 3;
    }
    if (c == 0xF0) {
        if (avail < 4 || s[1] < 0x90 || s[1] > 0xBF || (s[2] & 0xC0) != 0x80 || (s[3] & 0xC0) != 0x80) return 0;
        return 4;
    }
    if (c >= 0xF1 && c <= 0xF3) {
        if (avail < 4 || (s[1] & 0xC0) != 0x80 || (s[2] & 0xC0) != 0x80 || (s[3] & 0xC0) != 0x80) return 0;
        return 4;
    }
    if (c == 0xF4) {
        if (avail < 4 || s[1] < 0x80 || s[1] > 0x8F || (s[2] & 0xC0) != 0x80 || (s[3] & 0xC0) != 0x80) return 0;
        return 4;
    }
    return 0;
}

static size_t utf8_encode(uint32_t cp, char *dst) {
    if (cp < 0x80u) {
        dst[0] = (char)cp;
        return 1;
    }
    if (cp < 0x800u) {
        dst[0] = (char)(0xC0u | (cp >> 6));
        dst[1] = (char)(0x80u | (cp & 0x3Fu));
        return 2;
    }
    if (cp < 0x10000u) {
        dst[0] = (char)(0xE0u | (cp >> 12));
        dst[1] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
        dst[2] = (char)(0x80u | (cp & 0x3Fu));
        return 3;
    }
    dst[0] = (char)(0xF0u | (cp >> 18));
    dst[1] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
    dst[2] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
    dst[3] = (char)(0x80u | (cp & 0x3Fu));
    return 4;
}

// Copy at most cap bytes of a validated NUL-terminated UTF-8 string, never
// splitting a multi-byte code point. No NUL terminator is written; the number
// of bytes written is returned. If n == cap cuts the string, s[n] is the first
// byte NOT copied: while it is a continuation byte the code point that starts
// before it is split, so back up until s[n] is a lead/ASCII byte again.
static uint64_t copy_utf8_n(const char *s, uint8_t *out, uint64_t cap) {
    if (!s || !out || cap == 0) return 0;
    size_t len = strlen(s);
    size_t n = len;
    if ((uint64_t)n > cap) {
        n = (size_t)cap;
        while (n > 0 && (((unsigned char)s[n] & 0xC0u) == 0x80u)) n--;
    }
    if (n) memcpy(out, s, n);
    return (uint64_t)n;
}

// UTF-8-safe, NUL-terminated copy from a length-delimited byte span. Stops at
// the first NUL, drops invalid bytes and never writes a partial code point.
// cap includes the terminating NUL. Returns bytes written (excluding NUL).
static size_t copy_utf8_into(char *dst, size_t cap, const uint8_t *src, size_t len) {
    if (!dst || cap == 0) return 0;
    dst[0] = 0;
    if (!src || len == 0) return 0;
    size_t maxn = cap - 1u;
    if (len > maxn + 1u && maxn < len) len = maxn + 1u;
    size_t i = 0, w = 0;
    while (i < len && src[i] != 0) {
        size_t sl = utf8_seq_len(src + i, len - i);
        if (sl == 0) {
            i++;
            continue;
        }
        if (w + sl > maxn) break;
        memcpy(dst + w, src + i, sl);
        w += sl;
        i += sl;
    }
    dst[w] = 0;
    return w;
}

static int str_icmp(const char *a, const char *b) {
    if (a == b) return 0;
    if (!a) return -1;
    if (!b) return 1;
    const unsigned char *p = (const unsigned char *)a;
    const unsigned char *q = (const unsigned char *)b;
    while (*p && *q) {
        unsigned char cp = *p, cq = *q;
        if (cp >= 'A' && cp <= 'Z') cp = (unsigned char)(cp + 32);
        if (cq >= 'A' && cq <= 'Z') cq = (unsigned char)(cq + 32);
        if (cp != cq) return cp < cq ? -1 : 1;
        p++;
        q++;
    }
    return *p ? 1 : (*q ? -1 : 0);
}

static bool str_icontains(const char *hay, const char *needle) {
    if (!hay || !needle) return false;
    if (!needle[0]) return true;
    for (const unsigned char *h = (const unsigned char *)hay; *h; h++) {
        const unsigned char *p = h;
        const unsigned char *q = (const unsigned char *)needle;
        while (*p && *q) {
            unsigned char cp = *p, cq = *q;
            if (cp >= 'A' && cp <= 'Z') cp = (unsigned char)(cp + 32);
            if (cq >= 'A' && cq <= 'Z') cq = (unsigned char)(cq + 32);
            if (cp != cq) break;
            p++;
            q++;
        }
        if (!*q) return true;
    }
    return false;
}

// Leading decimal number in a formatted cell ("5.5%", "1,449.8 MB", "0 MB/s").
// Commas between digits are ignored. Returns 0 when no digits are present.
static double lead_num(const char *s) {
    if (!s) return 0.0;
    const unsigned char *p = (const unsigned char *)s;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    bool neg = false;
    if (*p == '+') p++;
    else if (*p == '-') { neg = true; p++; }
    double v = 0.0;
    int digits = 0, exp10 = 0;
    bool dot = false;
    while (*p) {
        unsigned char c = *p;
        if (c >= '0' && c <= '9') {
            if (digits < 19) {
                v = v * 10.0 + (double)(c - '0');
                digits++;
                if (dot) exp10--;
            }
            p++;
        } else if (c == '.' && !dot) {
            dot = true;
            p++;
        } else if (c == ',' && digits > 0 && m_is_digit(p[1])) {
            p++;
        } else {
            break;
        }
    }
    if (digits == 0) return 0.0;
    while (exp10 < 0) {
        v /= 10.0;
        exp10++;
    }
    return neg ? -v : v;
}

static bool lead_int_opt(const char *s, int64_t *out) {
    if (!s || !out) return false;
    const unsigned char *p = (const unsigned char *)s;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    bool neg = false;
    if (*p == '+') p++;
    else if (*p == '-') { neg = true; p++; }
    if (!m_is_digit(*p)) return false;
    uint64_t v = 0;
    int n = 0;
    while (m_is_digit(*p)) {
        if (n < 18) {
            v = v * 10u + (uint64_t)(*p - '0');
            n++;
        }
        p++;
    }
    int64_t sv = (int64_t)v;
    *out = neg ? -sv : sv;
    return true;
}

// Format an integer into arena memory (locale independent).
static const char *fmt_i64_arena(Arena *a, int64_t v) {
    char tmp[32];
    int n = 0;
    uint64_t u;
    bool neg = v < 0;
    if (neg) u = (uint64_t)(-(v + 1)) + 1u;
    else u = (uint64_t)v;
    do {
        tmp[n++] = (char)('0' + (int)(u % 10u));
        u /= 10u;
    } while (u && n < 31);
    char *out = (char *)arena_alloc(a, (size_t)n + 2u);
    if (!out) return NULL;
    int w = 0;
    if (neg) out[w++] = '-';
    while (n > 0) out[w++] = tmp[--n];
    out[w] = 0;
    return out;
}

// ============================================================================
// Minimal strict JSON parser (RFC 8259 subset + UTF-16 surrogate pairs)
// ============================================================================
typedef enum { J_NULL = 0, J_BOOL, J_NUM, J_STR, J_ARR, J_OBJ } JType;

typedef struct JVal JVal;
struct JVal {
    JType type;
    union {
        int b;
        double num;
        struct {
            char *s;
            uint32_t len;
        } str;
        struct {
            JVal **items;
            uint32_t n;
        } arr;
        struct {
            char **keys;
            JVal **vals;
            uint32_t n;
        } obj;
    } u;
};

typedef struct {
    const unsigned char *src;
    size_t len;
    size_t pos;
    int depth;
    Arena arena;
} JParser;

static void jskip(JParser *p) {
    while (p->pos < p->len) {
        unsigned char c = p->src[p->pos];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') p->pos++;
        else break;
    }
}

static JVal *jnew(JParser *p, JType t) {
    JVal *v = (JVal *)arena_alloc(&p->arena, sizeof(JVal));
    if (!v) return NULL;
    memset(v, 0, sizeof *v);
    v->type = t;
    return v;
}

static int hex_val(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static bool hex4(const unsigned char *s, size_t avail, uint32_t *out) {
    if (avail < 4) return false;
    int a = hex_val(s[0]), b = hex_val(s[1]), c = hex_val(s[2]), d = hex_val(s[3]);
    if (a < 0 || b < 0 || c < 0 || d < 0) return false;
    *out = ((uint32_t)a << 12) | ((uint32_t)b << 8) | ((uint32_t)c << 4) | (uint32_t)d;
    return true;
}

// Parses a JSON string at p->pos ('"'). The decoded string is stored in the
// arena, NUL-terminated, valid UTF-8, and truncated at the first U+0000.
static bool parse_string_raw(JParser *p, char **out_s, uint32_t *out_len) {
    const unsigned char *src = p->src;
    size_t len = p->len;
    size_t i = p->pos;
    if (i >= len || src[i] != '"') return false;
    i++;
    size_t start = i;
    size_t end = (size_t)-1;
    while (i < len) {
        unsigned char c = src[i];
        if (c == '"') {
            end = i;
            break;
        }
        if (c == '\\') {
            i++;
            if (i >= len) return false;
            unsigned char e = src[i];
            if (e == 'u') {
                uint32_t dummy = 0;
                if (!hex4(src + i + 1, len - (i + 1), &dummy)) return false;
                i += 5;
            } else if (e == '"' || e == '\\' || e == '/' || e == 'b' || e == 'f' || e == 'n' || e == 'r' || e == 't') {
                i++;
            } else {
                return false;
            }
        } else if (c < 0x20) {
            return false; // unescaped control character
        } else {
            i++;
        }
    }
    if (end == (size_t)-1) return false;
    size_t raw = end - start;
    if (raw > 0x7FFFFFFEu) return false;
    char *buf = (char *)arena_alloc(&p->arena, raw + 1u);
    if (!buf) return false;
    size_t w = 0;
    bool stopped = false;
    i = start;
    while (i < end) {
        unsigned char c = src[i];
        if (c != '\\') {
            if (c < 0x80) {
                if (!stopped) buf[w++] = (char)c;
                i++;
            } else {
                size_t sl = utf8_seq_len(src + i, end - i);
                if (sl == 0) return false; // invalid raw UTF-8 rejects the document
                if (!stopped) {
                    memcpy(buf + w, src + i, sl);
                    w += sl;
                }
                i += sl;
            }
        } else {
            i++;
            unsigned char e = src[i];
            if (e == 'u') {
                uint32_t u = 0;
                (void)hex4(src + i + 1, end - (i + 1), &u);
                i += 5;
                uint32_t cp;
                if (u >= 0xD800u && u <= 0xDBFFu) {
                    uint32_t lo = 0;
                    if (i + 6u <= end && src[i] == '\\' && src[i + 1] == 'u' &&
                        hex4(src + i + 2, end - (i + 2), &lo) && lo >= 0xDC00u && lo <= 0xDFFFu) {
                        cp = 0x10000u + ((u - 0xD800u) << 10) + (lo - 0xDC00u);
                        i += 6;
                    } else {
                        cp = 0xFFFDu;
                    }
                } else if (u >= 0xDC00u && u <= 0xDFFFu) {
                    cp = 0xFFFDu;
                } else {
                    cp = u;
                }
                if (cp == 0u) stopped = true; // truncate at embedded NUL
                else if (!stopped) w += utf8_encode(cp, buf + w);
            } else {
                char ch;
                if (e == '"') ch = '"';
                else if (e == '\\') ch = '\\';
                else if (e == '/') ch = '/';
                else if (e == 'b') ch = '\b';
                else if (e == 'f') ch = '\f';
                else if (e == 'n') ch = '\n';
                else if (e == 'r') ch = '\r';
                else ch = '\t';
                i++;
                if (!stopped) buf[w++] = ch;
            }
        }
    }
    buf[w] = 0;
    p->pos = end + 1;
    *out_s = buf;
    *out_len = (uint32_t)w;
    return true;
}

static double scale_pow10(double v, int e) {
    static const double p10[23] = {
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
        1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
    };
    if (v == 0.0) return v;
    if (e > 400) return INFINITY;
    if (e < -400) return 0.0;
    while (e > 0) {
        int st = e > 22 ? 22 : e;
        v *= p10[st];
        e -= st;
        if (!isfinite(v)) return INFINITY;
    }
    while (e < 0) {
        int st = -e > 22 ? 22 : -e;
        v /= p10[st];
        e += st;
        if (v == 0.0) return 0.0;
    }
    return v;
}

static bool parse_number(JParser *p, double *out) {
    const unsigned char *s = p->src;
    size_t len = p->len;
    size_t i = p->pos;
    size_t start = i;
    if (i < len && s[i] == '-') i++;
    if (i >= len) return false;
    if (s[i] == '0') {
        i++;
    } else if (s[i] >= '1' && s[i] <= '9') {
        while (i < len && m_is_digit(s[i])) i++;
    } else {
        return false;
    }
    if (i < len && s[i] == '.') {
        i++;
        if (i >= len || !m_is_digit(s[i])) return false;
        while (i < len && m_is_digit(s[i])) i++;
    }
    if (i < len && (s[i] == 'e' || s[i] == 'E')) {
        i++;
        if (i < len && (s[i] == '+' || s[i] == '-')) i++;
        if (i >= len || !m_is_digit(s[i])) return false;
        while (i < len && m_is_digit(s[i])) i++;
    }
    size_t k = start;
    bool neg = false;
    if (s[k] == '-') {
        neg = true;
        k++;
    }
    double v = 0.0;
    int sig = 0, exp10 = 0;
    bool dot = false;
    while (k < i) {
        unsigned char c = s[k];
        if (c == '.') {
            dot = true;
            k++;
            continue;
        }
        if (c == 'e' || c == 'E') break;
        if (c >= '0' && c <= '9') {
            if (sig < 19) {
                v = v * 10.0 + (double)(c - '0');
                sig++;
                if (dot) exp10--;
            } else if (!dot) {
                if (exp10 < 100000) exp10++;
            }
        }
        k++;
    }
    if (k < i) { // exponent part
        k++;
        bool eneg = false;
        if (k < i && (s[k] == '+' || s[k] == '-')) {
            eneg = (s[k] == '-');
            k++;
        }
        int ev = 0;
        while (k < i) {
            if (ev < 100000) ev = ev * 10 + (int)(s[k] - '0');
            k++;
        }
        exp10 += eneg ? -ev : ev;
    }
    v = scale_pow10(v, exp10);
    *out = neg ? -v : v;
    p->pos = i;
    return true;
}

static JVal *parse_value(JParser *p);

static JVal *parse_object(JParser *p) {
    p->pos++; // '{'
    if (p->depth >= M_MAX_DEPTH) return NULL;
    p->depth++;
    JVal *v = NULL;
    char **keys = NULL;
    JVal **vals = NULL;
    size_t n = 0, cap = 0;
    jskip(p);
    if (p->pos < p->len && p->src[p->pos] == '}') {
        p->pos++;
        v = jnew(p, J_OBJ);
        p->depth--;
        return v;
    }
    for (;;) {
        jskip(p);
        if (p->pos >= p->len || p->src[p->pos] != '"') goto fail;
        char *key = NULL;
        uint32_t klen = 0;
        if (!parse_string_raw(p, &key, &klen)) goto fail;
        jskip(p);
        if (p->pos >= p->len || p->src[p->pos] != ':') goto fail;
        p->pos++;
        JVal *val = parse_value(p);
        if (!val) goto fail;
        if (n == cap) {
            size_t ncap = cap ? cap * 2u : 8u;
            if (ncap > 0x0FFFFFFFu || ncap > ((size_t)-1) / sizeof(void *)) goto fail;
            char **nk = (char **)realloc(keys, ncap * sizeof(char *));
            if (!nk) goto fail;
            keys = nk;
            JVal **nv = (JVal **)realloc(vals, ncap * sizeof(JVal *));
            if (!nv) goto fail;
            vals = nv;
            cap = ncap;
        }
        keys[n] = key;
        vals[n] = val;
        n++;
        jskip(p);
        if (p->pos < p->len && p->src[p->pos] == ',') {
            p->pos++;
            continue;
        }
        if (p->pos < p->len && p->src[p->pos] == '}') {
            p->pos++;
            break;
        }
        goto fail;
    }
    v = jnew(p, J_OBJ);
    if (v) {
        char **fk = (char **)arena_alloc(&p->arena, n * sizeof(char *));
        JVal **fv = (JVal **)arena_alloc(&p->arena, n * sizeof(JVal *));
        if (!fk || !fv) {
            v = NULL;
        } else {
            memcpy(fk, keys, n * sizeof(char *));
            memcpy(fv, vals, n * sizeof(JVal *));
            v->u.obj.keys = fk;
            v->u.obj.vals = fv;
            v->u.obj.n = (uint32_t)n;
        }
    }
    free(keys);
    free(vals);
    p->depth--;
    return v;
fail:
    free(keys);
    free(vals);
    p->depth--;
    return NULL;
}

static JVal *parse_array(JParser *p) {
    p->pos++; // '['
    if (p->depth >= M_MAX_DEPTH) return NULL;
    p->depth++;
    JVal *v = NULL;
    JVal **items = NULL;
    size_t n = 0, cap = 0;
    jskip(p);
    if (p->pos < p->len && p->src[p->pos] == ']') {
        p->pos++;
        v = jnew(p, J_ARR);
        p->depth--;
        return v;
    }
    for (;;) {
        JVal *val = parse_value(p);
        if (!val) goto fail;
        if (n == cap) {
            size_t ncap = cap ? cap * 2u : 8u;
            if (ncap > 0x0FFFFFFFu || ncap > ((size_t)-1) / sizeof(void *)) goto fail;
            JVal **nv = (JVal **)realloc(items, ncap * sizeof(JVal *));
            if (!nv) goto fail;
            items = nv;
            cap = ncap;
        }
        items[n++] = val;
        jskip(p);
        if (p->pos < p->len && p->src[p->pos] == ',') {
            p->pos++;
            continue;
        }
        if (p->pos < p->len && p->src[p->pos] == ']') {
            p->pos++;
            break;
        }
        goto fail;
    }
    v = jnew(p, J_ARR);
    if (v) {
        JVal **fi = (JVal **)arena_alloc(&p->arena, n * sizeof(JVal *));
        if (!fi) {
            v = NULL;
        } else {
            memcpy(fi, items, n * sizeof(JVal *));
            v->u.arr.items = fi;
            v->u.arr.n = (uint32_t)n;
        }
    }
    free(items);
    p->depth--;
    return v;
fail:
    free(items);
    p->depth--;
    return NULL;
}

static JVal *parse_value(JParser *p) {
    jskip(p);
    if (p->pos >= p->len) return NULL;
    unsigned char c = p->src[p->pos];
    if (c == '{') return parse_object(p);
    if (c == '[') return parse_array(p);
    if (c == '"') {
        char *s = NULL;
        uint32_t sl = 0;
        if (!parse_string_raw(p, &s, &sl)) return NULL;
        JVal *v = jnew(p, J_STR);
        if (!v) return NULL;
        v->u.str.s = s;
        v->u.str.len = sl;
        return v;
    }
    if (c == 't') {
        if (p->len - p->pos >= 4u && memcmp(p->src + p->pos, "true", 4) == 0) {
            p->pos += 4;
            JVal *v = jnew(p, J_BOOL);
            if (v) v->u.b = 1;
            return v;
        }
        return NULL;
    }
    if (c == 'f') {
        if (p->len - p->pos >= 5u && memcmp(p->src + p->pos, "false", 5) == 0) {
            p->pos += 5;
            JVal *v = jnew(p, J_BOOL);
            if (v) v->u.b = 0;
            return v;
        }
        return NULL;
    }
    if (c == 'n') {
        if (p->len - p->pos >= 4u && memcmp(p->src + p->pos, "null", 4) == 0) {
            p->pos += 4;
            return jnew(p, J_NULL);
        }
        return NULL;
    }
    if (c == '-' || m_is_digit(c)) {
        double d = 0.0;
        if (!parse_number(p, &d)) return NULL;
        JVal *v = jnew(p, J_NUM);
        if (!v) return NULL;
        v->u.num = d;
        return v;
    }
    return NULL;
}

// ============================================================================
// DOM accessors
// ============================================================================
static const JVal *jget(const JVal *o, const char *key) {
    if (!o || o->type != J_OBJ || !key) return NULL;
    for (uint32_t i = 0; i < o->u.obj.n; i++) {
        if (strcmp(o->u.obj.keys[i], key) == 0) return o->u.obj.vals[i];
    }
    return NULL;
}

// Only object entries are treated as rows; anything else is loaded as an
// all-default row.
static const JVal *j_obj(const JVal *v) {
    return (v && v->type == J_OBJ) ? v : NULL;
}

static const JVal *j_arr(const JVal *o, const char *key, uint32_t *n) {
    const JVal *v = jget(o, key);
    if (!v || v->type != J_ARR) {
        if (n) *n = 0;
        return NULL;
    }
    if (n) *n = v->u.arr.n;
    return v;
}

static int64_t jv_i64(const JVal *v, int64_t def) {
    if (!v) return def;
    switch (v->type) {
        case J_NUM: return m_d_to_i64(v->u.num, def);
        case J_BOOL: return v->u.b ? 1 : 0;
        case J_STR: {
            int64_t r = 0;
            if (lead_int_opt(v->u.str.s, &r)) return r;
            return def;
        }
        default: return def;
    }
}

static int64_t j_i64(const JVal *o, const char *key, int64_t def) {
    return jv_i64(jget(o, key), def);
}

static int64_t j_clamp(const JVal *o, const char *key, int64_t def, int64_t lo, int64_t hi) {
    return m_clamp_i64(j_i64(o, key, def), lo, hi);
}

static bool j_bool(const JVal *o, const char *key, bool def) {
    const JVal *v = jget(o, key);
    if (!v) return def;
    switch (v->type) {
        case J_BOOL: return v->u.b != 0;
        case J_NUM: return v->u.num != 0.0;
        case J_STR: {
            const char *s = v->u.str.s;
            if (str_icmp(s, "true") == 0 || strcmp(s, "1") == 0) return true;
            if (str_icmp(s, "false") == 0 || strcmp(s, "0") == 0) return false;
            return def;
        }
        default: return def;
    }
}

static double jv_f64(const JVal *v, double def) {
    if (!v) return def;
    switch (v->type) {
        case J_NUM: {
            double d = v->u.num;
            return isfinite(d) ? d : def;
        }
        case J_BOOL: return v->u.b ? 1.0 : 0.0;
        case J_STR: {
            double d = lead_num(v->u.str.s);
            return isfinite(d) ? d : def;
        }
        default: return def;
    }
}

static double j_getd(const JVal *o, const char *key, double def) {
    return jv_f64(jget(o, key), def);
}

// String field accessor: accepts a JSON string as-is or an integral number
// formatted into the arena. Returns NULL when absent or non-convertible.
static const char *j_gets(Arena *a, const JVal *o, const char *key) {
    const JVal *v = jget(o, key);
    if (!v) return NULL;
    if (v->type == J_STR) return v->u.str.s;
    if (v->type == J_NUM) {
        double d = v->u.num;
        if (d == d && d >= -9.0e15 && d <= 9.0e15) return fmt_i64_arena(a, (int64_t)d);
    }
    return NULL;
}

// ============================================================================
// Typed mock data
// ============================================================================
typedef struct {
    int64_t kind, pid, child_count, expanded, status_flags, group_id, sec_id;
    int64_t icon;
    int64_t heat[5]; // cpu, mem, disk, net, gpu
    const char *str[13]; // TM_S_PROC_ROW b=0..12
} MProcRow;

typedef struct {
    int64_t pid, icon, status_code, threads, handles, session, priority;
    const char *str[20]; // TM_S_DETAIL_ROW b=0..19
} MDetailRow;

typedef struct {
    int64_t pid, running;
    const char *str[5]; // TM_S_SERVICE_ROW b=0..4
} MServiceRow;

typedef struct {
    int64_t enabled, impact, icon, orig_idx;
    const char *str[6]; // TM_S_STARTUP_ROW b=0..5
} MStartupRow;

typedef struct {
    int64_t kind, id, expanded, proc_count, icon;
    const char *str[9]; // TM_S_USER_ROW b=0..8
} MUserRow;

typedef struct {
    int64_t icon, cpu_heat, net_heat;
    const char *str[6]; // TM_S_HISTORY_ROW b=0..5
} MHistRow;

typedef struct {
    int64_t id;
    const char *str[3]; // TM_S_PERF_SIDE b=0..2 (title, line1, line2)
} MPerfSide;

typedef struct {
    uint32_t rows, cols;
    const char **cells; // rows*cols, NULL = empty
} MTable;

typedef struct {
    uint32_t w, h, rev;
    uint8_t *px; // w*h*4 bytes, NULL when only the built-in fallback exists
} MIcon;

typedef struct {
    int64_t pid;
    int64_t priority; // -1 = unset
    uint64_t affinity; // 0 = unset
} MPidOverride;

typedef struct MockState {
    uint64_t gen;
    Arena arena; // owns the JSON DOM and every string the rows point at

    // ---- UI state (categories 500..514 + options) ----
    int64_t sort_col, sort_asc, group_by_type;
    int64_t init_sort_col, init_sort_asc, init_group_by_type;
    int64_t sel_row, hover_x, hover_y;
    int64_t show_logical_cpu, show_kernel_times, show_values, show_full_user;
    int64_t scroll_pos, accent_rgb, grid_offset, detail_sel_pid;
    int64_t active_tab, default_tab, detail_col_mask, nav_open, freeze;
    int64_t show_all_hist, min_on_use, hide_min;
    int64_t mem_values, disk_values, net_values;
    int64_t search_visible, text_focused, svc_highlight_pid;
    int64_t opt_search_x, opt_search_w;
    int64_t other_sort[10]; // detail/svc/startup/user/hist sort col+asc

    // ---- global header / static strings ----
    const char *hdr_cpu, *hdr_mem, *hdr_disk, *hdr_net, *hdr_gpu;
    const char *os_ver, *bios_time, *hist_since, *cpu_brand, *mem_hdr_right, *mem_top_scale, *svc_sel_name;
    char last_msg[1024];
    char browse_result[2048];
    char search[256]; // TM_STR_SEARCH, NUL-terminated valid UTF-8

    // ---- counts / overrides ----
    uint32_t cpu_logical, cpu_cores, cpu_sockets;
    int64_t total_threads, total_handles;
    uint32_t proc_total_override, detail_total_override, svc_total_override;
    uint32_t startup_total_override, hist_total_override, user_total_override;
    int64_t proc_total, proc_apps, proc_bg, proc_win;

    // ---- row tables ----
    MProcRow *procs;
    uint32_t proc_n;
    uint32_t *proc_view; // indices into procs after filter/sort
    uint32_t proc_view_n;
    uint32_t *proc_tmp; // merge-sort scratch (proc_n entries)
    MDetailRow *details;
    uint32_t detail_n;
    MServiceRow *svcs;
    uint32_t svc_n;
    MStartupRow *startups;
    uint32_t startup_n;
    MUserRow *users;
    uint32_t user_n;
    MHistRow *hist_rows;
    uint32_t hist_n;

    // ---- performance ----
    MPerfSide *perf_sides;
    uint32_t perf_side_n;
    uint32_t disk_count, net_count, gpu_count;
    uint32_t perf_cpu_n;
    const char *perf_cpu[16];
    uint32_t perf_mem_n;
    const char *perf_mem[16];
    MTable perf_disks, perf_nets, perf_gpus;
    float *hist_cpu;
    float *hist_cpu_kern;
    float *hist_mem;
    uint32_t hist_core_n;
    float *hist_cores; // n*60
    uint32_t hist_disk_n;
    float *hist_disk_act, *hist_disk_read, *hist_disk_write; // n*60 each
    uint32_t hist_net_n;
    float *hist_net_recv, *hist_net_send; // n*60 each
    uint32_t hist_gpu_n;
    float *hist_gpu_util, *hist_gpu_eng, *hist_gpu_ded, *hist_gpu_shr; // eng: n*4*60
    float mem_comp[4];
    double cpu_ghz, cpu_base_ghz, mem_pct, mem_used_gb, mem_total_gb, mem_avail_gb;
    double uptime_sec, dpi_scale;
    bool mem_pct_set;
    int64_t mem_slots_used, mem_slots_total, cpu_virt;
    const char *wait_chain[64];
    uint32_t wait_chain_n;
    int64_t wait_deadlock;

    // ---- icons ----
    MIcon icons[TM_ICON_SLOTS];

    // ---- per-pid overrides written by mock actions ----
    MPidOverride *pid_ov;
    uint32_t pid_ov_n, pid_ov_cap;
} MockState;

static MockState *g_mock = NULL;
static uint32_t g_mock_icon_gen = 0;

// ============================================================================
// Win32 file helpers (no CRT deprecated calls, no stdio)
// ============================================================================
static bool read_file_w(const wchar_t *path, size_t max_bytes, uint8_t **out, size_t *out_len) {
    *out = NULL;
    *out_len = 0;
    if (!path || !path[0]) return false;
    HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER sz;
    if (!GetFileSizeEx(h, &sz) || sz.QuadPart < 0 || (uint64_t)sz.QuadPart > (uint64_t)max_bytes) {
        CloseHandle(h);
        return false;
    }
    size_t n = (size_t)sz.QuadPart;
    uint8_t *buf = (uint8_t *)malloc(n ? n : 1u);
    if (!buf) {
        CloseHandle(h);
        return false;
    }
    size_t got = 0;
    while (got < n) {
        size_t rem = n - got;
        DWORD chunk = rem > 0x10000000u ? 0x10000000u : (DWORD)rem;
        DWORD rd = 0;
        if (!ReadFile(h, buf + got, chunk, &rd, NULL) || rd == 0) break;
        got += rd;
    }
    CloseHandle(h);
    *out = buf;
    *out_len = got;
    return true;
}

static bool build_slot_path(wchar_t *dst, size_t cap, const wchar_t *dir, uint32_t slot) {
    if (!dst || cap < 32 || !dir || !dir[0]) return false;
    size_t n = 0;
    for (size_t i = 0; dir[i]; i++) {
        if (n + 20u >= cap) return false;
        dst[n++] = dir[i];
    }
    if (dst[n - 1] != L'\\' && dst[n - 1] != L'/') dst[n++] = L'\\';
    static const wchar_t pre[] = L"slot_";
    for (size_t i = 0; pre[i]; i++) dst[n++] = pre[i];
    wchar_t num[12];
    int nn = 0;
    uint32_t v = slot;
    do {
        num[nn++] = (wchar_t)(L'0' + (int)(v % 10u));
        v /= 10u;
    } while (v && nn < 10);
    while (nn > 0) dst[n++] = num[--nn];
    static const wchar_t ext[] = L".rgba";
    for (size_t i = 0; ext[i]; i++) dst[n++] = ext[i];
    dst[n] = 0;
    return true;
}

// Deterministic alpha-weighted box filter 32x32 -> 24x24 RGBA.
static void downsample_32_to_24(const uint8_t *src, uint8_t *dst) {
    for (uint32_t y = 0; y < 24u; y++) {
        uint32_t sy0 = (y * 32u) / 24u;
        uint32_t sy1 = ((y + 1u) * 32u) / 24u;
        if (sy1 <= sy0) sy1 = sy0 + 1u;
        for (uint32_t x = 0; x < 24u; x++) {
            uint32_t sx0 = (x * 32u) / 24u;
            uint32_t sx1 = ((x + 1u) * 32u) / 24u;
            if (sx1 <= sx0) sx1 = sx0 + 1u;
            uint32_t sr = 0, sg = 0, sb = 0, sa = 0, cnt = 0;
            for (uint32_t yy = sy0; yy < sy1; yy++) {
                for (uint32_t xx = sx0; xx < sx1; xx++) {
                    const uint8_t *p = src + ((size_t)yy * 32u + xx) * 4u;
                    uint32_t a = p[3];
                    sr += (uint32_t)p[0] * a;
                    sg += (uint32_t)p[1] * a;
                    sb += (uint32_t)p[2] * a;
                    sa += a;
                    cnt++;
                }
            }
            uint8_t *q = dst + ((size_t)y * 24u + x) * 4u;
            if (sa > 0) {
                q[0] = (uint8_t)((sr + sa / 2u) / sa);
                q[1] = (uint8_t)((sg + sa / 2u) / sa);
                q[2] = (uint8_t)((sb + sa / 2u) / sa);
            } else {
                q[0] = 0;
                q[1] = 0;
                q[2] = 0;
            }
            q[3] = (uint8_t)((sa + cnt / 2u) / cnt);
        }
    }
}

static void load_icons(MockState *m, const wchar_t *icons_dir) {
    // Slots 1 and 2 always expose rev 1: without a file tm_mock_get_icon()
    // returns 0 so the caller can fall back to tm_meta's built-in icons (which
    // also carry rev 1), keeping sync_icons() stable.
    for (uint32_t slot = TM_ICON_APP_LOGO; slot <= TM_ICON_DEFAULT_EXE; slot++) m->icons[slot].rev = 1u;
    m->icons[TM_ICON_SERVICE].rev = 1u;
    if (!icons_dir || !icons_dir[0]) return;
    wchar_t path[1200];
    for (uint32_t slot = 1u; slot < TM_ICON_SLOTS; slot++) {
        if (!build_slot_path(path, sizeof(path) / sizeof(path[0]), icons_dir, slot)) continue;
        uint8_t *raw = NULL;
        size_t len = 0;
        if (!read_file_w(path, M_ICON_FILE_MAX, &raw, &len)) continue;
        uint32_t dim = 0;
        if (len == 1024u) dim = 16u;
        else if (len == 2304u) dim = 24u;
        else if (len == 4096u) dim = 32u;
        if (dim == 0u) {
            free(raw);
            continue;
        }
        uint32_t out_dim = (dim == 32u) ? 24u : dim;
        size_t bytes = (size_t)out_dim * out_dim * 4u;
        uint8_t *px = (uint8_t *)malloc(bytes);
        if (!px) {
            free(raw);
            continue;
        }
        if (dim == 32u) downsample_32_to_24(raw, px);
        else memcpy(px, raw, bytes);
        free(raw);
        m->icons[slot].px = px;
        m->icons[slot].w = out_dim;
        m->icons[slot].h = out_dim;
        m->icons[slot].rev = 1u;
    }
}

// ============================================================================
// History loaders
// ============================================================================
static float clamp_pct(double v) {
    if (!(v > 0.0)) return 0.0f; // negative or NaN
    if (v > 100.0) return 100.0f;
    return (float)v;
}

// Writes exactly 60 floats into dst: values from arr (clamped 0..100) or zeros.
static void load_hist60(const JVal *v, float *dst) {
    for (uint32_t i = 0; i < TM_HIST_LEN; i++) dst[i] = 0.0f;
    if (!v || v->type != J_ARR) return;
    uint32_t n = v->u.arr.n;
    if (n > TM_HIST_LEN) n = TM_HIST_LEN;
    for (uint32_t i = 0; i < n; i++) {
        double d = jv_f64(v->u.arr.items[i], 0.0);
        dst[i] = clamp_pct(d);
    }
}

static float *load_single_hist(const JVal *r, const char *key) {
    const JVal *v = jget(r, key);
    if (!v || v->type != J_ARR) return NULL;
    float *h = (float *)calloc(TM_HIST_LEN, sizeof(float));
    if (!h) return NULL;
    load_hist60(v, h);
    return h;
}

static void load_disk_hist_entry(float *act, float *rd, float *wr, const JVal *e) {
    if (!e) return;
    if (e->type == J_OBJ) {
        load_hist60(jget(e, "active"), act);
        load_hist60(jget(e, "read"), rd);
        load_hist60(jget(e, "write"), wr);
        return;
    }
    if (e->type != J_ARR) return;
    if (e->u.arr.n > 0u && e->u.arr.items[0] && e->u.arr.items[0]->type == J_ARR) {
        // [active, read, write]
        load_hist60(e->u.arr.items[0], act);
        if (e->u.arr.n > 1u) load_hist60(e->u.arr.items[1], rd);
        if (e->u.arr.n > 2u) load_hist60(e->u.arr.items[2], wr);
    } else {
        load_hist60(e, act);
    }
}

static void load_net_hist_entry(float *recv_h, float *send_h, const JVal *e) {
    if (!e) return;
    if (e->type == J_OBJ) {
        const JVal *rv = jget(e, "recv");
        if (!rv) rv = jget(e, "receive");
        load_hist60(rv, recv_h);
        load_hist60(jget(e, "send"), send_h);
        return;
    }
    if (e->type != J_ARR) return;
    if (e->u.arr.n > 0u && e->u.arr.items[0] && e->u.arr.items[0]->type == J_ARR) {
        // [recv, send]
        load_hist60(e->u.arr.items[0], recv_h);
        if (e->u.arr.n > 1u) load_hist60(e->u.arr.items[1], send_h);
    } else {
        load_hist60(e, recv_h);
    }
}

static void load_gpu_hist_entry(float *util, float *eng, float *ded, float *shr, const JVal *e) {
    if (!e) return;
    if (e->type == J_OBJ) {
        const JVal *uv = jget(e, "util");
        if (!uv) uv = jget(e, "utilization");
        load_hist60(uv, util);
        const JVal *en = jget(e, "eng");
        if (en && en->type == J_ARR) {
            uint32_t m = en->u.arr.n > 4u ? 4u : en->u.arr.n;
            for (uint32_t k = 0; k < m; k++) load_hist60(en->u.arr.items[k], eng + (size_t)k * TM_HIST_LEN);
        }
        static const char *const ekeys[4] = { "eng0", "eng1", "eng2", "eng3" };
        for (uint32_t k = 0; k < 4u; k++) {
            const JVal *ev = jget(e, ekeys[k]);
            if (ev) load_hist60(ev, eng + (size_t)k * TM_HIST_LEN);
        }
        load_hist60(jget(e, "ded"), ded);
        load_hist60(jget(e, "shr"), shr);
        return;
    }
    if (e->type != J_ARR) return;
    if (e->u.arr.n > 0u && e->u.arr.items[0] && e->u.arr.items[0]->type == J_ARR) {
        // [util, eng0, eng1, eng2, eng3, ded, shr]
        load_hist60(e->u.arr.items[0], util);
        for (uint32_t k = 0; k < 4u; k++) {
            if (e->u.arr.n > k + 1u) load_hist60(e->u.arr.items[k + 1u], eng + (size_t)k * TM_HIST_LEN);
        }
        if (e->u.arr.n > 5u) load_hist60(e->u.arr.items[5], ded);
        if (e->u.arr.n > 6u) load_hist60(e->u.arr.items[6], shr);
    } else {
        load_hist60(e, util);
    }
}

// ============================================================================
// Section loaders
// ============================================================================
static int64_t sec_id_from_title(const char *title) {
    if (!title) return -1;
    if (str_icontains(title, "background")) return 1;
    if (str_icontains(title, "windows")) return 2;
    if (str_icontains(title, "app")) return 0;
    return -1;
}

static const char *startup_impact_label(int64_t v) {
    switch (v) {
        case 1: return "Low";
        case 2: return "Medium";
        case 3: return "High";
        default: return "Not measured";
    }
}

static const char *svc_status_label(int64_t running) {
    switch (running) {
        case 1: return "Running";
        case 2: return "Paused";
        case 3: return "Pending";
        default: return "Stopped";
    }
}

static bool load_procs(MockState *m, const JVal *r) {
    uint32_t n = 0;
    const JVal *arr = j_arr(r, "proc_rows", &n);
    if (n > 1000000u) return false;
    if (n == 0) return true;
    m->procs = (MProcRow *)calloc(n, sizeof(MProcRow));
    if (!m->procs) return false;
    m->proc_n = n;
    Arena *A = &m->arena;
    int64_t last_sec = 0;
    uint32_t sections = 0;
    uint32_t groups[3] = { 0, 0, 0 };
    for (uint32_t i = 0; i < n; i++) {
        const JVal *o = j_obj(arr->u.arr.items[i]);
        MProcRow *p = &m->procs[i];
        p->kind = j_clamp(o, "kind", 1, 0, 2);
        p->pid = j_clamp(o, "pid", 0, 0, 0xFFFFFFFFLL);
        p->child_count = j_clamp(o, "child_count", 0, 0, 1000000);
        p->expanded = j_clamp(o, "expanded", 0, 0, 1);
        p->icon = j_clamp(o, "icon", 0, 0, (int64_t)TM_ICON_SLOTS - 1);
        p->status_flags = j_clamp(o, "status_flags", 0, 0, 0xFFFF);
        p->group_id = j_clamp(o, "group_id", p->kind == 1 ? p->pid : 0, 0, 0xFFFFFFFFLL);
        const char *sec_title = j_gets(A, o, "sec_title");
        if (p->kind == 0) {
            int64_t sid = sec_id_from_title(sec_title);
            p->sec_id = j_clamp(o, "sec_id", sid < 0 ? 0 : sid, 0, 2);
            last_sec = p->sec_id;
            sections++;
        } else {
            p->sec_id = j_clamp(o, "sec_id", last_sec, 0, 2);
            if (p->kind == 1) groups[(uint32_t)p->sec_id]++;
        }
        const JVal *heat = jget(o, "heat");
        for (int k = 0; k < 5; k++) {
            int64_t hv = 0;
            if (heat && heat->type == J_ARR && (uint32_t)k < heat->u.arr.n) hv = jv_i64(heat->u.arr.items[k], 0);
            p->heat[k] = m_clamp_i64(hv, 0, 4);
        }
        static const char *const hkeys[5] = { "cpu_heat", "mem_heat", "disk_heat", "net_heat", "gpu_heat" };
        for (int k = 0; k < 5; k++) {
            if (jget(o, hkeys[k])) p->heat[k] = j_clamp(o, hkeys[k], p->heat[k], 0, 4);
        }
        p->str[0] = j_gets(A, o, "name");
        p->str[1] = j_gets(A, o, "status");
        p->str[2] = j_gets(A, o, "cpu");
        p->str[3] = j_gets(A, o, "mem");
        p->str[4] = j_gets(A, o, "disk");
        p->str[5] = j_gets(A, o, "net");
        p->str[6] = j_gets(A, o, "gpu");
        p->str[7] = j_gets(A, o, "gpu_eng");
        if (!p->str[7]) p->str[7] = j_gets(A, o, "gpu_engine");
        p->str[8] = j_gets(A, o, "exe_name");
        p->str[9] = j_gets(A, o, "cmdline");
        p->str[10] = j_gets(A, o, "publisher");
        p->str[11] = j_gets(A, o, "pid_str");
        if (!p->str[11] && jget(o, "pid")) p->str[11] = fmt_i64_arena(A, p->pid);
        p->str[12] = sec_title;
        if (!p->str[12]) p->str[12] = j_gets(A, o, "section_title");
    }
    m->proc_total = j_clamp(r, "proc_total", (int64_t)(n - sections) > 0 ? (int64_t)(n - sections) : (int64_t)n,
                            0, 0xFFFFFFFFLL);
    m->proc_apps = j_clamp(r, "proc_apps", (int64_t)groups[0], 0, 0xFFFFFFFFLL);
    m->proc_bg = j_clamp(r, "proc_bg", (int64_t)groups[1], 0, 0xFFFFFFFFLL);
    m->proc_win = j_clamp(r, "proc_win", (int64_t)groups[2], 0, 0xFFFFFFFFLL);
    m->proc_view = (uint32_t *)malloc((size_t)n * sizeof(uint32_t));
    m->proc_tmp = (uint32_t *)malloc((size_t)n * sizeof(uint32_t));
    if (!m->proc_view || !m->proc_tmp) return false;
    for (uint32_t i = 0; i < n; i++) m->proc_view[i] = i;
    m->proc_view_n = n;
    return true;
}

static bool load_details(MockState *m, const JVal *r) {
    uint32_t n = 0;
    const JVal *arr = j_arr(r, "details", &n);
    if (n > 1000000u) return false;
    if (n == 0) return true;
    m->details = (MDetailRow *)calloc(n, sizeof(MDetailRow));
    if (!m->details) return false;
    m->detail_n = n;
    Arena *A = &m->arena;
    for (uint32_t i = 0; i < n; i++) {
        const JVal *o = j_obj(arr->u.arr.items[i]);
        MDetailRow *d = &m->details[i];
        d->pid = j_clamp(o, "pid", 0, 0, 0xFFFFFFFFLL);
        d->icon = j_clamp(o, "icon", 0, 0, (int64_t)TM_ICON_SLOTS - 1);
        d->status_code = j_clamp(o, "status_code", 0, 0, 1000);
        d->threads = j_clamp(o, "threads", 0, 0, 100000000);
        d->handles = j_clamp(o, "handles", 0, 0, 1000000000);
        d->session = j_clamp(o, "session", 0, 0, 0xFFFFFFFFLL);
        d->priority = j_clamp(o, "priority_code", j_clamp(o, "priority", 3, 0, 5), 0, 5);
        d->str[0] = j_gets(A, o, "name");
        d->str[1] = j_gets(A, o, "pid_s");
        if (!d->str[1] && jget(o, "pid")) d->str[1] = fmt_i64_arena(A, d->pid);
        d->str[2] = j_gets(A, o, "status");
        d->str[3] = j_gets(A, o, "user");
        d->str[4] = j_gets(A, o, "cpu");
        d->str[5] = j_gets(A, o, "mem");
        d->str[6] = j_gets(A, o, "desc");
        d->str[7] = j_gets(A, o, "cmdline");
        d->str[8] = j_gets(A, o, "arch");
        {
            const JVal *pv = jget(o, "priority");
            if (pv && pv->type == J_STR) d->str[9] = pv->u.str.s;
            else d->str[9] = j_gets(A, o, "priority_s");
        }
        d->str[10] = j_gets(A, o, "threads");
        if (!d->str[10] && jget(o, "threads")) d->str[10] = fmt_i64_arena(A, d->threads);
        d->str[11] = j_gets(A, o, "handles");
        if (!d->str[11] && jget(o, "handles")) d->str[11] = fmt_i64_arena(A, d->handles);
        d->str[12] = j_gets(A, o, "io_reads");
        d->str[13] = j_gets(A, o, "io_writes");
        d->str[14] = j_gets(A, o, "session");
        if (!d->str[14] && jget(o, "session")) d->str[14] = fmt_i64_arena(A, d->session);
        d->str[15] = j_gets(A, o, "cpu_time");
        d->str[16] = j_gets(A, o, "commit");
        d->str[17] = j_gets(A, o, "paged_pool");
        d->str[18] = j_gets(A, o, "np_pool");
        d->str[19] = j_gets(A, o, "path");
    }
    return true;
}

static bool load_services(MockState *m, const JVal *r) {
    uint32_t n = 0;
    const JVal *arr = j_arr(r, "services", &n);
    if (n > 1000000u) return false;
    if (n == 0) return true;
    m->svcs = (MServiceRow *)calloc(n, sizeof(MServiceRow));
    if (!m->svcs) return false;
    m->svc_n = n;
    Arena *A = &m->arena;
    for (uint32_t i = 0; i < n; i++) {
        const JVal *o = j_obj(arr->u.arr.items[i]);
        MServiceRow *s = &m->svcs[i];
        s->pid = j_clamp(o, "pid", 0, 0, 0xFFFFFFFFLL);
        s->running = j_clamp(o, "running", 0, 0, 3);
        s->str[0] = j_gets(A, o, "name");
        s->str[1] = j_gets(A, o, "pid_s");
        if (!s->str[1] && jget(o, "pid")) s->str[1] = fmt_i64_arena(A, s->pid);
        s->str[2] = j_gets(A, o, "desc");
        s->str[3] = j_gets(A, o, "status");
        if (!s->str[3]) s->str[3] = svc_status_label(s->running);
        s->str[4] = j_gets(A, o, "group");
    }
    return true;
}

static bool load_startups(MockState *m, const JVal *r) {
    uint32_t n = 0;
    const JVal *arr = j_arr(r, "startup", &n);
    if (n > 1000000u) return false;
    if (n == 0) return true;
    m->startups = (MStartupRow *)calloc(n, sizeof(MStartupRow));
    if (!m->startups) return false;
    m->startup_n = n;
    Arena *A = &m->arena;
    for (uint32_t i = 0; i < n; i++) {
        const JVal *o = j_obj(arr->u.arr.items[i]);
        MStartupRow *s = &m->startups[i];
        s->enabled = j_clamp(o, "enabled", 0, 0, 1);
        s->impact = j_clamp(o, "impact", 0, 0, 3);
        s->icon = j_clamp(o, "icon", 0, 0, (int64_t)TM_ICON_SLOTS - 1);
        s->orig_idx = j_clamp(o, "orig_idx", (int64_t)i, 0, 0xFFFFFFFFLL);
        s->str[0] = j_gets(A, o, "name");
        s->str[1] = j_gets(A, o, "publisher");
        s->str[2] = j_gets(A, o, "status");
        if (!s->str[2]) s->str[2] = s->enabled ? "Enabled" : "Disabled";
        s->str[3] = j_gets(A, o, "impact_s");
        if (!s->str[3]) s->str[3] = startup_impact_label(s->impact);
        s->str[4] = j_gets(A, o, "type");
        s->str[5] = j_gets(A, o, "cmdline");
    }
    return true;
}

static bool load_users(MockState *m, const JVal *r) {
    uint32_t n = 0;
    const JVal *arr = j_arr(r, "users", &n);
    if (n > 1000000u) return false;
    if (n == 0) return true;
    m->users = (MUserRow *)calloc(n, sizeof(MUserRow));
    if (!m->users) return false;
    m->user_n = n;
    Arena *A = &m->arena;
    for (uint32_t i = 0; i < n; i++) {
        const JVal *o = j_obj(arr->u.arr.items[i]);
        MUserRow *u = &m->users[i];
        u->kind = j_clamp(o, "kind", 0, 0, 1);
        u->id = j_clamp(o, "id", (int64_t)i, 0, 0xFFFFFFFFLL);
        u->expanded = j_clamp(o, "expanded", 0, 0, 1);
        u->proc_count = j_clamp(o, "proc_count", 0, 0, 1000000);
        u->icon = j_clamp(o, "icon", 0, 0, (int64_t)TM_ICON_SLOTS - 1);
        u->str[0] = j_gets(A, o, "name");
        u->str[1] = j_gets(A, o, "status");
        u->str[2] = j_gets(A, o, "cpu");
        u->str[3] = j_gets(A, o, "mem");
        u->str[4] = j_gets(A, o, "disk");
        u->str[5] = j_gets(A, o, "net");
        u->str[6] = j_gets(A, o, "gpu");
        u->str[7] = j_gets(A, o, "session_str");
        if (!u->str[7] && jget(o, "id")) u->str[7] = fmt_i64_arena(A, u->id);
        u->str[8] = j_gets(A, o, "client");
    }
    return true;
}

static bool load_history_rows(MockState *m, const JVal *r) {
    uint32_t n = 0;
    const JVal *arr = j_arr(r, "history", &n);
    if (n > 1000000u) return false;
    if (n == 0) return true;
    m->hist_rows = (MHistRow *)calloc(n, sizeof(MHistRow));
    if (!m->hist_rows) return false;
    m->hist_n = n;
    Arena *A = &m->arena;
    for (uint32_t i = 0; i < n; i++) {
        const JVal *o = j_obj(arr->u.arr.items[i]);
        MHistRow *h = &m->hist_rows[i];
        h->icon = j_clamp(o, "icon", 0, 0, (int64_t)TM_ICON_SLOTS - 1);
        h->cpu_heat = j_clamp(o, "cpu_heat", 0, 0, 4);
        h->net_heat = j_clamp(o, "net_heat", 0, 0, 4);
        h->str[0] = j_gets(A, o, "name");
        h->str[1] = j_gets(A, o, "cpu_time");
        h->str[2] = j_gets(A, o, "net");
        h->str[3] = j_gets(A, o, "notifications");
        if (!h->str[3]) h->str[3] = j_gets(A, o, "metered");
        h->str[4] = j_gets(A, o, "tile");
        h->str[5] = j_gets(A, o, "downloads");
    }
    return true;
}

static bool load_table(const JVal *r, const char *key, uint32_t cols, MTable *t) {
    t->rows = 0;
    t->cols = cols;
    t->cells = NULL;
    const JVal *a = jget(r, key);
    if (!a || a->type != J_ARR) return true;
    uint32_t rows = a->u.arr.n;
    if (rows == 0) return true;
    if (rows > 100000u || (size_t)rows > ((size_t)-1) / ((size_t)cols * sizeof(const char *))) return false;
    t->cells = (const char **)calloc((size_t)rows * cols, sizeof(const char *));
    if (!t->cells) return false;
    t->rows = rows;
    for (uint32_t i = 0; i < rows; i++) {
        const JVal *row = a->u.arr.items[i];
        if (!row || row->type != J_ARR) continue;
        uint32_t mm = row->u.arr.n;
        if (mm > cols) mm = cols;
        for (uint32_t j = 0; j < mm; j++) {
            const JVal *c = row->u.arr.items[j];
            if (c && c->type == J_STR) t->cells[(size_t)i * cols + j] = c->u.str.s;
        }
    }
    return true;
}

static void load_str_list(const JVal *r, const char *key, const char **dst, uint32_t cap, uint32_t *out_n) {
    *out_n = 0;
    const JVal *a = jget(r, key);
    if (!a || a->type != J_ARR) return;
    uint32_t n = a->u.arr.n;
    if (n > cap) n = cap;
    for (uint32_t i = 0; i < n; i++) {
        const JVal *v = a->u.arr.items[i];
        dst[i] = (v && v->type == J_STR) ? v->u.str.s : NULL;
    }
    *out_n = n;
}

static bool load_perf(MockState *m, const JVal *r) {
    uint32_t n = 0;
    const JVal *arr = j_arr(r, "perf_sides", &n);
    if (n > 100000u) return false;
    if (n > 0) {
        m->perf_sides = (MPerfSide *)calloc(n, sizeof(MPerfSide));
        if (!m->perf_sides) return false;
        m->perf_side_n = n;
        Arena *A = &m->arena;
        for (uint32_t i = 0; i < n; i++) {
            const JVal *o = j_obj(arr->u.arr.items[i]);
            MPerfSide *ps = &m->perf_sides[i];
            ps->id = j_clamp(o, "id", (int64_t)i, 0, 1000);
            ps->str[0] = j_gets(A, o, "title");
            ps->str[1] = j_gets(A, o, "line1");
            ps->str[2] = j_gets(A, o, "line2");
        }
    }
    load_str_list(r, "perf_cpu", m->perf_cpu, 16u, &m->perf_cpu_n);
    load_str_list(r, "perf_mem", m->perf_mem, 16u, &m->perf_mem_n);
    if (!load_table(r, "perf_disks", 16u, &m->perf_disks)) return false;
    if (!load_table(r, "perf_nets", 16u, &m->perf_nets)) return false;
    if (!load_table(r, "perf_gpus", 20u, &m->perf_gpus)) return false;
    const JVal *pd = jget(r, "perf_disks");
    const JVal *pn = jget(r, "perf_nets");
    const JVal *pg = jget(r, "perf_gpus");
    m->disk_count = (pd && pd->type == J_ARR) ? m->perf_disks.rows : 1u;
    m->net_count = (pn && pn->type == J_ARR) ? m->perf_nets.rows : 1u;
    m->gpu_count = (pg && pg->type == J_ARR) ? m->perf_gpus.rows : 2u;
    return true;
}

static bool load_histories(MockState *m, const JVal *r) {
    m->hist_cpu = load_single_hist(r, "hist_cpu");
    m->hist_cpu_kern = load_single_hist(r, "hist_cpu_kern");
    m->hist_mem = load_single_hist(r, "hist_mem");
    if ((jget(r, "hist_cpu") && jget(r, "hist_cpu")->type == J_ARR && !m->hist_cpu) ||
        (jget(r, "hist_cpu_kern") && jget(r, "hist_cpu_kern")->type == J_ARR && !m->hist_cpu_kern) ||
        (jget(r, "hist_mem") && jget(r, "hist_mem")->type == J_ARR && !m->hist_mem)) {
        return false;
    }
    uint32_t n = 0;
    const JVal *arr = j_arr(r, "hist_cores", &n);
    if (n > 0) {
        if (n > TM_MAX_CORES) n = TM_MAX_CORES;
        m->hist_cores = (float *)calloc((size_t)n * TM_HIST_LEN, sizeof(float));
        if (!m->hist_cores) return false;
        m->hist_core_n = n;
        for (uint32_t i = 0; i < n; i++) load_hist60(arr->u.arr.items[i], m->hist_cores + (size_t)i * TM_HIST_LEN);
    }
    arr = j_arr(r, "hist_disks", &n);
    if (n > 0) {
        if (n > TM_MAX_DISKS) n = TM_MAX_DISKS;
        size_t total = (size_t)n * TM_HIST_LEN;
        m->hist_disk_act = (float *)calloc(total, sizeof(float));
        m->hist_disk_read = (float *)calloc(total, sizeof(float));
        m->hist_disk_write = (float *)calloc(total, sizeof(float));
        if (!m->hist_disk_act || !m->hist_disk_read || !m->hist_disk_write) return false;
        m->hist_disk_n = n;
        for (uint32_t i = 0; i < n; i++) {
            load_disk_hist_entry(m->hist_disk_act + (size_t)i * TM_HIST_LEN,
                                 m->hist_disk_read + (size_t)i * TM_HIST_LEN,
                                 m->hist_disk_write + (size_t)i * TM_HIST_LEN,
                                 arr->u.arr.items[i]);
        }
    }
    arr = j_arr(r, "hist_nets", &n);
    if (n > 0) {
        if (n > TM_MAX_NETS) n = TM_MAX_NETS;
        size_t total = (size_t)n * TM_HIST_LEN;
        m->hist_net_recv = (float *)calloc(total, sizeof(float));
        m->hist_net_send = (float *)calloc(total, sizeof(float));
        if (!m->hist_net_recv || !m->hist_net_send) return false;
        m->hist_net_n = n;
        for (uint32_t i = 0; i < n; i++) {
            load_net_hist_entry(m->hist_net_recv + (size_t)i * TM_HIST_LEN,
                                m->hist_net_send + (size_t)i * TM_HIST_LEN,
                                arr->u.arr.items[i]);
        }
    }
    arr = j_arr(r, "hist_gpus", &n);
    if (n > 0) {
        if (n > TM_MAX_GPUS) n = TM_MAX_GPUS;
        size_t total = (size_t)n * TM_HIST_LEN;
        size_t eng_total = (size_t)n * 4u * TM_HIST_LEN;
        m->hist_gpu_util = (float *)calloc(total, sizeof(float));
        m->hist_gpu_eng = (float *)calloc(eng_total, sizeof(float));
        m->hist_gpu_ded = (float *)calloc(total, sizeof(float));
        m->hist_gpu_shr = (float *)calloc(total, sizeof(float));
        if (!m->hist_gpu_util || !m->hist_gpu_eng || !m->hist_gpu_ded || !m->hist_gpu_shr) return false;
        m->hist_gpu_n = n;
        for (uint32_t i = 0; i < n; i++) {
            load_gpu_hist_entry(m->hist_gpu_util + (size_t)i * TM_HIST_LEN,
                                m->hist_gpu_eng + (size_t)i * 4u * TM_HIST_LEN,
                                m->hist_gpu_ded + (size_t)i * TM_HIST_LEN,
                                m->hist_gpu_shr + (size_t)i * TM_HIST_LEN,
                                arr->u.arr.items[i]);
        }
    }
    m->mem_comp[0] = 0.25f;
    m->mem_comp[1] = 0.02f;
    m->mem_comp[2] = 0.30f;
    m->mem_comp[3] = 0.43f;
    const JVal *mc = jget(r, "mem_comp");
    if (mc && mc->type == J_ARR) {
        for (uint32_t i = 0; i < 4u && i < mc->u.arr.n; i++) {
            const JVal *it = mc->u.arr.items[i];
            if (!it || (it->type != J_NUM && it->type != J_BOOL)) continue;
            double d = jv_f64(it, (double)m->mem_comp[i]);
            if (!(d > 0.0)) d = 0.0;
            if (d > 1.0) d = 1.0;
            m->mem_comp[i] = (float)d;
        }
    }
    return true;
}

static bool build_state(MockState *m, const JVal *r) {
    Arena *A = &m->arena;
    // ---- UI state ----
    m->sort_col = j_i64(r, "sort_col", 0);
    m->sort_asc = j_bool(r, "sort_asc", true) ? 1 : 0;
    m->group_by_type = j_bool(r, "group_by_type", true) ? 1 : 0;
    m->init_sort_col = m->sort_col;
    m->init_sort_asc = m->sort_asc;
    m->init_group_by_type = m->group_by_type;
    m->sel_row = j_i64(r, "sel_row", -1);
    m->hover_x = m_clamp_i64(j_i64(r, "hover_x", -100), -100000, 100000);
    m->hover_y = m_clamp_i64(j_i64(r, "hover_y", -100), -100000, 100000);
    m->show_logical_cpu = j_bool(r, "show_logical_cpu", false) ? 1 : 0;
    m->show_kernel_times = j_bool(r, "show_kernel_times", false) ? 1 : 0;
    m->show_values = j_bool(r, "show_values", true) ? 1 : 0;
    m->show_full_user = j_bool(r, "show_full_user", false) ? 1 : 0;
    m->scroll_pos = m_clamp_i64(j_i64(r, "scroll_pos", 0), 0, 100000000);
    m->accent_rgb = j_i64(r, "accent_rgb", 0) & 0xFFFFFF;
    m->grid_offset = j_i64(r, "grid_offset", 0);
    m->detail_sel_pid = m_clamp_i64(j_i64(r, "detail_sel_pid", 0), 0, 0xFFFFFFFFLL);
    m->svc_sel_name = j_gets(A, r, "svc_sel_name");
    m->active_tab = j_clamp(r, "active_tab", j_i64(r, "tab", 0), 0, 7);

    // ---- global strings ----
    m->hdr_cpu = j_gets(A, r, "hdr_cpu");
    if (!m->hdr_cpu) m->hdr_cpu = "0%";
    m->hdr_mem = j_gets(A, r, "hdr_mem");
    if (!m->hdr_mem) m->hdr_mem = "0%";
    m->hdr_disk = j_gets(A, r, "hdr_disk");
    if (!m->hdr_disk) m->hdr_disk = "0%";
    m->hdr_net = j_gets(A, r, "hdr_net");
    if (!m->hdr_net) m->hdr_net = "0%";
    m->hdr_gpu = j_gets(A, r, "hdr_gpu");
    if (!m->hdr_gpu) m->hdr_gpu = "0%";
    m->os_ver = j_gets(A, r, "os_ver");
    if (!m->os_ver) m->os_ver = "Windows 11 Pro (Build 26200)";
    m->bios_time = j_gets(A, r, "bios_time");
    if (!m->bios_time) m->bios_time = "5.3 seconds";
    m->hist_since = j_gets(A, r, "hist_since");
    if (!m->hist_since) m->hist_since = "Resource usage since 20/11/2026 for current user and system accounts.";
    m->cpu_brand = j_gets(A, r, "cpu_brand");
    if (!m->cpu_brand) m->cpu_brand = "12th Gen Intel(R) Core(TM) i7-12800H";
    m->mem_hdr_right = j_gets(A, r, "mem_hdr_right");
    if (!m->mem_hdr_right) m->mem_hdr_right = "32.0 GB DDR5";
    m->mem_top_scale = j_gets(A, r, "mem_top_scale");
    if (!m->mem_top_scale) m->mem_top_scale = "31.7 GB";
    const char *lm = j_gets(A, r, "last_msg");
    if (lm) (void)copy_utf8_into(m->last_msg, sizeof(m->last_msg), (const uint8_t *)lm, strlen(lm));
    const char *br = j_gets(A, r, "browse_result");
    if (br) (void)copy_utf8_into(m->browse_result, sizeof(m->browse_result), (const uint8_t *)br, strlen(br));

    // ---- counts / overrides ----
    m->cpu_logical = (uint32_t)j_clamp(r, "cpu_logical", 20, 1, (int64_t)TM_MAX_CORES);
    m->cpu_cores = (uint32_t)j_clamp(r, "cpu_cores", 14, 1, 1024);
    m->cpu_sockets = (uint32_t)j_clamp(r, "cpu_sockets", 1, 1, 64);
    m->total_threads = j_clamp(r, "total_threads", 0, 0, INT64_MAX);
    m->total_handles = j_clamp(r, "total_handles", 0, 0, INT64_MAX);
    m->proc_total_override = (uint32_t)j_clamp(r, "proc_total_override", 0, 0, 10000000);
    m->detail_total_override = (uint32_t)j_clamp(r, "detail_total_override", 0, 0, 10000000);
    m->svc_total_override = (uint32_t)j_clamp(r, "svc_total_override", 0, 0, 10000000);
    m->startup_total_override = (uint32_t)j_clamp(r, "startup_total_override", 0, 0, 10000000);
    m->hist_total_override = (uint32_t)j_clamp(r, "hist_total_override", 0, 0, 10000000);
    m->user_total_override = (uint32_t)j_clamp(r, "user_total_override", 0, 0, 10000000);

    if (!load_procs(m, r)) return false;
    if (!load_details(m, r)) return false;
    if (!load_services(m, r)) return false;
    if (!load_startups(m, r)) return false;
    if (!load_users(m, r)) return false;
    if (!load_history_rows(m, r)) return false;
    if (!load_perf(m, r)) return false;
    if (!load_histories(m, r)) return false;

    // ---- scalar perf values ----
    m->cpu_ghz = j_getd(r, "cpu_ghz", 0.0);
    m->cpu_base_ghz = j_getd(r, "cpu_base_ghz", 0.0);
    m->mem_pct = j_getd(r, "mem_pct", 0.0);
    m->mem_pct_set = jget(r, "mem_pct") != NULL;
    m->mem_used_gb = j_getd(r, "mem_used_gb", 0.0);
    m->mem_total_gb = j_getd(r, "mem_total_gb", 0.0);
    m->mem_avail_gb = j_getd(r, "mem_avail_gb", 0.0);
    m->uptime_sec = j_getd(r, "uptime_sec", 0.0);
    m->dpi_scale = j_getd(r, "dpi_scale", 1.0);
    if (!(m->dpi_scale > 0.0)) m->dpi_scale = 1.0;
    m->mem_slots_used = j_clamp(r, "mem_slots_used", 2, 0, 1024);
    m->mem_slots_total = j_clamp(r, "mem_slots_total", 2, 0, 1024);
    m->cpu_virt = j_clamp(r, "cpu_virt", 1, 0, 1);
    m->wait_deadlock = j_clamp(r, "wait_deadlock", 0, 0, 1);
    uint32_t wn = 0;
    const JVal *wc = j_arr(r, "wait_chain", &wn);
    if (wn > 64u) wn = 64u;
    for (uint32_t i = 0; i < wn; i++) {
        const JVal *v = wc->u.arr.items[i];
        m->wait_chain[i] = (v && v->type == J_STR) ? v->u.str.s : NULL;
    }
    m->wait_chain_n = wn;
    return true;
}

// ============================================================================
// Filtered / sorted process view
// ============================================================================
static bool proc_before(const MockState *m, uint32_t ia, uint32_t ib, uint32_t col, bool asc) {
    const MProcRow *a = &m->procs[ia];
    const MProcRow *b = &m->procs[ib];
    int c = 0;
    switch (col) {
        case 0: c = str_icmp(a->str[0], b->str[0]); break;
        case 1: c = str_icmp(a->str[1], b->str[1]); break;
        case 2: {
            double x = lead_num(a->str[2]), y = lead_num(b->str[2]);
            c = x < y ? -1 : (x > y ? 1 : 0);
            break;
        }
        case 3: {
            double x = lead_num(a->str[3]), y = lead_num(b->str[3]);
            c = x < y ? -1 : (x > y ? 1 : 0);
            break;
        }
        case 4: {
            double x = lead_num(a->str[4]), y = lead_num(b->str[4]);
            c = x < y ? -1 : (x > y ? 1 : 0);
            break;
        }
        case 5: {
            double x = lead_num(a->str[5]), y = lead_num(b->str[5]);
            c = x < y ? -1 : (x > y ? 1 : 0);
            break;
        }
        case 6: {
            double x = lead_num(a->str[6]), y = lead_num(b->str[6]);
            c = x < y ? -1 : (x > y ? 1 : 0);
            break;
        }
        case 7: c = str_icmp(a->str[7], b->str[7]); break;
        default: break;
    }
    if (c != 0) return asc ? (c < 0) : (c > 0);
    return ia < ib; // stable
}

// Bottom-up stable merge sort of proc_view[lo..hi).
static void sort_run(MockState *m, uint32_t lo, uint32_t hi, bool asc, uint32_t col) {
    uint32_t n = hi - lo;
    if (n < 2u || !m->proc_tmp) return;
    uint32_t *src = m->proc_view + lo;
    uint32_t *tmp = m->proc_tmp;
    uint32_t *a = src;
    uint32_t *b = tmp;
    for (uint32_t width = 1u; width < n; width *= 2u) {
        for (uint32_t i = 0; i < n; i += width * 2u) {
            uint32_t mid = (i + width < n) ? (i + width) : n;
            uint32_t end = (i + width * 2u < n) ? (i + width * 2u) : n;
            uint32_t l = i, r = mid, k = i;
            while (l < mid && r < end) {
                if (proc_before(m, a[l], a[r], col, asc)) b[k++] = a[l++];
                else b[k++] = a[r++];
            }
            while (l < mid) b[k++] = a[l++];
            while (r < end) b[k++] = a[r++];
        }
        uint32_t *t = a;
        a = b;
        b = t;
    }
    if (a != src) memcpy(src, a, (size_t)n * sizeof(uint32_t));
}

// Rebuilds proc_view from the parsed rows. With untouched sort/group options
// and an empty search this is the identity (exact frozen JSON order).
static void rebuild_proc_view(MockState *m) {
    uint32_t n = m->proc_n;
    if (!m->proc_view) {
        m->proc_view_n = 0;
        return;
    }
    bool filter = m->search[0] != 0;
    bool hide_sec = (m->group_by_type == 0 && m->init_group_by_type != 0);
    uint32_t w = 0;
    for (uint32_t i = 0; i < n; i++) {
        const MProcRow *row = &m->procs[i];
        if (hide_sec && row->kind == 0) continue;
        if (filter) {
            if (!str_icontains(row->str[0], m->search) && !str_icontains(row->str[12], m->search)) continue;
        }
        m->proc_view[w++] = i;
    }
    m->proc_view_n = w;
    bool sort = (m->sort_col != m->init_sort_col) || (m->sort_asc != m->init_sort_asc);
    if (!sort || w < 2u) return;
    uint32_t col = (uint32_t)m->sort_col;
    bool asc = m->sort_asc != 0;
    uint32_t i = 0;
    while (i < w) {
        if (m->procs[m->proc_view[i]].kind == 0) {
            i++;
            continue;
        }
        uint32_t j = i;
        while (j < w && m->procs[m->proc_view[j]].kind != 0) j++;
        sort_run(m, i, j, asc, col);
        i = j;
    }
}

static void bump_gen(MockState *m) {
    m->gen++;
    if (m->gen == 0) m->gen = 1;
}

// ============================================================================
// Query helpers
// ============================================================================
static uint32_t proc_row_count(const MockState *m) {
    uint32_t n = m->proc_view_n;
    if (m->search[0] == 0 && m->proc_total_override > n) n = m->proc_total_override;
    return n;
}

static uint32_t virtual_total(const MockState *m) {
    uint32_t n = 0;
    switch (m->active_tab) {
        case 5: n = m->detail_n; if (m->detail_total_override > n) n = m->detail_total_override; break;
        case 6: n = m->svc_n; if (m->svc_total_override > n) n = m->svc_total_override; break;
        case 3: n = m->startup_n; if (m->startup_total_override > n) n = m->startup_total_override; break;
        case 2: n = m->hist_n; if (m->hist_total_override > n) n = m->hist_total_override; break;
        case 4: n = m->user_n; if (m->user_total_override > n) n = m->user_total_override; break;
        default: return proc_row_count(m);
    }
    return n;
}

static const char *table_cell(const MTable *t, uint32_t r, uint32_t c) {
    if (!t->cells || r >= t->rows || c >= t->cols) return NULL;
    return t->cells[(size_t)r * t->cols + c];
}

static uint64_t table_get(const MTable *t, uint32_t r, uint32_t c, uint8_t *out, uint64_t cap) {
    const char *s = table_cell(t, r, c);
    if (!s) return 0;
    return copy_utf8_n(s, out, cap);
}

static double hist_last(const float *h) {
    return h ? (double)h[TM_HIST_LEN - 1u] : 0.0;
}

static int64_t table_yes_no(const MTable *t, uint32_t r, uint32_t c, int64_t def) {
    const char *s = table_cell(t, r, c);
    if (!s) return def;
    if (str_icmp(s, "Yes") == 0 || strcmp(s, "1") == 0) return 1;
    if (str_icmp(s, "No") == 0 || strcmp(s, "0") == 0) return 0;
    return def;
}

static int64_t table_lead_int(const MTable *t, uint32_t r, uint32_t c, int64_t def, int64_t lo, int64_t hi) {
    const char *s = table_cell(t, r, c);
    int64_t v = 0;
    if (!s || !lead_int_opt(s, &v)) return def;
    return m_clamp_i64(v, lo, hi);
}

static bool net_is_wifi(const MockState *m, uint32_t idx) {
    const char *title = table_cell(&m->perf_nets, idx, 0);
    const char *ctype = table_cell(&m->perf_nets, idx, 6);
    if (str_icontains(title, "wi-fi") || str_icontains(title, "wlan") || str_icontains(title, "wireless")) return true;
    if (str_icontains(ctype, "802.11")) return true;
    return false;
}

static MPidOverride *pid_ov_find(MockState *m, int64_t pid, bool add) {
    for (uint32_t i = 0; i < m->pid_ov_n; i++) {
        if (m->pid_ov[i].pid == pid) return &m->pid_ov[i];
    }
    if (!add || m->pid_ov_n >= M_MAX_PID_OV) return NULL;
    if (m->pid_ov_n == m->pid_ov_cap) {
        uint32_t ncap = m->pid_ov_cap ? m->pid_ov_cap * 2u : 16u;
        if (ncap > M_MAX_PID_OV) ncap = M_MAX_PID_OV;
        MPidOverride *nv = (MPidOverride *)realloc(m->pid_ov, (size_t)ncap * sizeof(MPidOverride));
        if (!nv) return NULL;
        m->pid_ov = nv;
        m->pid_ov_cap = ncap;
    }
    MPidOverride *e = &m->pid_ov[m->pid_ov_n++];
    e->pid = pid;
    e->priority = -1;
    e->affinity = 0;
    return e;
}

static uint64_t default_affinity(const MockState *m) {
    uint32_t n = m->cpu_logical;
    if (n >= 64u) return ~(uint64_t)0;
    if (n == 0u) n = 1u;
    return ((uint64_t)1 << n) - 1u;
}

// ============================================================================
// Public API: lifecycle
// ============================================================================
void tm_mock_free(void) {
    MockState *m = g_mock;
    if (!m) return;
    g_mock = NULL;
    for (uint32_t i = 0; i < TM_ICON_SLOTS; i++) free(m->icons[i].px);
    free(m->procs);
    free(m->proc_view);
    free(m->proc_tmp);
    free(m->details);
    free(m->svcs);
    free(m->startups);
    free(m->users);
    free(m->hist_rows);
    free(m->perf_sides);
    free(m->perf_disks.cells);
    free(m->perf_nets.cells);
    free(m->perf_gpus.cells);
    free(m->hist_cpu);
    free(m->hist_cpu_kern);
    free(m->hist_mem);
    free(m->hist_cores);
    free(m->hist_disk_act);
    free(m->hist_disk_read);
    free(m->hist_disk_write);
    free(m->hist_net_recv);
    free(m->hist_net_send);
    free(m->hist_gpu_util);
    free(m->hist_gpu_eng);
    free(m->hist_gpu_ded);
    free(m->hist_gpu_shr);
    free(m->pid_ov);
    arena_free(&m->arena);
    free(m);
}

bool tm_mock_load(const wchar_t *json_path, const wchar_t *icons_dir) {
    tm_mock_free();
    if (!json_path || !json_path[0]) return false;
    uint8_t *data = NULL;
    size_t len = 0;
    if (!read_file_w(json_path, M_JSON_MAX_BYTES, &data, &len)) return false;
    if (!data || len == 0) {
        free(data);
        return false;
    }
    JParser p;
    memset(&p, 0, sizeof p);
    p.src = data;
    p.len = len;
    JVal *root = parse_value(&p);
    bool ok = false;
    if (root && root->type == J_OBJ) {
        jskip(&p);
        if (p.pos == p.len) ok = true;
    }
    free(data);
    if (!ok) {
        arena_free(&p.arena);
        return false;
    }
    MockState *m = (MockState *)calloc(1, sizeof(MockState));
    if (!m) {
        arena_free(&p.arena);
        return false;
    }
    m->arena = p.arena;
    p.arena.head = NULL;
    m->gen = 1;
    m->dpi_scale = 1.0;
    m->mem_values = 1;
    m->disk_values = 1;
    m->net_values = 1;
    m->search_visible = 1;
    m->text_focused = 0;
    m->svc_highlight_pid = 0;
    g_mock = m;
    if (!build_state(m, root)) {
        tm_mock_free();
        return false;
    }
    rebuild_proc_view(m);
    load_icons(m, icons_dir);
    g_mock_icon_gen++;
    if (g_mock_icon_gen == 0) g_mock_icon_gen = 1;
    return true;
}

bool tm_mock_active(void) {
    return g_mock != NULL;
}

uint64_t tm_mock_gen(void) {
    return g_mock ? g_mock->gen : 0;
}

// ============================================================================
// Public API: getters
// ============================================================================
int64_t tm_mock_get_i64(uint32_t cat, uint32_t a, uint32_t b) {
    MockState *m = g_mock;
    if (!m) return 0;
    switch (cat) {
        // ---- extra UI-state categories ----
        case 500: return 1;
        case 501: return m->sort_col;
        case 502: return m->sort_asc;
        case 503: return m->group_by_type;
        case 504: return m->sel_row;
        case 505: return m->hover_x;
        case 506: return m->hover_y;
        case 507: return m->show_logical_cpu;
        case 508: return m->show_kernel_times;
        case 509: return m->show_values;
        case 510: return m->show_full_user;
        case 511: return m->scroll_pos;
        case 512: return (int64_t)virtual_total(m);
        case 513: return m->accent_rgb & 0xFFFFFF;
        case 514: return m->detail_sel_pid;

        // ---- global categories normally answered by tm_win.c ----
        case TM_I_WIN_MAXIMIZED: return 0;
        case TM_I_WIN_W_PT: return 0;
        case TM_I_WIN_H_PT: return 0;
        case TM_I_RCLICK_SEQ: case TM_I_DBLCLICK_SEQ: case TM_I_SCROLL_WHEEL_SEQ: case TM_I_EXT_TAB_SEQ: return 0;
        case TM_I_RCLICK_X: case TM_I_RCLICK_Y: case TM_I_DBLCLICK_X: case TM_I_DBLCLICK_Y: return -1000;
        case TM_I_MOUSE_X: case TM_I_MOUSE_Y: return -1000;
        case TM_I_SCROLL_WHEEL_DY: case TM_I_EXT_TAB_VAL: case TM_I_EXT_SUB_VAL: return 0;
        case TM_I_ACCENT_RGB: return m->accent_rgb & 0xFFFFFF;
        case TM_I_DARK_MODE: return 1;
        case TM_I_OS_BUILD: return 26200;
        case TM_I_DPI_PERCENT: return 100;
        case TM_I_IS_ELEVATED: return 1;
        case TM_I_ALWAYS_ON_TOP: return 0;
        case TM_I_HOVER_MIN: case TM_I_HOVER_MAX: case TM_I_HOVER_CLOSE: return 0;
        case 30: case 31: case 32: case 33: case 34: case 35: return 0;
        case 400: return 0;
        case TM_I_DETAIL_ROW_IDX: {
            for (uint32_t i = 0; i < m->detail_n; i++) {
                if ((uint64_t)m->details[i].pid == (uint64_t)a) return (int64_t)i;
            }
            return -1;
        }
        case TM_I_SVC_ROW_IDX_PID: {
            for (uint32_t i = 0; i < m->svc_n; i++) {
                if ((uint64_t)m->svcs[i].pid == (uint64_t)a) return (int64_t)i;
            }
            return -1;
        }

        // ---- counts ----
        case TM_I_PROC_ROW_COUNT: return (int64_t)proc_row_count(m);
        case TM_I_PROC_TOTAL: return m->proc_total;
        case TM_I_PROC_APPS_COUNT: return m->proc_apps;
        case TM_I_PROC_BG_COUNT: return m->proc_bg;
        case TM_I_PROC_WIN_COUNT: return m->proc_win;
        case TM_I_DETAIL_COUNT: {
            uint32_t n = m->detail_n;
            if (m->detail_total_override > n) n = m->detail_total_override;
            return (int64_t)n;
        }
        case TM_I_SERVICE_COUNT: {
            uint32_t n = m->svc_n;
            if (m->svc_total_override > n) n = m->svc_total_override;
            return (int64_t)n;
        }
        case TM_I_STARTUP_COUNT: {
            uint32_t n = m->startup_n;
            if (m->startup_total_override > n) n = m->startup_total_override;
            return (int64_t)n;
        }
        case TM_I_USER_ROW_COUNT: {
            uint32_t n = m->user_n;
            if (m->user_total_override > n) n = m->user_total_override;
            return (int64_t)n;
        }
        case TM_I_HISTORY_COUNT: {
            uint32_t n = m->hist_n;
            if (m->hist_total_override > n) n = m->hist_total_override;
            return (int64_t)n;
        }
        case TM_I_DISK_COUNT: return (int64_t)m->disk_count;
        case TM_I_NET_COUNT: return (int64_t)m->net_count;
        case TM_I_GPU_COUNT: return (int64_t)m->gpu_count;
        case TM_I_CPU_LOGICAL_COUNT: return (int64_t)m->cpu_logical;
        case TM_I_CPU_CORE_COUNT: return (int64_t)m->cpu_cores;
        case TM_I_CPU_SOCKET_COUNT: return (int64_t)m->cpu_sockets;
        case TM_I_TOTAL_THREADS: return m->total_threads;
        case TM_I_TOTAL_HANDLES: return m->total_handles;
        case TM_I_ICON_DIRTY_COUNT: return (int64_t)tm_mock_icon_rev(0);
        case TM_I_ICON_REV: return (int64_t)tm_mock_icon_rev(a);

        // ---- processes flattened rows ----
        case TM_I_PROC_ROW: {
            if (a >= m->proc_view_n) return 0;
            const MProcRow *r = &m->procs[m->proc_view[a]];
            switch (b) {
                case 0: return r->kind;
                case 1: return r->pid;
                case 2: return r->child_count;
                case 3: return r->expanded;
                case 4: return r->icon;
                case 5: return r->status_flags;
                case 6: return r->group_id;
                case 7: return r->sec_id;
                case 8: return r->heat[0];
                case 9: return r->heat[1];
                case 10: return r->heat[2];
                case 11: return r->heat[3];
                case 12: return r->heat[4];
                default: return 0;
            }
        }

        // ---- details rows ----
        case TM_I_DETAIL_ROW: {
            if (a >= m->detail_n) return 0;
            const MDetailRow *d = &m->details[a];
            switch (b) {
                case 0: return d->pid;
                case 1: return d->icon;
                case 2: return d->status_code;
                case 3: return d->threads;
                case 4: return d->handles;
                case 5: return d->session;
                case 6: return d->priority;
                default: return 0;
            }
        }

        // ---- services rows ----
        case TM_I_SERVICE_ROW: {
            if (a >= m->svc_n) return 0;
            if (b == 0) return m->svcs[a].pid;
            if (b == 1) return m->svcs[a].running;
            return 0;
        }

        // ---- startup rows ----
        case TM_I_STARTUP_ROW: {
            if (a >= m->startup_n) return 0;
            const MStartupRow *s = &m->startups[a];
            switch (b) {
                case 0: return s->enabled;
                case 1: return s->impact;
                case 2: return s->icon;
                case 3: return s->orig_idx;
                default: return 0;
            }
        }

        // ---- users rows ----
        case TM_I_USER_ROW: {
            if (a >= m->user_n) return 0;
            const MUserRow *u = &m->users[a];
            switch (b) {
                case 0: return u->kind;
                case 1: return u->id;
                case 2: return u->expanded;
                case 3: return u->proc_count;
                case 4: return u->icon;
                default: return 0;
            }
        }

        // ---- app history rows ----
        case TM_I_HISTORY_ROW: {
            if (a >= m->hist_n) return 0;
            const MHistRow *h = &m->hist_rows[a];
            if (b == 0) return h->icon;
            if (b == 1) return h->cpu_heat;
            if (b == 2) return h->net_heat;
            return 0;
        }

        // ---- perf flags ----
        case TM_I_PERF_MEM_SLOTS_USED: return m->mem_slots_used;
        case TM_I_PERF_MEM_SLOTS_TOT: return m->mem_slots_total;
        case TM_I_PERF_CPU_VIRT: return m->cpu_virt ? 1 : 0;
        case TM_I_PERF_DISK_IS_SYS: return table_yes_no(&m->perf_disks, a, 8, a == 0u ? 1 : 0);
        case TM_I_PERF_DISK_IS_PAGE: return table_yes_no(&m->perf_disks, a, 9, a == 0u ? 1 : 0);
        case TM_I_PERF_GPU_TEMP: {
            if (a >= m->gpu_count) return -1;
            return table_lead_int(&m->perf_gpus, a, 6, -1, -273, 1000);
        }
        case TM_I_PERF_GPU_ENG_COUNT: {
            if (a >= m->gpu_count) return 0;
            int64_t cnt = 0;
            for (uint32_t k = 13u; k <= 16u; k++) {
                const char *s = table_cell(&m->perf_gpus, a, k);
                if (s && s[0]) cnt++;
            }
            return cnt;
        }
        case TM_I_AFFINITY_MASK: {
            if (a == 0) return 0;
            MPidOverride *ov = pid_ov_find(m, (int64_t)a, false);
            if (ov && ov->affinity != 0) return (int64_t)ov->affinity;
            return (int64_t)default_affinity(m);
        }
        case TM_I_SYS_AFFINITY_MASK: return (int64_t)default_affinity(m);
        case TM_I_PROC_PRIORITY: {
            if (a == 0) return 3;
            MPidOverride *ov = pid_ov_find(m, (int64_t)a, false);
            if (ov && ov->priority >= 0) return ov->priority;
            return 3;
        }
        case TM_I_WAIT_CHAIN_COUNT: return (int64_t)m->wait_chain_n;
        case TM_I_WAIT_CHAIN_DEADLOCK: return m->wait_deadlock;
        case TM_I_PERF_GRID_OFFSET: return m->grid_offset;
        case TM_I_NET_IS_WIFI: return (a < m->net_count && net_is_wifi(m, a)) ? 1 : 0;
        case TM_I_NET_SIGNAL_BARS: return (a < m->net_count && net_is_wifi(m, a)) ? 4 : 0;
        default: return 0;
    }
}

double tm_mock_get_f64(uint32_t cat, uint32_t a, uint32_t b) {
    MockState *m = g_mock;
    (void)b;
    if (!m) return 0.0;
    switch (cat) {
        case TM_F_CPU_TOTAL: return hist_last(m->hist_cpu);
        case TM_F_CPU_KERNEL: return hist_last(m->hist_cpu_kern);
        case TM_F_CPU_GHZ: return m->cpu_ghz;
        case TM_F_CPU_BASE_GHZ: return m->cpu_base_ghz;
        case TM_F_MEM_PCT:
            if (m->mem_pct_set) return m->mem_pct;
            return hist_last(m->hist_mem);
        case TM_F_MEM_USED_GB: return m->mem_used_gb;
        case TM_F_MEM_TOTAL_GB: return m->mem_total_gb;
        case TM_F_MEM_AVAIL_GB: return m->mem_avail_gb;
        case TM_F_DISK_TOTAL_PCT: {
            double mx = 0.0;
            for (uint32_t i = 0; i < m->hist_disk_n; i++) {
                double v = hist_last(m->hist_disk_act + (size_t)i * TM_HIST_LEN);
                if (v > mx) mx = v;
            }
            return mx;
        }
        case TM_F_DISK_PCT:
            return (a < m->hist_disk_n) ? hist_last(m->hist_disk_act + (size_t)a * TM_HIST_LEN) : 0.0;
        case TM_F_DISK_READ_MBPS:
            return (a < m->hist_disk_n) ? hist_last(m->hist_disk_read + (size_t)a * TM_HIST_LEN) : 0.0;
        case TM_F_DISK_WRITE_MBPS:
            return (a < m->hist_disk_n) ? hist_last(m->hist_disk_write + (size_t)a * TM_HIST_LEN) : 0.0;
        case TM_F_DISK_RESP_MS: return 0.0;
        case TM_F_DISK_XFER_SCALE: return (a < m->disk_count) ? 100.0 : 0.0;
        case TM_F_NET_TOTAL_PCT: return (m->hist_net_n > 0u) ? hist_last(m->hist_net_recv) : 0.0;
        case TM_F_NET_SEND_KBPS:
            return (a < m->hist_net_n) ? hist_last(m->hist_net_send + (size_t)a * TM_HIST_LEN) : 0.0;
        case TM_F_NET_RECV_KBPS:
            return (a < m->hist_net_n) ? hist_last(m->hist_net_recv + (size_t)a * TM_HIST_LEN) : 0.0;
        case TM_F_NET_SCALE_KBPS: return (a < m->net_count) ? 100.0 : 0.0;
        case TM_F_GPU_TOTAL_PCT: return (m->hist_gpu_n > 0u) ? hist_last(m->hist_gpu_util) : 0.0;
        case TM_F_GPU_PCT:
            return (a < m->hist_gpu_n) ? hist_last(m->hist_gpu_util + (size_t)a * TM_HIST_LEN) : 0.0;
        case TM_F_GPU_DED_USED_GB: case TM_F_GPU_DED_TOT_GB:
        case TM_F_GPU_SHR_USED_GB: case TM_F_GPU_SHR_TOT_GB: return 0.0;
        case TM_F_DPI_SCALE: return m->dpi_scale;
        case TM_F_UPTIME_SEC: return m->uptime_sec;
        default: return 0.0;
    }
}

uint64_t tm_mock_get_str(uint32_t cat, uint32_t a, uint32_t b, uint8_t *out, uint64_t cap) {
    MockState *m = g_mock;
    if (!m || !out || cap == 0) return 0;
    switch (cat) {
        case TM_S_HDR_CPU: return copy_utf8_n(m->hdr_cpu, out, cap);
        case TM_S_HDR_MEM: return copy_utf8_n(m->hdr_mem, out, cap);
        case TM_S_HDR_DISK: return copy_utf8_n(m->hdr_disk, out, cap);
        case TM_S_HDR_NET: return copy_utf8_n(m->hdr_net, out, cap);
        case TM_S_HDR_GPU: return copy_utf8_n(m->hdr_gpu, out, cap);
        case TM_S_OS_VERSION: return copy_utf8_n(m->os_ver, out, cap);
        case TM_S_LAST_MSG: return copy_utf8_n(m->last_msg, out, cap);
        case TM_S_BROWSE_RESULT: return copy_utf8_n(m->browse_result, out, cap);
        case TM_S_CPU_BRAND: return copy_utf8_n(m->cpu_brand, out, cap);
        case TM_S_MEM_HEADER_RIGHT: return copy_utf8_n(m->mem_hdr_right, out, cap);
        case TM_S_MEM_TOP_SCALE: return copy_utf8_n(m->mem_top_scale, out, cap);

        case TM_S_PROC_ROW: {
            if (a >= m->proc_view_n || b >= 13u) return 0;
            return copy_utf8_n(m->procs[m->proc_view[a]].str[b], out, cap);
        }
        case TM_S_DETAIL_ROW: {
            if (a >= m->detail_n || b >= 20u) return 0;
            return copy_utf8_n(m->details[a].str[b], out, cap);
        }
        case TM_S_SERVICE_ROW: {
            if (a >= m->svc_n || b >= 5u) return 0;
            return copy_utf8_n(m->svcs[a].str[b], out, cap);
        }
        case TM_S_STARTUP_ROW: {
            if (a >= m->startup_n || b >= 6u) return 0;
            return copy_utf8_n(m->startups[a].str[b], out, cap);
        }
        case TM_S_USER_ROW: {
            if (a >= m->user_n || b >= 9u) return 0;
            return copy_utf8_n(m->users[a].str[b], out, cap);
        }
        case TM_S_HISTORY_ROW: {
            if (a >= m->hist_n || b >= 6u) return 0;
            return copy_utf8_n(m->hist_rows[a].str[b], out, cap);
        }
        case TM_S_PERF_SIDE: {
            if (b >= 3u) return 0;
            for (uint32_t i = 0; i < m->perf_side_n; i++) {
                if (m->perf_sides[i].id == (int64_t)a) return copy_utf8_n(m->perf_sides[i].str[b], out, cap);
            }
            return 0;
        }
        case TM_S_PERF_CPU:
            return (a < m->perf_cpu_n) ? copy_utf8_n(m->perf_cpu[a], out, cap) : 0;
        case TM_S_PERF_MEM:
            return (a < m->perf_mem_n) ? copy_utf8_n(m->perf_mem[a], out, cap) : 0;
        case TM_S_PERF_DISK: return table_get(&m->perf_disks, a, b, out, cap);
        case TM_S_PERF_NET: return table_get(&m->perf_nets, a, b, out, cap);
        case 515: return copy_utf8_n(m->svc_sel_name, out, cap);
        case TM_S_PERF_GPU: return table_get(&m->perf_gpus, a, b, out, cap);
        case TM_S_WAIT_CHAIN:
            return (a < m->wait_chain_n) ? copy_utf8_n(m->wait_chain[a], out, cap) : 0;
        case TM_S_HISTORY_SINCE: return copy_utf8_n(m->hist_since, out, cap);
        case TM_S_BIOS_TIME: return copy_utf8_n(m->bios_time, out, cap);
        case 266u: return 0; // TM_S_COL_LAYOUT: mock always uses default column order
        case 265: {
            if (a == 0u) return 0;
            for (uint32_t i = 0; i < m->svc_n; i++) {
                if ((uint64_t)m->svcs[i].pid == (uint64_t)a && m->svcs[i].str[0] && m->svcs[i].str[0][0]) {
                    return copy_utf8_n(m->svcs[i].str[0], out, cap);
                }
            }
            return 0;
        }
        default: return 0;
    }
}

uint64_t tm_mock_get_f32s(uint32_t cat, uint32_t a, uint32_t b, float *out, uint64_t cap) {
    MockState *m = g_mock;
    if (!m || !out || cap == 0) return 0;
    if (cat == TM_H_MEM_COMP) {
        uint64_t n = cap < 4u ? cap : 4u;
        for (uint64_t i = 0; i < n; i++) out[i] = m->mem_comp[i];
        return n;
    }
    const float *src = NULL;
    switch (cat) {
        case TM_H_CPU_TOTAL: src = m->hist_cpu; break;
        case TM_H_CPU_KERNEL: src = m->hist_cpu_kern; break;
        case TM_H_CPU_CORE:
            if (a < m->hist_core_n) src = m->hist_cores + (size_t)a * TM_HIST_LEN;
            break;
        case TM_H_MEM: src = m->hist_mem; break;
        case TM_H_DISK_ACTIVE:
            if (a < m->hist_disk_n) src = m->hist_disk_act + (size_t)a * TM_HIST_LEN;
            break;
        case TM_H_DISK_READ:
            if (a < m->hist_disk_n) src = m->hist_disk_read + (size_t)a * TM_HIST_LEN;
            break;
        case TM_H_DISK_WRITE:
            if (a < m->hist_disk_n) src = m->hist_disk_write + (size_t)a * TM_HIST_LEN;
            break;
        case TM_H_NET_RECV:
            if (a < m->hist_net_n) src = m->hist_net_recv + (size_t)a * TM_HIST_LEN;
            break;
        case TM_H_NET_SEND:
            if (a < m->hist_net_n) src = m->hist_net_send + (size_t)a * TM_HIST_LEN;
            break;
        case TM_H_GPU_UTIL:
            if (a < m->hist_gpu_n) src = m->hist_gpu_util + (size_t)a * TM_HIST_LEN;
            break;
        case TM_H_GPU_ENG:
            if (a < m->hist_gpu_n && b < 4u) src = m->hist_gpu_eng + ((size_t)a * 4u + b) * TM_HIST_LEN;
            break;
        case TM_H_GPU_DED:
            if (a < m->hist_gpu_n) src = m->hist_gpu_ded + (size_t)a * TM_HIST_LEN;
            break;
        case TM_H_GPU_SHR:
            if (a < m->hist_gpu_n) src = m->hist_gpu_shr + (size_t)a * TM_HIST_LEN;
            break;
        default: return 0;
    }
    if (!src) return 0;
    uint64_t n = cap < (uint64_t)TM_HIST_LEN ? cap : (uint64_t)TM_HIST_LEN;
    memcpy(out, src, (size_t)n * sizeof(float));
    return n;
}

uint64_t tm_mock_get_icon(uint32_t slot, uint8_t *out, uint64_t cap) {
    MockState *m = g_mock;
    if (!m || slot >= TM_ICON_SLOTS) return 0;
    const MIcon *ic = &m->icons[slot];
    if (!ic->px || ic->rev == 0u) return 0;
    uint64_t bytes = (uint64_t)ic->w * (uint64_t)ic->h * 4u;
    if (out && cap >= bytes) memcpy(out, ic->px, (size_t)bytes);
    return (uint64_t)ic->w | ((uint64_t)ic->h << 16) | ((uint64_t)ic->rev << 32);
}

uint32_t tm_mock_icon_rev(uint32_t slot) {
    MockState *m = g_mock;
    if (!m) return 0;
    if (slot == 0u) return g_mock_icon_gen ? g_mock_icon_gen : 1u;
    if (slot >= TM_ICON_SLOTS) return 0;
    return m->icons[slot].rev;
}

// ============================================================================
// Public API: options / search / actions
// ============================================================================
void tm_mock_set_opt(uint32_t key, int64_t val) {
    MockState *m = g_mock;
    if (!m) return;
    switch (key) {
        case TM_OPT_PROC_SORT_COL:
            if (val != m->sort_col) {
                m->sort_col = val;
                rebuild_proc_view(m);
                bump_gen(m);
            }
            break;
        case TM_OPT_PROC_SORT_ASC: {
            int64_t v = val ? 1 : 0;
            if (v != m->sort_asc) {
                m->sort_asc = v;
                rebuild_proc_view(m);
                bump_gen(m);
            }
            break;
        }
        case TM_OPT_GROUP_BY_TYPE: {
            int64_t v = val ? 1 : 0;
            if (v != m->group_by_type) {
                m->group_by_type = v;
                rebuild_proc_view(m);
                bump_gen(m);
            }
            break;
        }
        case TM_OPT_UPDATE_SPEED_MS: m->other_sort[0] = m_clamp_i64(val, 0, 60000); break;
        case TM_OPT_ALWAYS_ON_TOP: break;
        case TM_OPT_DETAIL_SORT_COL: m->other_sort[1] = val; break;
        case TM_OPT_DETAIL_SORT_ASC: m->other_sort[2] = val ? 1 : 0; break;
        case TM_OPT_SVC_SORT_COL: m->other_sort[3] = val; break;
        case TM_OPT_SVC_SORT_ASC: m->other_sort[4] = val ? 1 : 0; break;
        case TM_OPT_STARTUP_SORT_COL: m->other_sort[5] = val; break;
        case TM_OPT_STARTUP_SORT_ASC: m->other_sort[6] = val ? 1 : 0; break;
        case TM_OPT_USER_SORT_COL: m->other_sort[7] = val; break;
        case TM_OPT_USER_SORT_ASC: m->other_sort[8] = val ? 1 : 0; break;
        case TM_OPT_HIST_SORT_COL: m->other_sort[9] = val; break;
        case TM_OPT_HIST_SORT_ASC: break;
        case TM_OPT_ACTIVE_TAB: m->active_tab = m_clamp_i64(val, 0, 7); break;
        case TM_OPT_SEARCH_X: m->opt_search_x = m_clamp_i64(val, -100000, 100000); break;
        case TM_OPT_SEARCH_W: m->opt_search_w = m_clamp_i64(val, 0, 100000); break;
        case TM_OPT_SHOW_FULL_USER: m->show_full_user = val ? 1 : 0; break;
        case TM_OPT_SHOW_ALL_HIST: m->show_all_hist = val ? 1 : 0; break;
        case TM_OPT_MINIMIZE_ON_USE: m->min_on_use = val ? 1 : 0; break;
        case TM_OPT_HIDE_MINIMIZED: m->hide_min = val ? 1 : 0; break;
        case TM_OPT_SHOW_KERNEL_TIMES: m->show_kernel_times = val ? 1 : 0; break;
        case TM_OPT_SHOW_LOGICAL_CPU: m->show_logical_cpu = val ? 1 : 0; break;
        case TM_OPT_PROC_SHOW_VALUES: m->show_values = val ? 0 : 1; break; // opt 28: 0=values, 1=percents
        case 29: m->default_tab = m_clamp_i64(val, 0, 7); break;
        case 30: m->detail_col_mask = (int64_t)(uint32_t)val; break;
        case 31: m->nav_open = val ? 1 : 0; break;
        case TM_OPT_SEARCH_VISIBLE: m->search_visible = val ? 1 : 0; break;
        case TM_OPT_MEM_VALUES: m->mem_values = val ? 1 : 0; break;
        case TM_OPT_DISK_VALUES: m->disk_values = val ? 1 : 0; break;
        case 35: m->freeze = val ? 1 : 0; break;
        case TM_OPT_NET_VALUES: m->net_values = val ? 1 : 0; break;
        case TM_OPT_TEXT_FOCUSED: m->text_focused = val ? 1 : 0; break;
        case TM_OPT_SVC_HIGHLIGHT_PID: m->svc_highlight_pid = val > 0 ? val : 0; break;
        case TM_OPT_PROC_COL_MASK:
        case TM_OPT_HIST_COL_MASK:
        case TM_OPT_STARTUP_COL_MASK:
        case TM_OPT_USER_COL_MASK:
        case TM_OPT_SVC_COL_MASK:
        case TM_OPT_RESIZE_CURSOR:
            break; // UI-only state: accepted as a no-op
        default: break;
    }
}

void tm_mock_set_str(uint32_t key, const uint8_t *s, uint64_t len) {
    MockState *m = g_mock;
    // Column-order strings (2..7) are UI-only; never overwrite the mock search.
    if (key >= TM_STR_COL_ORDER_PROC && key <= TM_STR_COL_ORDER_SVC) return;
    if (!m || key != TM_STR_SEARCH) return;
    char tmp[sizeof(m->search)];
    copy_utf8_into(tmp, sizeof(tmp), s, len > (uint64_t)SIZE_MAX ? (size_t)SIZE_MAX : (size_t)len);
    if (strcmp(tmp, m->search) == 0) return;
    size_t n = strlen(tmp);
    memcpy(m->search, tmp, n + 1u);
    rebuild_proc_view(m);
    bump_gen(m);
}

int64_t tm_mock_action(uint32_t act, uint64_t a, uint64_t b, const uint8_t *text, uint64_t len) {
    MockState *m = g_mock;
    if (!m) return 0;
    switch (act) {
        case TM_ACT_TOGGLE_PROC_GRP: {
            bool found = false;
            for (uint32_t i = 0; i < m->proc_n; i++) {
                if (m->procs[i].kind == 1 && (uint64_t)m->procs[i].group_id == a) {
                    m->procs[i].expanded = m->procs[i].expanded ? 0 : 1;
                    found = true;
                }
            }
            if (found) bump_gen(m);
            return 1;
        }
        case TM_ACT_TOGGLE_USER: {
            bool found = false;
            for (uint32_t i = 0; i < m->user_n; i++) {
                if (m->users[i].kind == 0 && (uint64_t)m->users[i].id == a) {
                    m->users[i].expanded = m->users[i].expanded ? 0 : 1;
                    found = true;
                }
            }
            if (found) bump_gen(m);
            return 1;
        }
        case TM_ACT_COLLAPSE_ALL_GRP:
            for (uint32_t i = 0; i < m->proc_n; i++) {
                if (m->procs[i].kind == 1) m->procs[i].expanded = 0;
            }
            bump_gen(m);
            return 1;
        case TM_ACT_EXPAND_ALL_GRP:
            for (uint32_t i = 0; i < m->proc_n; i++) {
                if (m->procs[i].kind == 1) m->procs[i].expanded = 1;
            }
            bump_gen(m);
            return 1;
        case TM_ACT_FORCE_REFRESH:
            bump_gen(m);
            return 1;
        case M_ACT_END_GROUP:
            bump_gen(m);
            return a ? 1 : 0;
        case TM_ACT_END_TASK:
        case TM_ACT_END_TREE:
        case TM_ACT_RESTART_PROC:
            bump_gen(m);
            return a ? 1 : 0;
        case TM_ACT_EFFICIENCY: {
            if (a == 0) return 0;
            int64_t flags;
            for (uint32_t i = 0; i < m->proc_n; i++) {
                if ((uint64_t)m->procs[i].pid == a) {
                    flags = m->procs[i].status_flags;
                    flags = b ? (flags | 1) : (flags & ~1);
                    m->procs[i].status_flags = m_clamp_i64(flags, 0, 0xFFFF);
                }
            }
            bump_gen(m);
            return 1;
        }
        case TM_ACT_TOGGLE_EFF_GRP: {
            if (a == 0) return 0;
            int64_t enable = -1;
            for (uint32_t i = 0; i < m->proc_n; i++) {
                if (m->procs[i].kind == 1 && (uint64_t)m->procs[i].group_id == a) {
                    enable = (m->procs[i].status_flags & 1) ? 0 : 1;
                    break;
                }
            }
            if (enable < 0) return 0;
            for (uint32_t i = 0; i < m->proc_n; i++) {
                if ((uint64_t)m->procs[i].group_id == a ||
                    (uint64_t)m->procs[i].pid == a) {
                    int64_t flags = m->procs[i].status_flags;
                    flags = enable ? (flags | 1) : (flags & ~1);
                    m->procs[i].status_flags = m_clamp_i64(flags, 0, 0xFFFF);
                }
            }
            bump_gen(m);
            return 1;
        }
        case TM_ACT_PRIORITY: {
            if (a == 0 || b > 5) return 0;
            MPidOverride *ov = pid_ov_find(m, (int64_t)a, true);
            if (!ov) return 0;
            ov->priority = (int64_t)b;
            bump_gen(m);
            return 1;
        }
        case TM_ACT_AFFINITY: {
            if (a == 0 || b == 0) return 0;
            MPidOverride *ov = pid_ov_find(m, (int64_t)a, true);
            if (!ov) return 0;
            ov->affinity = b;
            bump_gen(m);
            return 1;
        }
        case TM_ACT_SUSPEND:
        case TM_ACT_RESUME: {
            if (a == 0) return 0;
            for (uint32_t i = 0; i < m->proc_n; i++) {
                if ((uint64_t)m->procs[i].pid == a) {
                    int64_t flags = m->procs[i].status_flags;
                    flags = (act == TM_ACT_SUSPEND) ? (flags | 2) : (flags & ~2);
                    m->procs[i].status_flags = m_clamp_i64(flags, 0, 0xFFFF);
                }
            }
            bump_gen(m);
            return 1;
        }
        case TM_ACT_OPEN_LOCATION:
        case TM_ACT_PROPERTIES:
        case TM_ACT_SEARCH_ONLINE:
        case TM_ACT_WAIT_CHAIN:
        case TM_ACT_SVC_START:
        case TM_ACT_SVC_STOP:
        case TM_ACT_SVC_RESTART: {
            if (act == TM_ACT_OPEN_LOCATION || act == TM_ACT_PROPERTIES) return 1;
            if (act == TM_ACT_SEARCH_ONLINE) return 1;
            if (act == TM_ACT_WAIT_CHAIN) {
                bump_gen(m);
                return 1;
            }
            char name[256];
            copy_utf8_into(name, sizeof(name), text, len > (uint64_t)SIZE_MAX ? (size_t)SIZE_MAX : (size_t)len);
            if (!name[0]) return 0;
            bool found = false;
            for (uint32_t i = 0; i < m->svc_n; i++) {
                if (m->svcs[i].str[0] && str_icmp(m->svcs[i].str[0], name) == 0) {
                    int64_t running = (act == TM_ACT_SVC_STOP) ? 0 : 1;
                    m->svcs[i].running = running;
                    m->svcs[i].str[3] = running ? "Running" : "Stopped";
                    found = true;
                }
            }
            if (!found) return 0;
            bump_gen(m);
            return 1;
        }
        case TM_ACT_CREATE_DUMP: {
            static const char msg[] = "Dump file created: C:\\Users\\Public\\mock.dmp";
            (void)copy_utf8_into(m->last_msg, sizeof(m->last_msg), (const uint8_t *)msg, sizeof(msg) - 1u);
            bump_gen(m);
            return 1;
        }
        case TM_ACT_RUN_NEW_TASK: {
            char cmd[256];
            copy_utf8_into(cmd, sizeof(cmd), text, len > (uint64_t)SIZE_MAX ? (size_t)SIZE_MAX : (size_t)len);
            return cmd[0] ? 1 : 0;
        }
        case TM_ACT_BROWSE_FILE: {
            static const char path[] = "C:\\Windows\\System32\\notepad.exe";
            (void)copy_utf8_into(m->browse_result, sizeof(m->browse_result), (const uint8_t *)path, sizeof(path) - 1u);
            bump_gen(m);
            return 1;
        }
        case TM_ACT_OPEN_SERVICES_MSC:
        case TM_ACT_OPEN_RESMON:
        case TM_ACT_STARTUP_OPEN_LOC:
        case TM_ACT_USER_DISCONNECT:
        case TM_ACT_USER_LOGOFF:
        case TM_ACT_COPY_PERF:
        case M_ACT_SWITCH_TO:
            return 1;
        case TM_ACT_ENSURE_SVCS_GOTO:
        case M_ACT_GOTO_SVC: {
            int64_t cnt = 0;
            for (uint32_t i = 0; i < m->svc_n; i++) {
                if ((uint64_t)m->svcs[i].pid == a) cnt++;
            }
            return cnt;
        }
        case TM_ACT_STARTUP_PROPS:
        case TM_ACT_MANAGE_USERS:
        case TM_ACT_OPEN_PERFMON:
        case TM_ACT_OPEN_FEEDBACK:
        case TM_ACT_PROC_WIN_CMD:
        case TM_ACT_USER_CONNECT:
        case TM_ACT_USER_SEND_MSG:
        case TM_ACT_COPY_TEXT:
        case TM_ACT_OPEN_WIN_SETTINGS:
        case TM_ACT_OPEN_HELP:
            return 1;
        case TM_ACT_LIVE_KERNEL_DUMP: {
            static const char msg[] = "Mock live kernel dump saved";
            (void)copy_utf8_into(m->last_msg, sizeof(m->last_msg), (const uint8_t *)msg, sizeof(msg) - 1u);
            bump_gen(m);
            return 1;
        }
        case TM_ACT_SVC_PAUSE:
        case TM_ACT_SVC_RESUME: {
            char name[256];
            copy_utf8_into(name, sizeof(name), text, len > (uint64_t)SIZE_MAX ? (size_t)SIZE_MAX : (size_t)len);
            bool found = false;
            if (name[0]) {
                for (uint32_t i = 0; i < m->svc_n; i++) {
                    if (m->svcs[i].str[0] && str_icmp(m->svcs[i].str[0], name) == 0) {
                        int64_t st = (act == TM_ACT_SVC_PAUSE) ? 2 : 1;
                        m->svcs[i].running = st;
                        m->svcs[i].str[3] = svc_status_label(st);
                        found = true;
                    }
                }
            }
            if (found) bump_gen(m);
            return 1;
        }
        case TM_ACT_STARTUP_TOGGLE: {
            for (uint32_t i = 0; i < m->startup_n; i++) {
                if ((uint64_t)m->startups[i].orig_idx == a) {
                    m->startups[i].enabled = m->startups[i].enabled ? 0 : 1;
                    m->startups[i].str[2] = m->startups[i].enabled ? "Enabled" : "Disabled";
                    bump_gen(m);
                    return 1;
                }
            }
            return 0;
        }
        case TM_ACT_HISTORY_DELETE:
            m->hist_n = 0;
            m->hist_total_override = 0;
            m->hist_since = "";
            bump_gen(m);
            return 1;
        case TM_ACT_WIN_MIN:
        case TM_ACT_WIN_MAX:
        case TM_ACT_WIN_CLOSE:
            return 0; // handled by tm_win.c before reaching the mock
        default:
            return 0;
    }
}