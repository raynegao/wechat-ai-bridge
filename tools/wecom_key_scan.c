/* wecom_key_scan.c — 企业微信 macOS 进程内存穷举扫描 16B raw key
 *
 * 原理: wxSQLite3 AES-128-CBC, page_key = MD5(key + LE32(page_no) + "sAlT"),
 *       IV = MD5(LCG initkey)。对 page1: 解密前 data[16:24]=data[8:16](salt),
 *       密文块 ct0 = salt(8B) || disk[24:32](8B)。
 *       快滤: AES128_D(page_key, ct0)[0:8] == fragment XOR IV[0:8]。
 *
 * 用法: sudo ./wecom_key_scan --pid <pid> --db <message.db> [--step 16|8|4|1]
 *         [--passes N] [--sleep N] [--shared] [--ro] [--threads N] [--selftest]
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <signal.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>

/* ---------------- MD5 (RFC 1321, 简化一次性接口) ---------------- */
typedef struct { uint32_t a, b, c, d; } md5_state;
static const uint32_t md5_K[64] = {
  0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
  0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
  0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
  0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
  0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
  0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
  0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
  0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391 };
static const uint8_t md5_S[64] = {
  7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
  5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
  4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
  6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21 };
#define ROL(x,n) (((x)<<(n))|((x)>>(32-(n))))
static void md5_block(md5_state *s, const uint8_t *p) {
  uint32_t M[16], A=s->a, B=s->b, C=s->c, D=s->d; int i;
  for (i=0;i<16;i++) M[i]=(uint32_t)p[i*4]|((uint32_t)p[i*4+1]<<8)|((uint32_t)p[i*4+2]<<16)|((uint32_t)p[i*4+3]<<24);
  for (i=0;i<64;i++) {
    uint32_t F; int g;
    if (i<16)      { F=(B&C)|(~B&D); g=i; }
    else if (i<32) { F=(D&B)|(~D&C); g=(5*i+1)&15; }
    else if (i<48) { F=B^C^D; g=(3*i+5)&15; }
    else           { F=C^(B|~D); g=(7*i)&15; }
    F += A + md5_K[i] + M[g]; A=D; D=C; C=B; B += ROL(F, md5_S[i]);
  }
  s->a+=A; s->b+=B; s->c+=C; s->d+=D;
}
static void md5_bytes(const uint8_t *data, size_t len, uint8_t out[16]) {
  md5_state s; uint64_t bits; uint8_t buf[128]; size_t used, n, i;
  s.a=0x67452301; s.b=0xefcdab89; s.c=0x98badcfe; s.d=0x10325476;
  bits = (uint64_t)len * 8;
  while (len >= 64) { md5_block(&s, data); data += 64; len -= 64; }
  used = len;
  n = (used < 56) ? (size_t)(56 - used) : (size_t)(120 - used);
  memset(buf, 0, sizeof buf);
  if (used) memcpy(buf, data, used);
  buf[used] = 0x80;
  for (i = 0; i < 8; i++) buf[used + n + i] = (uint8_t)(bits >> (8*i));
  size_t total = used + n + 8;
  md5_block(&s, buf);
  if (total > 64) md5_block(&s, buf + 64);
  { uint32_t st[4] = {s.a, s.b, s.c, s.d};
    for (i=0;i<4;i++) for (int j=0;j<4;j++) out[i*4+j] = (uint8_t)(st[i]>>(8*j)); }
}
#undef ROL

