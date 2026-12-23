/*
 * Part of Diet Image. Original implementation.
 *
 * main.c - command-line front end of the dietimage-gif engine.
 *
 *   dietimage-gif --version
 *   dietimage-gif optimize [options] <input.gif> <output.gif>
 *
 * Exit codes: 0 success, 1 internal error, 2 usage, 3 unsupported / corrupt /
 * truncated / not a GIF, 5 write failure, 6 self-verification failed.
 */
#define _DARWIN_C_SOURCE 1

#include "gif_common.h"
#include "gif_decode.h"
#include "gif_optimize.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define MAX_INPUT_BYTES ((size_t)1 << 30)

static char g_tmp_path[4096 + 256];
static volatile sig_atomic_t g_tmp_active = 0;

static void cleanup_tmp(void)
{
    if (g_tmp_active) {
        unlink(g_tmp_path);
        g_tmp_active = 0;
    }
}

static void on_signal(int sig)
{
    if (g_tmp_active)
        unlink(g_tmp_path);
    _exit(128 + sig);
}

static void install_signal_handlers(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
}

static void block_signals(sigset_t *old)
{
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGINT);
    sigaddset(&set, SIGTERM);
    sigaddset(&set, SIGHUP);
    sigprocmask(SIG_BLOCK, &set, old);
}

static void usage(FILE *f)
{
    fputs("usage: dietimage-gif --version\n"
          "       dietimage-gif optimize [options] <input.gif> <output.gif>\n"
          "options:\n"
          "  --effort fast|normal|extra|max   search effort (default normal)\n"
          "  --lossy <0-100>                  lossy LZW strength (default 0 = lossless)\n"
          "  --keep-comments                  keep comment extensions\n"
          "  --keep-app-extensions            keep XMP/ICC/other application extensions\n"
          "  --keep-interlace                 keep interlaced frames interlaced\n"
          "  --json                           print one JSON result line on success\n",
          f);
}

static void errmsg(const char *msg)
{
    fprintf(stderr, "dietimage-gif: error: %s\n", msg);
}

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

static int read_file(const char *path, uint8_t **out, size_t *out_len, char *err, size_t errlen)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        snprintf(err, errlen, "cannot open input: %s", strerror(errno));
        return IMGMIN_EXIT_USAGE;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        snprintf(err, errlen, "input is not a regular file");
        return IMGMIN_EXIT_USAGE;
    }
    if ((uint64_t)st.st_size > MAX_INPUT_BYTES) {
        close(fd);
        snprintf(err, errlen, "input file too large");
        return IMGMIN_EXIT_CORRUPT;
    }
    size_t cap = (size_t)st.st_size + 1;
    uint8_t *buf = xmalloc(cap);
    size_t len = 0;
    for (;;) {
        if (len == cap) {
            if (cap > MAX_INPUT_BYTES) {
                free(buf);
                close(fd);
                snprintf(err, errlen, "input file too large");
                return IMGMIN_EXIT_CORRUPT;
            }
            cap *= 2;
            buf = xrealloc(buf, cap);
        }
        ssize_t r = read(fd, buf + len, cap - len);
        if (r < 0) {
            if (errno == EINTR)
                continue;
            free(buf);
            close(fd);
            snprintf(err, errlen, "cannot read input: %s", strerror(errno));
            return IMGMIN_EXIT_USAGE;
        }
        if (r == 0)
            break;
        len += (size_t)r;
    }
    close(fd);
    *out = buf;
    *out_len = len;
    return 0;
}

