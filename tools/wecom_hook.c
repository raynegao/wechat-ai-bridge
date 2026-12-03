/*
 * wecom_hook.c — DYLD_INSERT_LIBRARIES 钩子：拦截 CommonCrypto 的 MD5/AES 调用，
 * 捕获企业微信 legacy wxSQLite3 库的 raw key（KDF MD5 输入的前 16 字节）。
 *
 * 编译:
 *   cc -dynamiclib -arch arm64 -o wecom_hook.dylib wecom_hook.c
 * 用法:
 *   DYLD_INSERT_LIBRARIES=<容器内路径>/wecom_hook.dylib \
 *     /Applications/企业微信.app/Contents/MacOS/企业微信
 *
 * interpose 语义(Apple dyld): 表内 replacee 槽在 dyld 处理后被改写为
 * 原符号真实地址, 构造器里从 interposers[i].replacee 取原函数指针。
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <time.h>
#include <sys/types.h>
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonCryptor.h>

#define LOG_PATHS 3
static int log_fd[LOG_PATHS] = {-1, -1, -1};
static pid_t mypid = 0;

static const char *log_paths[LOG_PATHS] = {
    "/Users/rayne/Library/Containers/com.tencent.WeWorkMac/Data/hook/wecom_hook.log",
    "/tmp/wecom_hook.log",
    "/Users/rayne/tmp/wecom_hook.log",
};

typedef unsigned char *(*orig_CC_MD5_t)(const void *, CC_LONG, unsigned char *);
typedef int (*orig_CC_MD5_Init_t)(CC_MD5_CTX *);
typedef int (*orig_CC_MD5_Update_t)(CC_MD5_CTX *, const void *, CC_LONG);
typedef int (*orig_CC_MD5_Final_t)(unsigned char *, CC_MD5_CTX *);
typedef CCCryptorRef (*orig_CCCryptorCreateWithMode_t)(
    CCOperation, CCMode, CCAlgorithm, CCPadding, const void *, const void *,
    size_t, const void *, size_t, int, CCOptions);
typedef CCCryptorStatus (*orig_CCCryptorUpdate_t)(
    CCCryptorRef, const void *, size_t, void *, size_t, size_t *);
typedef CCCryptorStatus (*orig_CCCrypt_t)(
    CCOperation, CCAlgorithm, CCOptions, const void *, size_t, const void *,
    const void *, size_t, void *, size_t, size_t *);

static orig_CC_MD5_t real_CC_MD5 = NULL;
static orig_CC_MD5_Init_t real_CC_MD5_Init = NULL;
static orig_CC_MD5_Update_t real_CC_MD5_Update = NULL;
static orig_CC_MD5_Final_t real_CC_MD5_Final = NULL;
static orig_CCCryptorCreateWithMode_t real_CCCryptorCreateWithMode = NULL;
static orig_CCCryptorUpdate_t real_CCCryptorUpdate = NULL;
static orig_CCCrypt_t real_CCCrypt = NULL;

static void hlog(const char *fmt, ...) {
    char buf[1024];
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    int n = snprintf(buf, sizeof(buf), "[%lld.%06ld pid=%d] ",
                     (long long)ts.tv_sec, ts.tv_nsec / 1000, (int)mypid);
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(buf + n, sizeof(buf) - n, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof(buf) - 1) n = sizeof(buf) - 1;
    buf[n++] = '\n';
    for (int i = 0; i < LOG_PATHS; i++)
        if (log_fd[i] >= 0) write(log_fd[i], buf, n);
}

static void hexdump(const void *p, size_t len, char *out, size_t cap) {
    const unsigned char *b = p;
    size_t want = len < 48 ? len : 48;
    if (want * 2 + 1 > cap) want = (cap - 1) / 2;
    for (size_t i = 0; i < want; i++)
        snprintf(out + i * 2, 3, "%02x", b[i]);
    out[want * 2] = 0;
}

/* ---------- 钩子实现(函数名必须与系统符号不同) ---------- */
unsigned char *hook_CC_MD5(const void *data, CC_LONG len, unsigned char *md) {
    char hx[128], out[40];
    hexdump(data, len, hx, sizeof(hx));
    unsigned char *r = real_CC_MD5(data, len, md);
    if (r) hexdump(r, 16, out, sizeof(out));
    hlog("CC_MD5 len=%u in=%s out=%s", (unsigned)len, hx, r ? out : "-");
    return r;
}

int hook_CC_MD5_Init(CC_MD5_CTX *c) { return real_CC_MD5_Init(c); }

int hook_CC_MD5_Update(CC_MD5_CTX *c, const void *data, CC_LONG len) {
    char hx[128];
    hexdump(data, len, hx, sizeof(hx));
    hlog("CC_MD5_Update len=%u in=%s", (unsigned)len, hx);
    return real_CC_MD5_Update(c, data, len);
}