/* ---------------- AES-128 ---------------- */
static const uint8_t aes_sbox[256] = {
0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16 };
static const uint8_t aes_invsbox[256] = {
0x52,0x09,0x6a,0xd5,0x30,0x36,0xa5,0x38,0xbf,0x40,0xa3,0x9e,0x81,0xf3,0xd7,0xfb,
0x7c,0xe3,0x39,0x82,0x9b,0x2f,0xff,0x87,0x34,0x8e,0x43,0x44,0xc4,0xde,0xe9,0xcb,
0x54,0x7b,0x94,0x32,0xa6,0xc2,0x23,0x3d,0xee,0x4c,0x95,0x0b,0x42,0xfa,0xc3,0x4e,
0x08,0x2e,0xa1,0x66,0x28,0xd9,0x24,0xb2,0x76,0x5b,0xa2,0x49,0x6d,0x8b,0xd1,0x25,
0x72,0xf8,0xf6,0x64,0x86,0x68,0x98,0x16,0xd4,0xa4,0x5c,0xcc,0x5d,0x65,0xb6,0x92,
0x6c,0x70,0x48,0x50,0xfd,0xed,0xb9,0xda,0x5e,0x15,0x46,0x57,0xa7,0x8d,0x9d,0x84,
0x90,0xd8,0xab,0x00,0x8c,0xbc,0xd3,0x0a,0xf7,0xe4,0x58,0x05,0xb8,0xb3,0x45,0x06,
0xd0,0x2c,0x1e,0x8f,0xca,0x3f,0x0f,0x02,0xc1,0xaf,0xbd,0x03,0x01,0x13,0x8a,0x6b,
0x3a,0x91,0x11,0x41,0x4f,0x67,0xdc,0xea,0x97,0xf2,0xcf,0xce,0xf0,0xb4,0xe6,0x73,
0x96,0xac,0x74,0x22,0xe7,0xad,0x35,0x85,0xe2,0xf9,0x37,0xe8,0x1c,0x75,0xdf,0x6e,
0x47,0xf1,0x1a,0x71,0x1d,0x29,0xc5,0x89,0x6f,0xb7,0x62,0x0e,0xaa,0x18,0xbe,0x1b,
0xfc,0x56,0x3e,0x4b,0xc6,0xd2,0x79,0x20,0x9a,0xdb,0xc0,0xfe,0x78,0xcd,0x5a,0xf4,
0x1f,0xdd,0xa8,0x33,0x88,0x07,0xc7,0x31,0xb1,0x12,0x10,0x59,0x27,0x80,0xec,0x5f,
0x60,0x51,0x7f,0xa9,0x19,0xb5,0x4a,0x0d,0x2d,0xe5,0x7a,0x9f,0x93,0xc9,0x9c,0xef,
0xa0,0xe0,0x3b,0x4d,0xae,0x2a,0xf5,0xb0,0xc8,0xeb,0xbb,0x3c,0x83,0x53,0x99,0x61,
0x17,0x2b,0x04,0x7e,0xba,0x77,0xd6,0x26,0xe1,0x69,0x14,0x63,0x55,0x21,0x0c,0x7d };
static const uint8_t aes_rcon[11] = {0,1,2,4,8,16,32,64,128,27,54};
static void aes128_expand_key(uint8_t ek[176], const uint8_t key[16]) {
  int i;
  memcpy(ek, key, 16);
  for (i = 1; i <= 10; i++) {
    uint8_t *prev = ek + (i-1)*16, *cur = ek + i*16, t[4];
    t[0]=prev[13]; t[1]=prev[14]; t[2]=prev[15]; t[3]=prev[12];
    t[0]=aes_sbox[t[0]]; t[1]=aes_sbox[t[1]]; t[2]=aes_sbox[t[2]]; t[3]=aes_sbox[t[3]];
    t[0]^=aes_rcon[i];
    for (int j=0;j<4;j++) cur[j] = prev[j] ^ t[j];
    for (int j=4;j<16;j++) cur[j] = prev[j] ^ cur[j-4];
  }
}
static uint8_t gf_mul2(uint8_t x) { return (uint8_t)((x<<1) ^ ((x>>7) ? 0x1b : 0)); }
static uint8_t gf_mul9(uint8_t x) { uint8_t a=gf_mul2(x); return gf_mul2(gf_mul2(a)) ^ x; }               /* 8+1 */
static uint8_t gf_mul11(uint8_t x){ uint8_t a=gf_mul2(x); return gf_mul2(gf_mul2(a)) ^ a ^ x; }          /* 8+2+1 */
static uint8_t gf_mul13(uint8_t x){ uint8_t a=gf_mul2(x); return gf_mul2(gf_mul2(a)) ^ gf_mul2(a) ^ x; } /* 8+4+1 */
static uint8_t gf_mul14(uint8_t x){ uint8_t a=gf_mul2(x); return gf_mul2(gf_mul2(a)) ^ gf_mul2(a) ^ a; } /* 8+4+2 */
static void inv_mix_column(uint8_t *c) {
  uint8_t a0=c[0],a1=c[1],a2=c[2],a3=c[3];
  c[0]=gf_mul14(a0)^gf_mul11(a1)^gf_mul13(a2)^gf_mul9(a3);
  c[1]=gf_mul9(a0)^gf_mul14(a1)^gf_mul11(a2)^gf_mul13(a3);
  c[2]=gf_mul13(a0)^gf_mul9(a1)^gf_mul14(a2)^gf_mul11(a3);
  c[3]=gf_mul11(a0)^gf_mul13(a1)^gf_mul9(a2)^gf_mul14(a3);
}
static void aes128_dec_block(uint8_t out[16], const uint8_t ek[176], const uint8_t in[16]) {
  uint8_t st[16], dk[176]; int r, i;
  memcpy(dk, ek + 160, 16);
  for (r = 1; r <= 9; r++) {
    memcpy(dk + r*16, ek + (10-r)*16, 16);
    for (i = 0; i < 4; i++) inv_mix_column(dk + r*16 + i*4);
  }
  memcpy(dk + 160, ek, 16);
  memcpy(st, in, 16);
  for (i = 0; i < 16; i++) st[i] ^= dk[i];
  for (r = 1; r <= 9; r++) {
    uint8_t t;
    for (i = 0; i < 16; i++) st[i] = aes_invsbox[st[i]];
    t=st[1]; st[1]=st[13]; st[13]=st[9]; st[9]=st[5]; st[5]=t;
    t=st[2]; st[2]=st[10]; st[10]=t; t=st[6]; st[6]=st[14]; st[14]=t;
    t=st[3]; st[3]=st[7]; st[7]=st[11]; st[11]=st[15]; st[15]=t;
    for (i = 0; i < 4; i++) inv_mix_column(st + i*4);
    for (i = 0; i < 16; i++) st[i] ^= dk[r*16+i];
  }
  for (i = 0; i < 16; i++) st[i] = aes_invsbox[st[i]];
  { uint8_t t;
    t=st[1]; st[1]=st[13]; st[13]=st[9]; st[9]=st[5]; st[5]=t;
    t=st[2]; st[2]=st[10]; st[10]=t; t=st[6]; st[6]=st[14]; st[14]=t;
    t=st[3]; st[3]=st[7]; st[7]=st[11]; st[11]=st[15]; st[15]=t;
  }
  for (i = 0; i < 16; i++) st[i] ^= dk[160+i];
  memcpy(out, st, 16);
}