static int write_atomic(const char *out_path, const uint8_t *data, size_t len, char *err, size_t errlen)
{
    char dir[4096];
    const char *slash = strrchr(out_path, '/');
    const char *base;
    if (slash) {
        size_t dl = (size_t)(slash - out_path);
        if (dl >= sizeof dir) {
            snprintf(err, errlen, "output path too long");
            return -1;
        }
        if (dl == 0) {
            strcpy(dir, "/");
        } else {
            memcpy(dir, out_path, dl);
            dir[dl] = 0;
        }
        base = slash + 1;
    } else {
        strcpy(dir, ".");
        base = out_path;
    }
    if (!*base) {
        snprintf(err, errlen, "output path names a directory");
        return -1;
    }
    int n = snprintf(g_tmp_path, sizeof g_tmp_path, "%s/.%.100s.imgmin-XXXXXX", dir, base);
    if (n < 0 || (size_t)n >= sizeof g_tmp_path) {
        snprintf(err, errlen, "output path too long");
        return -1;
    }

    sigset_t old;
    block_signals(&old);
    int fd = mkstemp(g_tmp_path);
    if (fd >= 0)
        g_tmp_active = 1;
    sigprocmask(SIG_SETMASK, &old, NULL);
    if (fd < 0) {
        snprintf(err, errlen, "cannot create output: %s", strerror(errno));
        return -1;
    }

    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, len - off);
        if (w < 0) {
            if (errno == EINTR)
                continue;
            snprintf(err, errlen, "cannot write output: %s", strerror(errno));
            close(fd);
            cleanup_tmp();
            return -1;
        }
        off += (size_t)w;
    }
    mode_t um = umask(0);
    umask(um);
    if (fchmod(fd, (mode_t)(0666 & ~um)) != 0) {
        /* permissions are best effort */
    }
    if (close(fd) != 0) {
        snprintf(err, errlen, "cannot write output: %s", strerror(errno));
        cleanup_tmp();
        return -1;
    }
    if (rename(g_tmp_path, out_path) != 0) {
        snprintf(err, errlen, "cannot move output into place: %s", strerror(errno));
        cleanup_tmp();
        return -1;
    }
    block_signals(&old);
    g_tmp_active = 0;
    sigprocmask(SIG_SETMASK, &old, NULL);
    return 0;
}

static const char *effort_name(int e)
{
    static const char *names[] = {"fast", "normal", "extra", "max"};
    return (e >= 0 && e <= 3) ? names[e] : "normal";
}

static int parse_int(const char *s, int *out)
{
    if (!s || !*s)
        return -1;
    char *end = NULL;
    errno = 0;
    long v = strtol(s, &end, 10);
    if (errno || *end || v < -1000000 || v > 1000000)
        return -1;
    *out = (int)v;
    return 0;
}