int hook_CC_MD5_Final(unsigned char *md, CC_MD5_CTX *c) {
    char out[40];
    int r = real_CC_MD5_Final(md, c);
    hexdump(md, 16, out, sizeof(out));
    hlog("CC_MD5_Final out=%s", out);
    return r;
}

CCCryptorRef hook_CCCryptorCreateWithMode(
    CCOperation op, CCMode mode, CCAlgorithm alg, CCPadding padding,
    const void *iv, const void *key, size_t keyLength,
    const void *tweak, size_t tweakLength, int numRounds, CCOptions options) {
    char kx[128], ix[40];
    hexdump(key, keyLength, kx, sizeof(kx));
    if (iv) hexdump(iv, 16, ix, sizeof(ix));
    hlog("CCCryptorCreateWithMode op=%u mode=%u alg=%u pad=%u keylen=%zu key=%s iv=%s",
         op, mode, alg, padding, keyLength, kx, iv ? ix : "-");
    return real_CCCryptorCreateWithMode(op, mode, alg, padding, iv, key, keyLength,
                                        tweak, tweakLength, numRounds, options);
}

CCCryptorStatus hook_CCCryptorUpdate(CCCryptorRef ref, const void *dataIn,
                                     size_t dataInLength, void *dataOut,
                                     size_t dataOutAvailable, size_t *dataOutMoved) {
    hlog("CCCryptorUpdate in=%zu out_avail=%zu", dataInLength, dataOutAvailable);
    return real_CCCryptorUpdate(ref, dataIn, dataInLength, dataOut, dataOutAvailable,
                                dataOutMoved);
}

CCCryptorStatus hook_CCCrypt(CCOperation op, CCAlgorithm alg, CCOptions options,
                             const void *key, size_t keyLength, const void *iv,
                             const void *dataIn, size_t dataInLength, void *dataOut,
                             size_t dataOutAvailable, size_t *dataOutMoved) {
    char kx[128], ix[40];
    hexdump(key, keyLength, kx, sizeof(kx));
    if (iv) hexdump(iv, 16, ix, sizeof(ix));
    hlog("CCCrypt op=%u alg=%u keylen=%zu key=%s iv=%s in=%zu",
         op, alg, keyLength, kx, iv ? ix : "-", dataInLength);
    return real_CCCrypt(op, alg, options, key, keyLength, iv, dataIn, dataInLength,
                        dataOut, dataOutAvailable, dataOutMoved);
}

/* ---------- dyld interpose ---------- */
typedef struct { const void *replacement; const void *replacee; } interpose_t;

__attribute__((used)) static const interpose_t interposers[]
    __attribute__((section("__DATA,__interpose"))) = {
    { (const void *)hook_CC_MD5, (const void *)CC_MD5 },
    { (const void *)hook_CC_MD5_Init, (const void *)CC_MD5_Init },
    { (const void *)hook_CC_MD5_Update, (const void *)CC_MD5_Update },
    { (const void *)hook_CC_MD5_Final, (const void *)CC_MD5_Final },
    { (const void *)hook_CCCryptorCreateWithMode, (const void *)CCCryptorCreateWithMode },
    { (const void *)hook_CCCryptorUpdate, (const void *)CCCryptorUpdate },
    { (const void *)hook_CCCrypt, (const void *)CCCrypt },
};

__attribute__((constructor))
static void hook_init(void) {
    mypid = getpid();
    const char *e = getenv("DYLD_INSERT_LIBRARIES");
    write(2, "HOOKCTOR ", 9);
    write(2, e ? e : "NULL", e ? strlen(e) : 4);
    write(2, "\n", 1);
    for (int i = 0; i < LOG_PATHS; i++) {
        log_fd[i] = open(log_paths[i], O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    /* dyld 处理完 interpose 后, replacee 槽已指向原实现 */
    real_CC_MD5 = (orig_CC_MD5_t)interposers[0].replacee;
    real_CC_MD5_Init = (orig_CC_MD5_Init_t)interposers[1].replacee;
    real_CC_MD5_Update = (orig_CC_MD5_Update_t)interposers[2].replacee;
    real_CC_MD5_Final = (orig_CC_MD5_Final_t)interposers[3].replacee;
    real_CCCryptorCreateWithMode = (orig_CCCryptorCreateWithMode_t)interposers[4].replacee;
    real_CCCryptorUpdate = (orig_CCCryptorUpdate_t)interposers[5].replacee;
    real_CCCrypt = (orig_CCCrypt_t)interposers[6].replacee;
    hlog("=== hook loaded ===");
}