/* ---------------- LCG IV (与 wecom_decrypt.py 一致) ---------------- */
static uint32_t modmult(uint32_t s) {
  const uint32_t a = 52774, b = 40692, c = 3791, m = 2147483399;
  uint32_t q = s / a;
  int64_t r = (int64_t)b * (s - a * q) - (int64_t)c * q;
  if (r < 0) r += m;
  return (uint32_t)r;
}

/* ---------------- 全局扫描状态 ---------------- */
static volatile int g_stop = 0;
static pthread_mutex_t g_io_mutex = PTHREAD_MUTEX_INITIALIZER;
static int g_hits = 0;

typedef struct {
  mach_vm_address_t addr;
  mach_vm_size_t    size;
} region_t;

typedef struct {
  region_t *regions;
  size_t    n_regions;
  size_t    next;
  pthread_mutex_t queue_mutex;
  mach_port_t task;
  uint8_t    ct0[16];
  uint8_t    target[8];
  int        step;
} scan_arg_t;

static void handle_sigint(int sig) { (void)sig; g_stop = 1; }

static int is_zero_chunk(const uint8_t *p, size_t n) {
  size_t i;
  for (i = 0; i + 8 <= n; i += 4096) {
    uint64_t v; memcpy(&v, p + i, 8);
    if (v != 0) return 0;
  }
  return 1;
}

static void report_hit(mach_vm_address_t va, const uint8_t key[16]) {
  pthread_mutex_lock(&g_io_mutex);
  printf("HIT va=0x%llx key=", (unsigned long long)va);
  for (int i = 0; i < 16; i++) printf("%02x", key[i]);
  printf("\n"); fflush(stdout);
  g_hits++;
  pthread_mutex_unlock(&g_io_mutex);
}