int main(int argc, char **argv)
{
    install_signal_handlers();
    imgmin_set_oom_hook(cleanup_tmp);

    if (argc < 2) {
        usage(stderr);
        return IMGMIN_EXIT_USAGE;
    }
    if (strcmp(argv[1], "--version") == 0) {
        printf("dietimage-gif %s\n", IMGMIN_VERSION);
        return IMGMIN_EXIT_OK;
    }
    if (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0) {
        usage(stdout);
        return IMGMIN_EXIT_OK;
    }
    if (strcmp(argv[1], "optimize") != 0) {
        errmsg("unknown command");
        usage(stderr);
        return IMGMIN_EXIT_USAGE;
    }

    OptOptions opt;
    memset(&opt, 0, sizeof opt);
    opt.effort = EFFORT_NORMAL;
    int json = 0;
    const char *paths[2] = {NULL, NULL};
    int npaths = 0;
    int only_paths = 0;

    for (int i = 2; i < argc; i++) {
        const char *a = argv[i];
        if (!only_paths && strncmp(a, "--", 2) == 0) {
            const char *val = NULL;
            char name[64];
            const char *eq = strchr(a, '=');
            if (eq) {
                size_t nl = (size_t)(eq - a);
                if (nl >= sizeof name) {
                    errmsg("unknown option");
                    return IMGMIN_EXIT_USAGE;
                }
                memcpy(name, a, nl);
                name[nl] = 0;
                val = eq + 1;
            } else {
                snprintf(name, sizeof name, "%s", a);
            }
            if (strcmp(name, "--") == 0 && !eq) {
                only_paths = 1;
            } else if (strcmp(name, "--effort") == 0 || strcmp(name, "--lossy") == 0) {
                if (!val) {
                    if (i + 1 >= argc) {
                        errmsg("missing option value");
                        return IMGMIN_EXIT_USAGE;
                    }
                    val = argv[++i];
                }
                if (strcmp(name, "--effort") == 0) {
                    if (strcmp(val, "fast") == 0)
                        opt.effort = EFFORT_FAST;
                    else if (strcmp(val, "normal") == 0)
                        opt.effort = EFFORT_NORMAL;
                    else if (strcmp(val, "extra") == 0)
                        opt.effort = EFFORT_EXTRA;
                    else if (strcmp(val, "max") == 0)
                        opt.effort = EFFORT_MAX;
                    else {
                        errmsg("invalid --effort (use fast|normal|extra|max)");
                        return IMGMIN_EXIT_USAGE;
                    }
                } else {
                    int v;
                    if (parse_int(val, &v) != 0 || v < 0 || v > 100) {
                        errmsg("invalid --lossy (use 0-100)");
                        return IMGMIN_EXIT_USAGE;
                    }
                    opt.lossy = v;
                }
            } else if (eq) {
                errmsg("unknown option");
                return IMGMIN_EXIT_USAGE;
            } else if (strcmp(name, "--keep-comments") == 0) {
                opt.keep_comments = 1;
            } else if (strcmp(name, "--keep-app-extensions") == 0) {
                opt.keep_app_ext = 1;
            } else if (strcmp(name, "--keep-interlace") == 0) {
                opt.keep_interlace = 1;
            } else if (strcmp(name, "--json") == 0) {
                json = 1;
            } else {
                errmsg("unknown option");
                return IMGMIN_EXIT_USAGE;
            }
        } else {
            if (npaths >= 2) {
                errmsg("too many arguments");
                return IMGMIN_EXIT_USAGE;
            }
            paths[npaths++] = a;
        }
    }
    if (npaths != 2 || !*paths[0] || !*paths[1]) {
        errmsg("expected <input.gif> <output.gif>");
        usage(stderr);
        return IMGMIN_EXIT_USAGE;
    }

    const double t0 = now_ms();
    char err[256];

    struct stat sin, sout;
    if (stat(paths[0], &sin) == 0 && stat(paths[1], &sout) == 0 && sin.st_dev == sout.st_dev &&
        sin.st_ino == sout.st_ino) {
        errmsg("output must not be the input file");
        return IMGMIN_EXIT_USAGE;
    }

    uint8_t *in = NULL;
    size_t in_len = 0;
    int rc = read_file(paths[0], &in, &in_len, err, sizeof err);
    if (rc != 0) {
        errmsg(err);
        return rc;
    }

    GifFile g;
    rc = gif_decode(in, in_len, &g, err, sizeof err);
    if (rc != 0) {
        free(in);
        errmsg(err);
        return IMGMIN_EXIT_CORRUPT;
    }

    OptResult res;
    rc = gif_optimize(&g, &opt, &res, err, sizeof err);
    if (rc != IMGMIN_EXIT_OK) {
        gif_free(&g);
        free(in);
        errmsg(err);
        return rc;
    }

    if (write_atomic(paths[1], res.gif.data, res.gif.len, err, sizeof err) != 0) {
        bb_free(&res.gif);
        gif_free(&g);
        free(in);
        errmsg(err);
        return IMGMIN_EXIT_WRITE;
    }
    const double elapsed = now_ms() - t0;

    if (json) {
        printf("{\"engine\":\"dietimage-gif\",\"mode\":\"%s\",\"width\":%d,\"height\":%d,\"frames\":%d,"
               "\"loopCount\":%d,\"hasLoopExtension\":%s,\"inputBytes\":%zu,\"outputBytes\":%zu,"
               "\"globalColors\":%d,\"interlacedInput\":%s,\"meanError\":%.4f,\"strategy\":\"%s\","
               "\"effort\":\"%s\",\"lossy\":%d,\"localColorTables\":%d,\"verified\":true,"
               "\"elapsedMs\":%.1f,\"version\":\"%s\"}\n",
               res.lossy_applied ? "lossy" : "lossless", g.width, g.height, g.nframes,
               g.has_loop ? g.loop_count : -1, g.has_loop ? "true" : "false", in_len, res.gif.len,
               res.global_colors, g.any_interlaced ? "true" : "false", res.mean_error, res.strategy,
               effort_name(opt.effort), opt.lossy, res.local_tables, elapsed,
               IMGMIN_VERSION);
    } else {
        double pct = in_len ? 100.0 * (1.0 - (double)res.gif.len / (double)in_len) : 0.0;
        printf("%s: %zu -> %zu bytes (%.1f%% smaller), %d frame(s), %s, %.0f ms\n", paths[1], in_len,
               res.gif.len, pct, g.nframes, res.strategy, elapsed);
    }
    fflush(stdout);

    bb_free(&res.gif);
    gif_free(&g);
    free(in);
    return IMGMIN_EXIT_OK;
}
