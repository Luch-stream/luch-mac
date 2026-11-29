// What a crash leaves for the next launch: the signal, the crashing thread's return addresses (walked by frame
// pointers from the interrupted state) and the images they fall in, as lines of text written with write(2) alone.
// Everything the handler needs is made at install time: the open file, the header, the image table (kept by
// dyld's add-image callback), the alternate stack. CrashRecord.swift reads the lines back.
// SPDX-License-Identifier: GPL-3.0-or-later
#include "luch_crash.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define MAX_IMAGES 4096
#define MAX_FRAMES 96
#define ALT_STACK (128 * 1024)

typedef struct {
    uintptr_t start, end;
    const char *name;  // dyld's own string, the last path component
    uint8_t uuid[16];
    int is_main;
} image_t;

static image_t images[MAX_IMAGES];
static atomic_int image_count;

static const int signals[] = {SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP};
#define SIGNAL_COUNT (int)(sizeof(signals) / sizeof(signals[0]))
static struct sigaction previous[SIGNAL_COUNT];
static int installed;
static int record_fd = -1;
static char *header_text;
static size_t header_length;
static int exit_after;
static atomic_int handling;
static void *alt_stack;

// MARK: - writing without the C library's buffers

static void put(int fd, const char *s, size_t n) {
    while (n > 0) {
        ssize_t w = write(fd, s, n);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return;
        s += w;
        n -= (size_t)w;
    }
}

static void put_str(int fd, const char *s) { put(fd, s, strlen(s)); }

static void put_hex(int fd, uint64_t v) {
    char b[19];
    int i = 18;
    b[i] = 0;
    do {
        b[--i] = "0123456789abcdef"[v & 15];
        v >>= 4;
    } while (v && i > 2);
    b[--i] = 'x';
    b[--i] = '0';
    put(fd, b + i, (size_t)(18 - i));
}

static void put_dec(int fd, int64_t v) {
    char b[24];
    int i = 23;
    int neg = v < 0;
    uint64_t u = neg ? (uint64_t)(-(v + 1)) + 1 : (uint64_t)v;
    b[i] = 0;
    do {
        b[--i] = (char)('0' + u % 10);
        u /= 10;
    } while (u && i > 1);
    if (neg) b[--i] = '-';
    put(fd, b + i, (size_t)(23 - i));
}

static void put_uuid(int fd, const uint8_t *u) {
    char b[36];
    int j = 0;
    for (int i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10) b[j++] = '-';
        b[j++] = "0123456789ABCDEF"[u[i] >> 4];
        b[j++] = "0123456789ABCDEF"[u[i] & 15];
    }
    put(fd, b, 36);
}

static const char *signal_name(int s) {
    switch (s) {
    case SIGSEGV: return "SIGSEGV";
    case SIGBUS: return "SIGBUS";
    case SIGILL: return "SIGILL";
    case SIGABRT: return "SIGABRT";
    case SIGFPE: return "SIGFPE";
    case SIGTRAP: return "SIGTRAP";
    default: return "SIG?";
    }
}

// MARK: - images

static void added(const struct mach_header *mh, intptr_t slide) {
    (void)slide;
    if (mh->magic != MH_MAGIC_64) return;
    int i = atomic_fetch_add(&image_count, 1);
    if (i >= MAX_IMAGES) return;
    image_t *im = &images[i];
    memset(im, 0, sizeof(*im));
    const uint8_t *p = (const uint8_t *)mh + sizeof(struct mach_header_64);
    uintptr_t text = 0;
    for (uint32_t c = 0; c < mh->ncmds; c++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)p;
            if (strcmp(seg->segname, "__TEXT") == 0) text = (uintptr_t)seg->vmsize;
        } else if (lc->cmd == LC_UUID) {
            memcpy(im->uuid, ((const struct uuid_command *)p)->uuid, 16);
        }
        p += lc->cmdsize;
    }
    im->start = (uintptr_t)mh;
    im->end = im->start + text;
    im->is_main = mh->filetype == MH_EXECUTE;
    Dl_info info;
    const char *name = "?";
    if (dladdr(mh, &info) && info.dli_fname) {
        name = info.dli_fname;
        const char *slash = strrchr(name, '/');
        if (slash) name = slash + 1;
    }
    im->name = name;
}

static int image_of(uintptr_t a) {
    int n = atomic_load(&image_count);
    if (n > MAX_IMAGES) n = MAX_IMAGES;
    for (int i = 0; i < n; i++) {
        if (a >= images[i].start && a < images[i].end) return i;
    }
    return -1;
}

// MARK: - the frames

// Pointer authentication bits off a return address (an arm64e library's frames).
static uintptr_t strip(uintptr_t a) { return a & 0x00007FFFFFFFFFFFULL; }