static void scan_chunk(scan_arg_t *sa, mach_vm_address_t base, const uint8_t *buf, size_t n) {
  uint8_t page_key[16], ek[176], pt[16], cand_input[24];
  memcpy(cand_input + 16, "\x01\x00\x00\x00sAlT", 8);
  size_t i;
  for (i = 0; i + 16 <= n; i += (size_t)sa->step) {
    const uint8_t *cand = buf + i;
    if (cand[0] == 0 && memcmp(cand, cand + 1, 15) == 0) continue; /* 全零候选 */
    memcpy(cand_input, cand, 16);
    md5_bytes(cand_input, 24, page_key);
    aes128_expand_key(ek, page_key);
    aes128_dec_block(pt, ek, sa->ct0);
    if (memcmp(pt, sa->target, 8) == 0) report_hit(base + i, cand);
    if (g_stop) return;
  }
}

static void *worker(void *arg) {
  scan_arg_t *sa = (scan_arg_t *)arg;
  uint8_t *buf = malloc(8u * 1024 * 1024);
  if (!buf) return NULL;
  for (;;) {
    region_t reg;
    pthread_mutex_lock(&sa->queue_mutex);
    if (sa->next >= sa->n_regions) { pthread_mutex_unlock(&sa->queue_mutex); break; }
    reg = sa->regions[sa->next++];
    pthread_mutex_unlock(&sa->queue_mutex);
    mach_vm_address_t off = 0;
    while (off < reg.size && !g_stop) {
      mach_vm_size_t want = reg.size - off;
      if (want > 8u * 1024 * 1024) want = 8u * 1024 * 1024;
      mach_vm_size_t got = 0;
      kern_return_t kr = mach_vm_read_overwrite(sa->task, reg.addr + off, want,
                                                (mach_vm_address_t)buf, &got);
      if (kr == KERN_SUCCESS && got > 0 && !is_zero_chunk(buf, got))
        scan_chunk(sa, reg.addr + off, buf, got);
      off += want;
    }
  }
  free(buf);
  return NULL;
}

static int collect_regions(mach_port_t task, region_t **out, size_t *out_n, int want_w, int want_shared) {
  mach_vm_address_t addr = 0;
  int depth = 0;
  size_t cap = 4096, n = 0;
  region_t *regs = malloc(cap * sizeof(region_t));
  if (!regs) return -1;
  while (1) {
    mach_vm_size_t size = 0;
    vm_region_submap_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    kern_return_t kr = mach_vm_region_recurse(task, &addr, &size, &depth,
                                              (vm_region_recurse_info_t)&info, &count);
    if (kr != KERN_SUCCESS) break;
    int is_shared = (info.share_mode == SM_SHARED || info.share_mode == SM_TRUESHARED ||
                     info.share_mode == SM_SHARED_ALIASED);
    int prot = info.protection;
    int ok = (prot & VM_PROT_READ) && (!want_w || (prot & VM_PROT_WRITE));
    if (ok && (want_shared || !is_shared) && size >= 16) {
      if (n == cap) { cap *= 2; regs = realloc(regs, cap * sizeof(region_t)); }
      regs[n].addr = addr; regs[n].size = size; n++;
    }
    addr += size;
    if (addr == 0) break;
  }
  *out = regs; *out_n = n;
  return 0;
}

static int selftest(void) {
  /* 与 Python Crypto 交叉验证: key=0..15, in=反序, 已知 AES-128 结果 */
  uint8_t key[16], in[16], ek[176], out[16];
  for (int i = 0; i < 16; i++) { key[i] = (uint8_t)i; in[i] = (uint8_t)(15 - i); }
  aes128_expand_key(ek, key);
  aes128_dec_block(out, ek, in);
  /* 用 加密 验证: enc(dec(x))==x 需实现加密… 改为打印前8B 供人工/脚本比对 */
  printf("selftest dec 前8字节: ");
  for (int i = 0; i < 8; i++) printf("%02x", out[i]);
  printf("\n");
  return 0;
}

int main(int argc, char **argv) {
  int pid = 0, step = 16, passes = 1, sleep_sec = 0, threads = 0, want_shared = 0, want_w = 1, verbose = 0;
  const char *db_path = NULL;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--pid") && i+1 < argc) pid = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--db") && i+1 < argc) db_path = argv[++i];
    else if (!strcmp(argv[i], "--step") && i+1 < argc) step = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--passes") && i+1 < argc) passes = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--sleep") && i+1 < argc) sleep_sec = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--threads") && i+1 < argc) threads = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--shared")) want_shared = 1;
    else if (!strcmp(argv[i], "--ro")) want_w = 0;
    else if (!strcmp(argv[i], "--selftest")) return selftest();
    else if (!strcmp(argv[i], "-v")) verbose = 1;
  }
  if (!pid || !db_path) {
    fprintf(stderr, "用法: %s --pid <pid> --db <message.db> [--step 16] [--passes N] [--sleep N] [--threads N] [--shared] [--ro]\n", argv[0]);
    return 2;
  }
  if (threads <= 0) threads = (int)sysconf(_SC_NPROCESSORS_ONLN);
  if (threads > 64) threads = 64;

  FILE *f = fopen(db_path, "rb");
  if (!f) { perror("fopen db"); return 1; }
  uint8_t page[4096];
  if (fread(page, 1, 4096, f) < 4096) { fprintf(stderr, "db 太小\n"); return 1; }
  fclose(f);
  uint8_t salt[8], fragment[8], iv[16], initkey[16];
  memcpy(salt, page + 8, 8);
  memcpy(fragment, page + 16, 8);
  uint32_t z = 2;
  for (int i = 0; i < 4; i++) {
    z = modmult(z);
    initkey[i*4]   = (uint8_t)z; initkey[i*4+1] = (uint8_t)(z>>8);
    initkey[i*4+2] = (uint8_t)(z>>16); initkey[i*4+3] = (uint8_t)(z>>24);
  }
  md5_bytes(initkey, 16, iv);
  if (verbose) {
    printf("fragment: "); for (int i=0;i<8;i++) printf("%02x", fragment[i]); printf("\n");
    printf("iv:       "); for (int i=0;i<16;i++) printf("%02x", iv[i]); printf("\n");
  }

  mach_port_t task;
  kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
  if (kr != KERN_SUCCESS) {
    fprintf(stderr, "task_for_pid(%d) 失败: %s — 需要 sudo\n", pid, mach_error_string(kr));
    return 1;
  }

  signal(SIGINT, handle_sigint);

  scan_arg_t sa;
  memset(&sa, 0, sizeof sa);
  sa.task = task;
  sa.step = step;
  memcpy(sa.ct0, salt, 8);
  memcpy(sa.ct0 + 8, page + 24, 8);
  for (int i = 0; i < 8; i++) sa.target[i] = fragment[i] ^ iv[i];
  pthread_mutex_init(&sa.queue_mutex, NULL);

  int pass = 0;
  while ((passes == 0 || pass < passes) && !g_stop) {
    pass++;
    sa.n_regions = 0; sa.next = 0;
    collect_regions(task, &sa.regions, &sa.n_regions, want_w, want_shared);
    size_t total = 0;
    for (size_t i = 0; i < sa.n_regions; i++) total += sa.regions[i].size;
    printf("=== pass %d: %zu 区域, %.1f MB, step %d, threads %d ===\n",
           pass, sa.n_regions, total / 1048576.0, step, threads);
    fflush(stdout);

    pthread_t tids[64];
    int nt = (threads > (int)sa.n_regions) ? (int)sa.n_regions : threads;
    if (nt < 1) nt = 1;
    for (int i = 0; i < nt; i++) pthread_create(&tids[i], NULL, worker, &sa);
    for (int i = 0; i < nt; i++) pthread_join(tids[i], NULL);
    free(sa.regions); sa.regions = NULL;

    if (g_stop) break;
    if ((passes == 0 || pass < passes) && sleep_sec > 0) {
      printf("--- 等待 %ds 后下一轮 ---\n", sleep_sec); fflush(stdout);
      for (int s = 0; s < sleep_sec && !g_stop; s++) sleep(1);
    }
  }
  printf("完成: 共 %d 命中\n", g_hits);
  return g_hits > 0 ? 0 : 3;
}