static int walk(void *context, uintptr_t *out) {
    uintptr_t pc = 0, fp = 0, lr = 0;
    if (context) {
        ucontext_t *uc = (ucontext_t *)context;
#if defined(__arm64__)
        pc = (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
        fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
        lr = (uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss);
#elif defined(__x86_64__)
        pc = (uintptr_t)uc->uc_mcontext->__ss.__rip;
        fp = (uintptr_t)uc->uc_mcontext->__ss.__rbp;
#endif
    } else {
        pc = (uintptr_t)__builtin_return_address(0);
        fp = (uintptr_t)__builtin_frame_address(1);
    }
    int n = 0;
    out[n++] = strip(pc);
    pthread_t self = pthread_self();
    uintptr_t hi = (uintptr_t)pthread_get_stackaddr_np(self);
    uintptr_t lo = hi - pthread_get_stacksize_np(self);
    int first = 1;
    while (n < MAX_FRAMES && fp > lo && fp + 16 <= hi && (fp & 7) == 0) {
        uintptr_t *frame = (uintptr_t *)fp;
        uintptr_t next = frame[0], ret = strip(frame[1]);
        if (ret == 0) break;
        // A leaf function keeps its caller in lr only: it is not on the chain.
        if (first && lr && strip(lr) != ret && n < MAX_FRAMES - 1) out[n++] = strip(lr);
        first = 0;
        out[n++] = ret;
        if (next <= fp) break;
        fp = next;
    }
    return n;
}

void luch_crash_write_record(int fd, int sig, int code, uintptr_t fault_address, void *context) {
    if (header_text) put(fd, header_text, header_length);
    put_str(fd, "signal ");
    put_dec(fd, sig);
    put_str(fd, " ");
    put_str(fd, signal_name(sig));
    put_str(fd, "\ncode ");
    put_dec(fd, code);
    put_str(fd, "\naddress ");
    put_hex(fd, fault_address);
    put_str(fd, "\ntime ");
    put_dec(fd, (int64_t)time(NULL));
    put_str(fd, pthread_main_np() ? "\nthread main\n" : "\nthread other\n");

    uintptr_t frames[MAX_FRAMES];
    int n = walk(context, frames);
    int used[MAX_FRAMES + 1];
    int used_count = 0;
    for (int i = 0; i < n; i++) {
        int im = image_of(frames[i]);
        put_str(fd, "frame ");
        put_hex(fd, frames[i]);
        put_str(fd, " ");
        put_dec(fd, im);
        put_str(fd, "\n");
        int seen = im < 0;
        for (int j = 0; j < used_count && !seen; j++) seen = used[j] == im;
        if (!seen) used[used_count++] = im;
    }
    int count = atomic_load(&image_count);
    if (count > MAX_IMAGES) count = MAX_IMAGES;
    for (int i = 0; i < count; i++) {
        int listed = 0;
        for (int j = 0; j < used_count && !listed; j++) listed = used[j] == i;
        if (!listed && !images[i].is_main) continue;
        put_str(fd, "image ");
        put_dec(fd, i);
        put_str(fd, " ");
        put_uuid(fd, images[i].uuid);
        put_str(fd, " ");
        put_hex(fd, images[i].start);
        put_str(fd, " ");
        put_hex(fd, images[i].end - images[i].start);
        put_str(fd, images[i].is_main ? " main " : " - ");
        put_str(fd, images[i].name ? images[i].name : "?");
        put_str(fd, "\n");
    }
    put_str(fd, "end\n");
}

// MARK: - the handler

static void handler(int sig, siginfo_t *info, void *context) {
    if (record_fd >= 0 && atomic_exchange(&handling, 1) == 0) {
        luch_crash_write_record(record_fd, sig, info ? info->si_code : 0, info ? (uintptr_t)info->si_addr : 0,
                                context);
        fsync(record_fd);
    }
    if (exit_after) _exit(exit_after);
    // The handlers there were before (the system's): a fault happens again on return, now for them; a signal that
    // was sent (abort, kill) is raised again and waits until this returns.
    for (int i = 0; i < SIGNAL_COUNT; i++) sigaction(signals[i], &previous[i], NULL);
    if (!info || info->si_code == SI_USER || info->si_code == SI_QUEUE || sig == SIGABRT) raise(sig);
}

int luch_crash_install(const char *path, const char *header, int exit_code) {
    if (installed) return 0;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    size_t len = strlen(header);
    char *copy = malloc(len + 1);
    if (!copy) {
        close(fd);
        errno = ENOMEM;
        return -1;
    }
    memcpy(copy, header, len + 1);
    header_text = copy;
    header_length = len;
    record_fd = fd;
    exit_after = exit_code;
    atomic_store(&handling, 0);

    static int registered;
    if (!registered) {
        registered = 1;
        _dyld_register_func_for_add_image(added);
    }
    // A stack overflow leaves no stack to run the handler on: this thread's own one for it.
    if (!alt_stack) {
        alt_stack = mmap(NULL, ALT_STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (alt_stack == MAP_FAILED) alt_stack = NULL;
    }
    if (alt_stack) {
        stack_t ss = {.ss_sp = alt_stack, .ss_size = ALT_STACK, .ss_flags = 0};
        sigaltstack(&ss, NULL);
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    for (int i = 0; i < SIGNAL_COUNT; i++) sigaction(signals[i], &sa, &previous[i]);
    installed = 1;
    return 0;
}

void luch_crash_uninstall(void) {
    if (!installed) return;
    for (int i = 0; i < SIGNAL_COUNT; i++) sigaction(signals[i], &previous[i], NULL);
    installed = 0;
    if (record_fd >= 0) close(record_fd);
    record_fd = -1;
}

void luch_crash_append(const char *text, size_t length) {
    if (record_fd >= 0) put(record_fd, text, length);
}
