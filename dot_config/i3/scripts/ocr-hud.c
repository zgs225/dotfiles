/* ocr-hud.c — Viewfinder Lock OCR HUD for screenshot.sh
 *
 * C11 + Xlib/XShape/Xrender + Cairo(xlib). Renders a transparent,
 * override-redirect, click-through HUD around a selection region:
 * frozen crop inside, live desktop outside. See /tmp/ocr-hud-contract.md.
 *
 * build:
 *   gcc -O2 -Wall -Wextra -o ocr-hud ocr-hud.c \
 *       $(pkg-config --cflags --libs cairo-xlib x11 xext xrender) -lm
 */
#define _POSIX_C_SOURCE 200809L

#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <X11/extensions/shape.h>
#include <X11/extensions/Xrender.h>
#include <cairo/cairo.h>
#include <cairo/cairo-xlib.h>

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define PI 3.14159265358979323846

/* ------------------------------------------------------------------ */
/* Colors / config                                                     */
/* ------------------------------------------------------------------ */

typedef struct {
    double r, g, b;
} Color;

#define C_RGB(r, g, b) { (r) / 255.0, (g) / 255.0, (b) / 255.0 }
#define C_HEX(h) C_RGB(((h) >> 16) & 0xff, ((h) >> 8) & 0xff, (h) & 0xff)

typedef struct {
    int x, y, w, h;             /* selection, root coordinates */
    char *crop_bmp;
    char *ready_fifo;
    pid_t parent_pid;
    Color accent, accent_bright, success, error, warn;
    Color fg, fg_secondary, bg_base, ink_text;
    bool motion_on;
    bool has_hold;
    int hold_ms;
    bool has_err_hold;
    int err_hold_ms;
} Config;

static Color color_hex_default(const char *s, Color def)
{
    if (!s || strlen(s) != 7 || s[0] != '#') return def;
    int v = 0;
    for (int i = 1; i < 7; i++) {
        int d;
        char c = s[i];
        if (c >= '0' && c <= '9') d = c - '0';
        else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
        else return def;
        v = (v << 4) | d;
    }
    Color c = C_HEX(v);
    return c;
}

static int parse_long_str(const char *s, long *out)
{
    if (!s || !*s) return 0;
    errno = 0;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (end == s || !end || *end != '\0' || errno == ERANGE) return 0;
    *out = v;
    return 1;
}

static int parse_int_str(const char *s, int *out)
{
    long v;
    if (!parse_long_str(s, &v)) return 0;
    if (v < INT_MIN || v > INT_MAX) return 0;
    *out = (int)v;
    return 1;
}

static void usage(FILE *f)
{
    fprintf(f,
        "usage: ocr-hud --x N --y N --w N --h N \\\n"
        "                --crop-bmp PATH --ready-fifo PATH --parent-pid N \\\n"
        "                [--accent '#RRGGBB'] [--accent-bright '#RRGGBB'] \\\n"
        "                [--success '#RRGGBB'] [--error '#RRGGBB'] [--warn '#RRGGBB'] \\\n"
        "                [--fg '#RRGGBB'] [--fg-secondary '#RRGGBB'] \\\n"
        "                [--bg-base '#RRGGBB'] [--ink-text '#RRGGBB'] \\\n"
        "                [--motion on|off] \\\n"
        "                [--hold-ms N] [--error-hold-ms N]\n");
}

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */
/* ------------------------------------------------------------------ */

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1.0e6;
}

static double clamp01(double v)
{
    if (v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return v;
}

static double lerp_d(double a, double b, double t)
{
    return a + (b - a) * t;
}

static Color color_lerp(Color a, Color b, double t)
{
    t = clamp01(t);
    Color c;
    c.r = lerp_d(a.r, b.r, t);
    c.g = lerp_d(a.g, b.g, t);
    c.b = lerp_d(a.b, b.b, t);
    return c;
}

/* CSS-style cubic-bezier easing solved by monotonic bisection. */
static double bezier_component(double t, double p1, double p2)
{
    double mt = 1.0 - t;
    return 3.0 * mt * mt * t * p1 + 3.0 * mt * t * t * p2 + t * t * t;
}

static double bezier_ease(double x, double x1, double y1,
                          double x2, double y2)
{
    x = clamp01(x);
    if (x <= 0.0) return 0.0;
    if (x >= 1.0) return 1.0;
    double lo = 0.0, hi = 1.0;
    for (int i = 0; i < 28; i++) {
        double t = 0.5 * (lo + hi);
        double xt = bezier_component(t, x1, x2);
        if (xt < x) lo = t;
        else hi = t;
    }
    double y = bezier_component(0.5 * (lo + hi), y1, y2);
    return clamp01(y);
}

static double ease_out(double t)
{
    /* cubic-bezier(0.2, 0, 0, 1) */
    return bezier_ease(t, 0.2, 0.0, 0.0, 1.0);
}

static double ease_fade(double t)
{
    /* cubic-bezier(0.4, 0, 1, 1) */
    return bezier_ease(t, 0.4, 0.0, 1.0, 1.0);
}

static void set_rgba(cairo_t *cr, Color c, double a)
{
    if (a < 0.0) a = 0.0;
    if (a > 1.0) a = 1.0;
    cairo_set_source_rgba(cr, c.r, c.g, c.b, a);
}

static bool parent_alive(pid_t pid)
{
    if (kill(pid, 0) < 0 && errno == ESRCH) return false;
    char path[64];
    snprintf(path, sizeof(path), "/proc/%ld/stat", (long)pid);
    FILE *f = fopen(path, "r");
    if (f) {
        char buf[256];
        if (fgets(buf, sizeof(buf), f)) {
            char *rp = strrchr(buf, ')');
            if (rp && rp[1] == ' ' && rp[2] == 'Z') {
                fclose(f);
                return false;
            }
        }
        fclose(f);
    }
    return true;
}

static void sleep_ms(double ms)
{
    if (ms <= 0.0) return;
    struct timespec ts;
    ts.tv_sec = (time_t)(ms / 1000.0);
    double rem = ms - (double)ts.tv_sec * 1000.0;
    if (rem < 0.0) rem = 0.0;
    ts.tv_nsec = (long)(rem * 1.0e6);
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec += 1;
        ts.tv_nsec -= 1000000000L;
    }
    (void)nanosleep(&ts, NULL);
}

/* ------------------------------------------------------------------ */
/* Signals                                                             */
/* ------------------------------------------------------------------ */

enum {
    TERM_NONE = 0,
    TERM_SUCCESS = 1,
    TERM_EMPTY = 2,
    TERM_FAILED = 3,
    TERM_CANCELLED = 4
};

static volatile sig_atomic_t g_term_sig = TERM_NONE;
static volatile sig_atomic_t g_got_term = 0;
static int g_sig_pipe[2] = { -1, -1 };

static void signal_handler(int sig)
{
    int saved_errno = errno;
    if (sig == SIGTERM) {
        g_got_term = 1;
    } else {
        int code = TERM_NONE;
        if (sig == SIGUSR1) code = TERM_SUCCESS;
        else if (sig == SIGUSR2) code = TERM_EMPTY;
        else if (sig == SIGHUP) code = TERM_FAILED;
        else if (sig == SIGQUIT) code = TERM_CANCELLED;
        else { errno = saved_errno; return; }
        if (g_term_sig == TERM_NONE) g_term_sig = code;
    }
    int fd = g_sig_pipe[1];
    if (fd >= 0) {
        unsigned char byte = 1;
        ssize_t n = write(fd, &byte, 1);
        (void)n;
    }
    errno = saved_errno;
}

static void install_signal_handlers(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = signal_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; /* interrupt sleeps/poll */
    sigaction(SIGUSR1, &sa, NULL);
    sigaction(SIGUSR2, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    sigaction(SIGQUIT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    struct sigaction ign;
    memset(&ign, 0, sizeof(ign));
    ign.sa_handler = SIG_IGN;
    sigemptyset(&ign.sa_mask);
    sigaction(SIGPIPE, &ign, NULL);
}

/* Wake instantly on signals while allowing long static sleeps (<=100ms). */
static void wait_event_ms(double ms)
{
    if (ms <= 0.0) return;
    int timeout = (int)(ms + 0.5);
    if (timeout < 1) timeout = 1;
    if (timeout > 1000) timeout = 1000;
    if (g_sig_pipe[0] >= 0) {
        struct pollfd pfd;
        pfd.fd = g_sig_pipe[0];
        pfd.events = POLLIN;
        pfd.revents = 0;
        (void)poll(&pfd, 1, timeout);
    } else {
        sleep_ms(ms);
    }
}

static void drain_signal_pipe(void)
{
    if (g_sig_pipe[0] < 0) return;
    char buf[64];
    while (read(g_sig_pipe[0], buf, sizeof(buf)) > 0) { }
}

/* ------------------------------------------------------------------ */
/* Scale / geometry                                                    */
/* ------------------------------------------------------------------ */

static double get_ui_scale(Display *dpy)
{
    double dpi = 0.0;
    const char *res = XResourceManagerString(dpy);
    if (res) {
        const char *p = res;
        while ((p = strstr(p, "Xft.dpi")) != NULL) {
            const char *q = p + 7;
            while (*q == ' ' || *q == '\t') q++;
            if (*q == ':') {
                q++;
                while (*q == ' ' || *q == '\t') q++;
                errno = 0;
                char *end = NULL;
                double v = strtod(q, &end);
                if (end && end != q && v > 0.0 && v < 10000.0) {
                    dpi = v;
                    break;
                }
            }
            p += 7;
        }
    }
    double scale = (dpi > 0.0) ? dpi / 168.0 : 1.0;
    if (scale < 0.75) scale = 0.75;
    if (scale > 2.0) scale = 2.0;
    return scale;
}

/* ------------------------------------------------------------------ */
/* BMP crop loader (24/32 bpp BI_RGB, bottom-up)                       */
/* ------------------------------------------------------------------ */

static uint32_t rd_u32(const unsigned char *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t rd_u16(const unsigned char *p)
{
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

/* vx0..vx1, vy0..vy1 = visible selection rectangle clipped to root */
static cairo_surface_t *load_crop_surface(const char *path,
                                          int vx0, int vy0, int vx1, int vy1)
{
    if (!path || vx1 <= vx0 || vy1 <= vy0) return NULL;
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "ocr-hud: crop unavailable: %s\n", path);
        return NULL;
    }
    unsigned char hdr[54];
    if (fread(hdr, 1, sizeof(hdr), f) != sizeof(hdr) ||
        hdr[0] != 'B' || hdr[1] != 'M') {
        fprintf(stderr, "ocr-hud: crop not a BMP: %s\n", path);
        fclose(f);
        return NULL;
    }
    uint32_t data_off = rd_u32(hdr + 10);
    int32_t bw = (int32_t)rd_u32(hdr + 18);
    int32_t bh_signed = (int32_t)rd_u32(hdr + 22);
    uint16_t planes = rd_u16(hdr + 26);
    uint16_t bits = rd_u16(hdr + 28);
    uint32_t comp = rd_u32(hdr + 30);
    if (planes != 1 || comp != 0 || bw <= 0 || bh_signed <= 0 ||
        (bits != 24 && bits != 32) || bw > 100000 || bh_signed > 100000) {
        fprintf(stderr, "ocr-hud: unsupported BMP: %s\n", path);
        fclose(f);
        return NULL;
    }
    int bh = (int)bh_signed;
    size_t bytes_pp = (size_t)bits / 8;
    size_t stride = (((size_t)bw * bytes_pp) + 3u) & ~(size_t)3u;

    int vw = vx1 - vx0;
    int vh = vy1 - vy0;
    cairo_surface_t *surf = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, vw, vh);
    if (cairo_surface_status(surf) != CAIRO_STATUS_SUCCESS) {
        cairo_surface_destroy(surf);
        fclose(f);
        return NULL;
    }
    cairo_surface_flush(surf);
    unsigned char *dst_base = cairo_image_surface_get_data(surf);
    int dst_stride = cairo_image_surface_get_stride(surf);
    if (!dst_base) {
        cairo_surface_destroy(surf);
        fclose(f);
        return NULL;
    }
    memset(dst_base, 0, (size_t)dst_stride * (size_t)vh);

    unsigned char *rowbuf = malloc((size_t)vw * 4u);
    if (!rowbuf) {
        cairo_surface_destroy(surf);
        fclose(f);
        return NULL;
    }

    for (int y = vy0; y < vy1; y++) {
        if (y < 0 || y >= bh) continue;
        int xs = vx0;
        int xe = vx1;
        if (xs < 0) xs = 0;
        if (xe > bw) xe = bw;
        if (xs >= xe) continue;
        int row_idx = bh - 1 - y;
        uint64_t off = (uint64_t)data_off + (uint64_t)row_idx * (uint64_t)stride +
                       (uint64_t)xs * (uint64_t)bytes_pp;
        if (off > (uint64_t)LONG_MAX) continue;
        if (fseeko(f, (off_t)off, SEEK_SET) != 0) continue;
        size_t span = (size_t)(xe - xs) * bytes_pp;
        size_t got = fread(rowbuf, 1, span, f);
        size_t px_got = got / bytes_pp;
        if (px_got == 0) continue;
        unsigned char *dst = dst_base + (size_t)(y - vy0) * (size_t)dst_stride +
                             (size_t)(xs - vx0) * 4u;
        const unsigned char *src = rowbuf;
        for (size_t i = 0; i < px_got; i++) {
            dst[0] = src[0]; /* B */
            dst[1] = src[1]; /* G */
            dst[2] = src[2]; /* R */
            dst[3] = 0xff;   /* opaque */
            dst += 4;
            src += bytes_pp;
        }
    }
    free(rowbuf);
    fclose(f);
    cairo_surface_mark_dirty(surf);
    return surf;
}

/* ------------------------------------------------------------------ */
/* Canvas                                                              */
/* ------------------------------------------------------------------ */

typedef enum {
    ST_ACTIVE = 0,
    ST_SUCCESS,
    ST_EMPTY,
    ST_FAILED,
    ST_CANCELLED
} State;

typedef struct {
    int x, y, w, h;         /* selection root coords */
    int root_w, root_h;
    int win_x, win_y, win_w, win_h;
    int sx, sy;             /* selection local to window */
    double scale;
    double badge_cx, badge_cy; /* local window coords */
    double badge_r;
    Color accent, accent_bright, success, error, warn;
    Color fg, fg_secondary, bg_base, ink_text;
    bool motion_on;
    cairo_surface_t *crop;
    double crop_dx, crop_dy;
} Canvas;

typedef struct {
    State state;
    double elapsed;
    double term_elapsed;
    double ecol, eanim, e120, e160;
    double spin_angle;
    double ent_p, retract_p;
} Anim;

/* ------------------------------------------------------------------ */
/* Badge placement                                                     */
/* ------------------------------------------------------------------ */

static bool badge_fits_root_window(const Canvas *cv, double bxc, double byc, double r)
{
    double margin = 4.0;
    if (bxc - r < margin) return false;
    if (bxc + r > (double)cv->root_w - margin) return false;
    if (byc - r < margin) return false;
    if (byc + r > (double)cv->root_h - margin) return false;
    if (bxc - r < (double)cv->win_x) return false;
    if (bxc + r > (double)(cv->win_x + cv->win_w)) return false;
    if (byc - r < (double)cv->win_y) return false;
    if (byc + r > (double)(cv->win_y + cv->win_h)) return false;
    return true;
}

static void compute_badge_position(Canvas *cv)
{
    double scale = cv->scale;
    double r = 16.0 * scale;
    double x = (double)cv->x, y = (double)cv->y;
    double w = (double)cv->w, h = (double)cv->h;
    bool small = fmin(w, h) < 40.0 * scale;
    double gap = (small ? 6.0 : 8.0) * scale;
    cv->badge_r = r;
    double cand_x[4] = {
        x - gap - r,
        x + w + gap + r,
        x - gap - r,
        x + w + gap + r
    };
    double cand_y[4] = {
        y - gap - r,
        y - gap - r,
        y + h + gap + r,
        y + h + gap + r
    };
    double bxc = 0.0, byc = 0.0;
    bool found = false;
    for (int i = 0; i < 4; i++) {
        if (badge_fits_root_window(cv, cand_x[i], cand_y[i], r)) {
            bxc = cand_x[i];
            byc = cand_y[i];
            found = true;
            break;
        }
    }
    if (!found) {
        /* inside selection top-left with 8px inset */
        bxc = x + gap + r;
        byc = y + gap + r;
        double minx = (double)cv->win_x + r;
        double maxx = (double)(cv->win_x + cv->win_w) - r;
        if (minx > maxx) { minx = maxx = (double)cv->win_x + (double)cv->win_w / 2.0; }
        double miny = (double)cv->win_y + r;
        double maxy = (double)(cv->win_y + cv->win_h) - r;
        if (miny > maxy) { miny = maxy = (double)cv->win_y + (double)cv->win_h / 2.0; }
        if (bxc < minx) bxc = minx;
        if (bxc > maxx) bxc = maxx;
        if (byc < miny) byc = miny;
        if (byc > maxy) byc = maxy;
        /* also respect root 4px margin when possible */
        double rminx = 4.0 + r, rmaxx = (double)cv->root_w - 4.0 - r;
        if (rminx <= rmaxx) {
            if (bxc < rminx) bxc = rminx;
            if (bxc > rmaxx) bxc = rmaxx;
        }
        double rminy = 4.0 + r, rmaxy = (double)cv->root_h - 4.0 - r;
        if (rminy <= rmaxy) {
            if (byc < rminy) byc = rminy;
            if (byc > rmaxy) byc = rmaxy;
        }
        /* ensure inside window after root clamp */
        if (bxc - r < (double)cv->win_x) bxc = (double)cv->win_x + r;
        if (bxc + r > (double)(cv->win_x + cv->win_w))
            bxc = (double)(cv->win_x + cv->win_w) - r;
        if (byc - r < (double)cv->win_y) byc = (double)cv->win_y + r;
        if (byc + r > (double)(cv->win_y + cv->win_h))
            byc = (double)(cv->win_y + cv->win_h) - r;
    }
    cv->badge_cx = bxc - (double)cv->win_x;
    cv->badge_cy = byc - (double)cv->win_y;
}

/* ------------------------------------------------------------------ */
/* Drawing: frame, scanline, border, brackets, badge icons             */
/* ------------------------------------------------------------------ */

static void draw_scanline(cairo_t *cr, const Canvas *cv, double elapsed,
                          double scan_alpha, double sx, double sy,
                          double sw, double sh)
{
    double scale = cv->scale;
    bool huge = (sw > 1200.0 || sh > 1200.0 ||
                 sw * sh > 0.40 * (double)cv->root_w * (double)cv->root_h);
    if (huge) scan_alpha *= 0.65;
    /* tall: left->right; otherwise top->bottom (wide and near-square) */
    bool top_to_bottom = !(sh > sw * 1.35);
    double phase = fmod(elapsed, 900.0);
    if (phase < 0.0) phase += 900.0;
    phase /= 900.0;

    double inset = 2.0 * scale;
    double ix = sx + inset;
    double iy = sy + inset;
    double iw = sw - 2.0 * inset;
    double ih = sh - 2.0 * inset;
    if (iw <= 0.0 || ih <= 0.0) return;

    cairo_save(cr);
    cairo_rectangle(cr, sx, sy, sw, sh);
    cairo_clip(cr);
    double tail = 120.0 * scale;
    Color acc = cv->accent;
    Color bright = cv->accent_bright;
    if (top_to_bottom) {
        double head_y = iy + phase * ih;
        cairo_pattern_t *pat = cairo_pattern_create_linear(0.0, head_y - tail, 0.0, head_y);
        cairo_pattern_add_color_stop_rgba(pat, 0.0, acc.r, acc.g, acc.b, 0.0);
        cairo_pattern_add_color_stop_rgba(pat, 1.0, acc.r, acc.g, acc.b,
                                          0.30 * scan_alpha);
        cairo_new_path(cr);
        cairo_rectangle(cr, ix, head_y - tail, iw, tail);
        cairo_set_source(cr, pat);
        cairo_fill(cr);
        cairo_pattern_destroy(pat);
        /* dark keyline under the bright scan head for bright backgrounds */
        cairo_new_path(cr);
        cairo_rectangle(cr, ix, head_y - 2.0 * scale, iw, 4.0 * scale);
        set_rgba(cr, cv->bg_base, 0.40 * scan_alpha);
        cairo_fill(cr);
        cairo_new_path(cr);
        cairo_rectangle(cr, ix, head_y - 1.0 * scale, iw, 2.0 * scale);
        set_rgba(cr, bright, 0.95 * scan_alpha);
        cairo_fill(cr);
    } else {
        double head_x = ix + phase * iw;
        cairo_pattern_t *pat = cairo_pattern_create_linear(head_x - tail, 0.0, head_x, 0.0);
        cairo_pattern_add_color_stop_rgba(pat, 0.0, acc.r, acc.g, acc.b, 0.0);
        cairo_pattern_add_color_stop_rgba(pat, 1.0, acc.r, acc.g, acc.b,
                                          0.30 * scan_alpha);
        cairo_new_path(cr);
        cairo_rectangle(cr, head_x - tail, iy, tail, ih);
        cairo_set_source(cr, pat);
        cairo_fill(cr);
        cairo_pattern_destroy(pat);
        /* dark keyline under the bright scan head for bright backgrounds */
        cairo_new_path(cr);
        cairo_rectangle(cr, head_x - 2.0 * scale, iy, 4.0 * scale, ih);
        set_rgba(cr, cv->bg_base, 0.40 * scan_alpha);
        cairo_fill(cr);
        cairo_new_path(cr);
        cairo_rectangle(cr, head_x - 1.0 * scale, iy, 2.0 * scale, ih);
        set_rgba(cr, bright, 0.95 * scan_alpha);
        cairo_fill(cr);
    }
    cairo_restore(cr);
}

static void draw_border_and_hairline(cairo_t *cr, const Canvas *cv,
                                     double sx, double sy, double sw, double sh,
                                     Color border_col, double border_a,
                                     Color hair_col, double hair_a,
                                     bool small)
{
    double scale = cv->scale;
    double bw = 2.0 * scale;
    double kw = 4.0 * scale;
    cairo_save(cr);
    cairo_rectangle(cr, sx, sy, sw, sh);
    cairo_clip(cr);
    /* 4px dark keyline under the 2px accent border (kept in all states) */
    cairo_new_path(cr);
    cairo_rectangle(cr, sx, sy, kw, sh);
    cairo_rectangle(cr, sx + sw - kw, sy, kw, sh);
    cairo_rectangle(cr, sx, sy, sw, kw);
    cairo_rectangle(cr, sx, sy + sh - kw, sw, kw);
    set_rgba(cr, cv->bg_base, 0.55);
    cairo_fill(cr);
    cairo_new_path(cr);
    cairo_rectangle(cr, sx, sy, bw, sh);
    cairo_rectangle(cr, sx + sw - bw, sy, bw, sh);
    cairo_rectangle(cr, sx, sy, sw, bw);
    cairo_rectangle(cr, sx, sy + sh - bw, sw, bw);
    set_rgba(cr, border_col, border_a);
    cairo_fill(cr);
    cairo_restore(cr);

    double inset = 3.0 * scale;
    if (!small && sw > 2.0 * inset + 0.5 && sh > 2.0 * inset + 0.5) {
        cairo_save(cr);
        cairo_rectangle(cr, sx, sy, sw, sh);
        cairo_clip(cr);
        cairo_new_path(cr);
        cairo_rectangle(cr, sx + inset, sy + inset,
                        sw - 2.0 * inset, sh - 2.0 * inset);
        cairo_set_line_width(cr, 1.0 * scale);
        set_rgba(cr, hair_col, hair_a);
        cairo_stroke(cr);
        cairo_restore(cr);
    }
}

static void draw_brackets(cairo_t *cr, const Canvas *cv,
                          double sx, double sy, double sw, double sh,
                          Color col, double alpha,
                          double ent_p, double retract_p)
{
    double scale = cv->scale;
    double L = 16.0 * scale;
    double T = 3.0 * scale;
    /* Baseline sits 2px outside the selection edge, slides in from +8px
     * further out on entrance and retracts 2px inward on terminal. */
    double gap = 2.0 * scale + 8.0 * scale * (1.0 - ent_p) -
                 2.0 * scale * retract_p;
    if (gap < 0.0) gap = 0.0;
    double maxx = (double)cv->win_w;
    double maxy = (double)cv->win_h;

    cairo_new_path(cr);
    for (int i = 0; i < 4; i++) {
        bool left = (i == 0 || i == 2);
        bool top = (i < 2);
        double outer_x = left ? (sx - gap - T) : (sx + sw + gap + T);
        double outer_y = top ? (sy - gap - T) : (sy + sh + gap + T);
        /* Clamp the L corner so the whole 16px bracket stays in-window. */
        if (left) {
            double hi = maxx - L;
            if (hi < 0.0) hi = 0.0;
            if (outer_x < 0.0) outer_x = 0.0;
            if (outer_x > hi) outer_x = hi;
        } else {
            double lo = L;
            if (lo > maxx) lo = maxx;
            if (outer_x < lo) outer_x = lo;
            if (outer_x > maxx) outer_x = maxx;
        }
        if (top) {
            double hi = maxy - L;
            if (hi < 0.0) hi = 0.0;
            if (outer_y < 0.0) outer_y = 0.0;
            if (outer_y > hi) outer_y = hi;
        } else {
            double lo = L;
            if (lo > maxy) lo = maxy;
            if (outer_y < lo) outer_y = lo;
            if (outer_y > maxy) outer_y = maxy;
        }
        double hx = left ? outer_x : outer_x - L;
        double hy = top ? outer_y : outer_y - T;
        double vx = left ? outer_x : outer_x - T;
        double vy = top ? outer_y : outer_y - L;
        cairo_rectangle(cr, hx, hy, L, T);
        cairo_rectangle(cr, vx, vy, T, L);
    }
    set_rgba(cr, col, alpha);
    cairo_fill(cr);
}

static void draw_check_icon(cairo_t *cr, double p, Color col)
{
    if (p <= 0.0) return;
    p = clamp01(p);
    double x0 = -7.5, y0 = 0.3;
    double x1 = -2.0, y1 = 5.8;
    double x2 = 7.5, y2 = -6.0;
    double l1 = hypot(x1 - x0, y1 - y0);
    double l2 = hypot(x2 - x1, y2 - y1);
    double target = p * (l1 + l2);
    cairo_new_path(cr);
    cairo_move_to(cr, x0, y0);
    if (target <= l1) {
        double t = (l1 > 0.0) ? target / l1 : 1.0;
        cairo_line_to(cr, x0 + (x1 - x0) * t, y0 + (y1 - y0) * t);
    } else {
        cairo_line_to(cr, x1, y1);
        double t = (l2 > 0.0) ? (target - l1) / l2 : 1.0;
        cairo_line_to(cr, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t);
    }
    cairo_set_line_width(cr, 2.4);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    set_rgba(cr, col, 1.0);
    cairo_stroke(cr);
}

static void draw_doc_slash_icon(cairo_t *cr, double alpha, Color col)
{
    if (alpha <= 0.0) return;
    double a = clamp01(alpha);
    double rx = -8.0, ry = -7.0, rw = 16.0, rh = 14.0, rad = 2.2;

    cairo_new_path(cr);
    cairo_arc(cr, rx + rw - rad, ry + rad, rad, -PI / 2.0, 0.0);
    cairo_arc(cr, rx + rw - rad, ry + rh - rad, rad, 0.0, PI / 2.0);
    cairo_arc(cr, rx + rad, ry + rh - rad, rad, PI / 2.0, PI);
    cairo_arc(cr, rx + rad, ry + rad, rad, PI, 3.0 * PI / 2.0);
    cairo_close_path(cr);
    cairo_set_line_width(cr, 1.7);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    set_rgba(cr, col, a);
    cairo_stroke(cr);

    cairo_new_path(cr);
    cairo_move_to(cr, -4.0, -2.2);
    cairo_line_to(cr, 4.0, -2.2);
    cairo_move_to(cr, -4.0, 2.0);
    cairo_line_to(cr, 4.0, 2.0);
    cairo_set_line_width(cr, 1.7);
    set_rgba(cr, col, a);
    cairo_stroke(cr);

    cairo_new_path(cr);
    cairo_move_to(cr, -6.8, 7.4);
    cairo_line_to(cr, 6.8, -7.4);
    cairo_set_line_width(cr, 1.9);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    set_rgba(cr, col, a);
    cairo_stroke(cr);
}

static void draw_alert_icon(cairo_t *cr, double alpha, Color col)
{
    if (alpha <= 0.0) return;
    double a = clamp01(alpha);
    cairo_new_path(cr);
    cairo_move_to(cr, 0.0, -8.5);
    cairo_line_to(cr, 8.5, 8.5);
    cairo_line_to(cr, -8.5, 8.5);
    cairo_close_path(cr);
    cairo_set_line_width(cr, 1.7);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    set_rgba(cr, col, a);
    cairo_stroke(cr);

    cairo_new_path(cr);
    cairo_move_to(cr, 0.0, -3.4);
    cairo_line_to(cr, 0.0, 2.8);
    cairo_set_line_width(cr, 1.9);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    set_rgba(cr, col, a);
    cairo_stroke(cr);

    cairo_new_path(cr);
    cairo_arc(cr, 0.0, 5.4, 1.2, 0.0, 2.0 * PI);
    set_rgba(cr, col, a);
    cairo_fill(cr);
}

static void draw_x_icon(cairo_t *cr, double alpha, Color col)
{
    if (alpha <= 0.0) return;
    double a = clamp01(alpha);
    cairo_new_path(cr);
    cairo_move_to(cr, -6.3, -6.3);
    cairo_line_to(cr, 6.3, 6.3);
    cairo_move_to(cr, -6.3, 6.3);
    cairo_line_to(cr, 6.3, -6.3);
    cairo_set_line_width(cr, 2.2);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    set_rgba(cr, col, a);
    cairo_stroke(cr);
}

static void draw_badge(cairo_t *cr, const Canvas *cv, const Anim *a)
{
    double scale = cv->scale;
    double bs = 1.0;
    if (a->state != ST_ACTIVE) bs = 0.92 + 0.08 * ease_out(clamp01(a->eanim));

    cairo_save(cr);
    cairo_translate(cr, cv->badge_cx, cv->badge_cy);
    cairo_scale(cr, bs * scale, bs * scale);
    /* Now drawing in base px units (radius 16). */

    /* subtle dark halo for legibility */
    cairo_new_path(cr);
    cairo_arc(cr, 0.0, 0.0, 17.5, 0.0, 2.0 * PI);
    set_rgba(cr, cv->bg_base, 0.35);
    cairo_fill(cr);

    Color fill_col;
    double fill_a;
    Color ring_col;
    double ring_a;
    if (a->state == ST_ACTIVE) {
        fill_col = cv->bg_base;
        fill_a = 0.88;
        ring_col = cv->accent;
        ring_a = 0.55;
    } else {
        double p = ease_out(clamp01(a->ecol));
        Color tfill = cv->bg_base;
        double tfa = 0.88;
        Color tring = cv->accent;
        double tra = 0.55;
        if (a->state == ST_SUCCESS) {
            tfill = cv->success;
            tfa = 0.95;
            tring = cv->success;
            tra = 0.95;
        } else if (a->state == ST_FAILED) {
            tring = cv->error;
            tra = 0.90;
        } else {
            tring = cv->fg_secondary;
            tra = 0.55;
        }
        fill_col = color_lerp(cv->bg_base, tfill, p);
        fill_a = lerp_d(0.88, tfa, p);
        ring_col = color_lerp(cv->accent, tring, p);
        ring_a = lerp_d(0.55, tra, p);
    }

    cairo_new_path(cr);
    cairo_arc(cr, 0.0, 0.0, 16.0, 0.0, 2.0 * PI);
    set_rgba(cr, fill_col, fill_a);
    cairo_fill(cr);

    cairo_new_path(cr);
    cairo_arc(cr, 0.0, 0.0, 15.15, 0.0, 2.0 * PI);
    cairo_set_line_width(cr, 1.7);
    set_rgba(cr, ring_col, ring_a);
    cairo_stroke(cr);

    /* Spinner active; fades out over 120 ms on terminal */
    double sp_a = (a->state == ST_ACTIVE) ? 1.0 : (1.0 - a->e120);
    if (sp_a > 0.0001) {
        cairo_new_path(cr);
        cairo_arc(cr, 0.0, 0.0, 8.0, a->spin_angle, a->spin_angle + 1.5 * PI);
        cairo_set_line_width(cr, 2.4);
        cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
        set_rgba(cr, cv->accent_bright, sp_a);
        cairo_stroke(cr);

        cairo_new_path(cr);
        cairo_arc(cr, 0.0, 0.0, 1.2, 0.0, 2.0 * PI);
        set_rgba(cr, cv->accent, sp_a);
        cairo_fill(cr);
    }

    /* Terminal vector icon */
    if (a->state != ST_ACTIVE) {
        switch (a->state) {
        case ST_SUCCESS:
            draw_check_icon(cr, a->eanim, cv->ink_text);
            break;
        case ST_EMPTY:
            draw_doc_slash_icon(cr, a->eanim, cv->fg_secondary);
            break;
        case ST_FAILED:
            draw_alert_icon(cr, a->eanim, cv->error);
            break;
        case ST_CANCELLED:
            draw_x_icon(cr, a->eanim, cv->fg_secondary);
            break;
        default:
            break;
        }
    }
    cairo_restore(cr);
}

static void render_frame(cairo_t *cr, const Canvas *cv, State state,
                         double now, double t0, double term_t, double hold_ms)
{
    double scale = cv->scale;
    double sx = (double)cv->sx;
    double sy = (double)cv->sy;
    double sw = (double)cv->w;
    double sh = (double)cv->h;
    double elapsed = now - t0;
    if (elapsed < 0.0) elapsed = 0.0;
    double term_elapsed = (state == ST_ACTIVE) ? 0.0 : (now - term_t);
    if (term_elapsed < 0.0) term_elapsed = 0.0;

    Anim a;
    memset(&a, 0, sizeof(a));
    a.state = state;
    a.elapsed = elapsed;
    a.term_elapsed = term_elapsed;
    double anim_dur = (state == ST_CANCELLED) ? 120.0 : 160.0;
    if (cv->motion_on) {
        a.ecol = clamp01(term_elapsed / anim_dur);
        a.eanim = clamp01(term_elapsed / anim_dur);
        a.e120 = clamp01(term_elapsed / 120.0);
        a.e160 = clamp01(term_elapsed / 160.0);
        double sm = fmod(elapsed, 900.0);
        if (sm < 0.0) sm += 900.0;
        a.spin_angle = 2.0 * PI * (sm / 900.0);
        a.ent_p = ease_out(clamp01(elapsed / 160.0));
        a.retract_p = (state == ST_ACTIVE) ? 0.0 :
                      ease_out(clamp01(term_elapsed / 160.0));
    } else {
        a.ecol = 1.0;
        a.eanim = 1.0;
        a.e120 = 1.0;
        a.e160 = 1.0;
        a.spin_angle = -PI / 2.0;
        a.ent_p = 1.0;
        a.retract_p = (state == ST_ACTIVE) ? 0.0 : 1.0;
    }

    double global_alpha = 1.0;
    if (state != ST_ACTIVE && cv->motion_on) {
        double fe = term_elapsed - hold_ms;
        if (fe > 0.0) {
            global_alpha = 1.0 - ease_fade(clamp01(fe / 160.0));
        }
    }
    bool small = fmin(sw, sh) < 40.0 * scale;

    Color border_col, bracket_col, hair_col;
    double border_a, bracket_a, hair_a;
    if (state == ST_ACTIVE) {
        border_col = cv->accent;
        border_a = 0.90;
        bracket_col = cv->accent_bright;
        bracket_a = 0.95;
        hair_col = cv->accent;
        hair_a = 0.45;
    } else {
        Color tb, tk, th;
        double ba, ka, ha;
        if (state == ST_SUCCESS) {
            tb = cv->success; ba = 0.90;
            tk = cv->success; ka = 0.95;
            th = cv->success; ha = 0.45;
        } else if (state == ST_FAILED) {
            tb = cv->error; ba = 0.90;
            tk = cv->error; ka = 0.95;
            th = cv->error; ha = 0.45;
        } else {
            tb = cv->fg_secondary; ba = 0.50;
            tk = cv->fg_secondary; ka = 0.50;
            th = cv->fg_secondary; ha = 0.32;
        }
        double p = ease_out(a.ecol);
        border_col = color_lerp(cv->accent, tb, p);
        border_a = lerp_d(0.90, ba, p);
        bracket_col = color_lerp(cv->accent_bright, tk, p);
        bracket_a = lerp_d(0.95, ka, p);
        hair_col = color_lerp(cv->accent, th, p);
        hair_a = lerp_d(0.45, ha, p);
    }

    cairo_save(cr);
    cairo_identity_matrix(cr);
    cairo_reset_clip(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_rgba(cr, 0.0, 0.0, 0.0, 0.0);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);

    /* Subtle outer halo (skipped for tiny selections) */
    if (!small) {
        cairo_new_path(cr);
        cairo_rectangle(cr, sx, sy, sw, sh);
        cairo_set_line_width(cr, 6.0 * scale);
        set_rgba(cr, border_col, border_a * 0.08);
        cairo_stroke(cr);
        cairo_new_path(cr);
        cairo_rectangle(cr, sx, sy, sw, sh);
        cairo_set_line_width(cr, 3.0 * scale);
        set_rgba(cr, border_col, border_a * 0.14);
        cairo_stroke(cr);
    }

    /* Frozen crop inside selection, 1:1 */
    if (cv->crop) {
        cairo_save(cr);
        cairo_rectangle(cr, sx, sy, sw, sh);
        cairo_clip(cr);
        cairo_set_source_surface(cr, cv->crop, cv->crop_dx, cv->crop_dy);
        cairo_pattern_set_filter(cairo_get_source(cr), CAIRO_FILTER_NEAREST);
        cairo_paint(cr);
        cairo_restore(cr);
    }

    /* Scan line (active; fades out on terminal; never motion off) */
    double scan_a = 1.0;
    if (state != ST_ACTIVE) {
        scan_a = cv->motion_on ? (1.0 - a.e120) : 0.0;
    }
    if (cv->motion_on && scan_a > 0.0001 && !small) {
        double scan_elapsed = elapsed;
        draw_scanline(cr, cv, scan_elapsed, scan_a, sx, sy, sw, sh);
    }

    draw_border_and_hairline(cr, cv, sx, sy, sw, sh,
                             border_col, border_a, hair_col, hair_a, small);
    draw_brackets(cr, cv, sx, sy, sw, sh,
                  bracket_col, bracket_a, a.ent_p, a.retract_p);
    draw_badge(cr, cv, &a);

    if (global_alpha < 0.999999) {
        cairo_set_operator(cr, CAIRO_OPERATOR_DEST_IN);
        cairo_set_source_rgba(cr, 0.0, 0.0, 0.0, global_alpha);
        cairo_paint(cr);
    }
    cairo_restore(cr);
}

/* ------------------------------------------------------------------ */
/* Ready FIFO                                                          */
/* ------------------------------------------------------------------ */

static int write_ready_fifo(const char *path)
{
    double start = now_ms();
    int fd = -1;
    for (;;) {
        if (g_got_term) return -1;
        fd = open(path, O_WRONLY | O_NONBLOCK);
        if (fd >= 0) break;
        if (errno != ENXIO && errno != EINTR) {
            fprintf(stderr, "ocr-hud: open ready fifo failed: %s\n", strerror(errno));
            return -1;
        }
        if (now_ms() - start >= 500.0) {
            fprintf(stderr, "ocr-hud: ready fifo timed out: %s\n", path);
            return -1;
        }
        sleep_ms(5.0);
    }
    const char msg[] = "ready\n";
    size_t off = 0;
    while (off < sizeof(msg) - 1) {
        ssize_t n = write(fd, msg + off, sizeof(msg) - 1 - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            fprintf(stderr, "ocr-hud: write ready fifo failed: %s\n", strerror(errno));
            close(fd);
            return -1;
        }
        off += (size_t)n;
    }
    close(fd);
    return 0;
}

/* ------------------------------------------------------------------ */
/* Main                                                                */
/* ------------------------------------------------------------------ */

int main(int argc, char **argv)
{
    Config cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.accent = (Color)C_HEX(0x9ec8c0);
    cfg.accent_bright = (Color)C_HEX(0xb8dcd4);
    cfg.success = (Color)C_HEX(0x8fbf8f);
    cfg.error = (Color)C_HEX(0xcc6650);
    cfg.warn = (Color)C_HEX(0xd8a23c);
    cfg.fg = (Color)C_HEX(0xeae8e1);
    cfg.fg_secondary = (Color)C_HEX(0xa4aaa5);
    cfg.bg_base = (Color)C_HEX(0x131619);
    cfg.ink_text = (Color)C_HEX(0x111814);
    cfg.motion_on = true;

    bool seen_x = false, seen_y = false, seen_w = false, seen_h = false;
    bool seen_crop = false, seen_fifo = false, seen_parent = false;
    bool bad_args = false;

    for (int i = 1; i < argc && !bad_args; i++) {
        const char *arg = argv[i];
        if (strcmp(arg, "--help") == 0 || strncmp(arg, "--help=", 7) == 0) {
            usage(stdout);
            return 0;
        }
        if (strncmp(arg, "--", 2) != 0) {
            bad_args = true;
            break;
        }
        char name[64];
        const char *val = NULL;
        const char *eq = strchr(arg, '=');
        if (eq) {
            size_t len = (size_t)(eq - arg);
            if (len >= sizeof(name)) { bad_args = true; break; }
            memcpy(name, arg, len);
            name[len] = '\0';
            val = eq + 1;
        } else {
            if (strlen(arg) >= sizeof(name)) { bad_args = true; break; }
            strcpy(name, arg);
            if (i + 1 >= argc) { bad_args = true; break; }
            val = argv[++i];
        }

        if (strcmp(name, "--x") == 0) {
            if (!parse_int_str(val, &cfg.x)) { bad_args = true; break; }
            seen_x = true;
        } else if (strcmp(name, "--y") == 0) {
            if (!parse_int_str(val, &cfg.y)) { bad_args = true; break; }
            seen_y = true;
        } else if (strcmp(name, "--w") == 0) {
            if (!parse_int_str(val, &cfg.w)) { bad_args = true; break; }
            seen_w = true;
        } else if (strcmp(name, "--h") == 0) {
            if (!parse_int_str(val, &cfg.h)) { bad_args = true; break; }
            seen_h = true;
        } else if (strcmp(name, "--crop-bmp") == 0) {
            if (!val || !*val) { bad_args = true; break; }
            free(cfg.crop_bmp);
            cfg.crop_bmp = strdup(val);
            if (!cfg.crop_bmp) { bad_args = true; break; }
            seen_crop = true;
        } else if (strcmp(name, "--ready-fifo") == 0) {
            if (!val || !*val) { bad_args = true; break; }
            free(cfg.ready_fifo);
            cfg.ready_fifo = strdup(val);
            if (!cfg.ready_fifo) { bad_args = true; break; }
            seen_fifo = true;
        } else if (strcmp(name, "--parent-pid") == 0) {
            long v;
            if (!parse_long_str(val, &v) || v <= 0 || v > INT_MAX) {
                bad_args = true; break;
            }
            cfg.parent_pid = (pid_t)v;
            seen_parent = true;
        } else if (strcmp(name, "--accent") == 0) {
            cfg.accent = color_hex_default(val, (Color)C_HEX(0x9ec8c0));
        } else if (strcmp(name, "--accent-bright") == 0) {
            cfg.accent_bright = color_hex_default(val, (Color)C_HEX(0xb8dcd4));
        } else if (strcmp(name, "--success") == 0) {
            cfg.success = color_hex_default(val, (Color)C_HEX(0x8fbf8f));
        } else if (strcmp(name, "--error") == 0) {
            cfg.error = color_hex_default(val, (Color)C_HEX(0xcc6650));
        } else if (strcmp(name, "--warn") == 0) {
            cfg.warn = color_hex_default(val, (Color)C_HEX(0xd8a23c));
        } else if (strcmp(name, "--fg") == 0) {
            cfg.fg = color_hex_default(val, (Color)C_HEX(0xeae8e1));
        } else if (strcmp(name, "--fg-secondary") == 0) {
            cfg.fg_secondary = color_hex_default(val, (Color)C_HEX(0xa4aaa5));
        } else if (strcmp(name, "--bg-base") == 0) {
            cfg.bg_base = color_hex_default(val, (Color)C_HEX(0x131619));
        } else if (strcmp(name, "--ink-text") == 0) {
            cfg.ink_text = color_hex_default(val, (Color)C_HEX(0x111814));
        } else if (strcmp(name, "--motion") == 0) {
            if (!val) { bad_args = true; break; }
            if (strcmp(val, "on") == 0) cfg.motion_on = true;
            else if (strcmp(val, "off") == 0) cfg.motion_on = false;
            else { bad_args = true; break; }
        } else if (strcmp(name, "--hold-ms") == 0) {
            int v;
            if (!parse_int_str(val, &v) || v < 0) { bad_args = true; break; }
            cfg.hold_ms = v;
            cfg.has_hold = true;
        } else if (strcmp(name, "--error-hold-ms") == 0) {
            int v;
            if (!parse_int_str(val, &v) || v < 0) { bad_args = true; break; }
            cfg.err_hold_ms = v;
            cfg.has_err_hold = true;
        } else {
            bad_args = true;
            break;
        }
    }

    if (bad_args || !seen_x || !seen_y || !seen_w || !seen_h ||
        !seen_crop || !seen_fifo || !seen_parent ||
        cfg.w <= 0 || cfg.h <= 0) {
        usage(stderr);
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }

    Display *dpy = XOpenDisplay(NULL);
    if (!dpy) {
        fprintf(stderr, "ocr-hud: cannot open X display\n");
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }
    int screen = DefaultScreen(dpy);
    Window root = RootWindow(dpy, screen);
    int root_w = DisplayWidth(dpy, screen);
    int root_h = DisplayHeight(dpy, screen);
    double scale = get_ui_scale(dpy);

    XVisualInfo vinfo;
    if (!XMatchVisualInfo(dpy, screen, 32, TrueColor, &vinfo)) {
        fprintf(stderr, "ocr-hud: no 32-bit ARGB TrueColor visual\n");
        XCloseDisplay(dpy);
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }

    int pad = (int)lround(48.0 * scale);
    int win_x = cfg.x - pad;
    int win_y = cfg.y - pad;
    int win_r = cfg.x + cfg.w + pad;
    int win_b = cfg.y + cfg.h + pad;
    if (win_x < 0) win_x = 0;
    if (win_y < 0) win_y = 0;
    if (win_r > root_w) win_r = root_w;
    if (win_b > root_h) win_b = root_h;
    int win_w = win_r - win_x;
    int win_h = win_b - win_y;
    if (win_w <= 0 || win_h <= 0) {
        fprintf(stderr, "ocr-hud: selection does not intersect root\n");
        XCloseDisplay(dpy);
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }

    Canvas cv;
    memset(&cv, 0, sizeof(cv));
    cv.x = cfg.x; cv.y = cfg.y; cv.w = cfg.w; cv.h = cfg.h;
    cv.root_w = root_w; cv.root_h = root_h;
    cv.win_x = win_x; cv.win_y = win_y; cv.win_w = win_w; cv.win_h = win_h;
    cv.sx = cfg.x - win_x;
    cv.sy = cfg.y - win_y;
    cv.scale = scale;
    cv.accent = cfg.accent; cv.accent_bright = cfg.accent_bright;
    cv.success = cfg.success; cv.error = cfg.error; cv.warn = cfg.warn;
    cv.fg = cfg.fg; cv.fg_secondary = cfg.fg_secondary;
    cv.bg_base = cfg.bg_base; cv.ink_text = cfg.ink_text;
    cv.motion_on = cfg.motion_on;
    compute_badge_position(&cv);

    /* Visible selection ∩ root; read only that crop region */
    int vx0 = cfg.x > 0 ? cfg.x : 0;
    int vy0 = cfg.y > 0 ? cfg.y : 0;
    int vx1 = cfg.x + cfg.w < root_w ? cfg.x + cfg.w : root_w;
    int vy1 = cfg.y + cfg.h < root_h ? cfg.y + cfg.h : root_h;
    if (vx1 > vx0 && vy1 > vy0) {
        cv.crop = load_crop_surface(cfg.crop_bmp, vx0, vy0, vx1, vy1);
        cv.crop_dx = (double)(vx0 - win_x);
        cv.crop_dy = (double)(vy0 - win_y);
    }

    int shape_ev = 0, shape_err = 0;
    if (!XShapeQueryExtension(dpy, &shape_ev, &shape_err)) {
        fprintf(stderr, "ocr-hud: XShape extension unavailable\n");
        if (cv.crop) cairo_surface_destroy(cv.crop);
        XCloseDisplay(dpy);
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }

    Colormap cmap = XCreateColormap(dpy, root, vinfo.visual, AllocNone);
    if (!cmap) {
        fprintf(stderr, "ocr-hud: XCreateColormap failed\n");
        if (cv.crop) cairo_surface_destroy(cv.crop);
        XCloseDisplay(dpy);
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }
    XSetWindowAttributes attrs;
    memset(&attrs, 0, sizeof(attrs));
    attrs.colormap = cmap;
    attrs.border_pixel = 0;
    attrs.background_pixel = 0;
    attrs.override_redirect = True;
    unsigned long mask = CWColormap | CWBorderPixel | CWBackPixel | CWOverrideRedirect;
    Window win = XCreateWindow(dpy, root, win_x, win_y,
                               (unsigned)win_w, (unsigned)win_h, 0,
                               vinfo.depth, InputOutput, vinfo.visual, mask, &attrs);
    if (!win) {
        fprintf(stderr, "ocr-hud: XCreateWindow failed\n");
        XFreeColormap(dpy, cmap);
        if (cv.crop) cairo_surface_destroy(cv.crop);
        XCloseDisplay(dpy);
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }
    XStoreName(dpy, win, "ocr-hud");

    /* Empty input shape: click-through, no pointer/keyboard grab */
    XShapeCombineRectangles(dpy, win, ShapeInput, 0, 0, NULL, 0, ShapeSet, Unsorted);

    cairo_surface_t *xsurf = cairo_xlib_surface_create(dpy, win, vinfo.visual, win_w, win_h);
    if (cairo_surface_status(xsurf) != CAIRO_STATUS_SUCCESS) {
        fprintf(stderr, "ocr-hud: cairo xlib surface failed\n");
        cairo_surface_destroy(xsurf);
        XDestroyWindow(dpy, win);
        XFreeColormap(dpy, cmap);
        if (cv.crop) cairo_surface_destroy(cv.crop);
        XCloseDisplay(dpy);
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }
    cairo_t *xcr = cairo_create(xsurf);
    cairo_surface_t *back = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, win_w, win_h);
    if (cairo_surface_status(back) != CAIRO_STATUS_SUCCESS) {
        fprintf(stderr, "ocr-hud: backbuffer surface failed\n");
        cairo_destroy(xcr);
        cairo_surface_destroy(xsurf);
        cairo_surface_destroy(back);
        XDestroyWindow(dpy, win);
        XFreeColormap(dpy, cmap);
        if (cv.crop) cairo_surface_destroy(cv.crop);
        XCloseDisplay(dpy);
        free(cfg.crop_bmp);
        free(cfg.ready_fifo);
        return 1;
    }
    cairo_t *bcr = cairo_create(back);

    if (pipe(g_sig_pipe) == 0) {
        for (int i = 0; i < 2; i++) {
            int fl = fcntl(g_sig_pipe[i], F_GETFL, 0);
            if (fl >= 0) (void)fcntl(g_sig_pipe[i], F_SETFL, fl | O_NONBLOCK);
            int fdfl = fcntl(g_sig_pipe[i], F_GETFD, 0);
            if (fdfl >= 0) (void)fcntl(g_sig_pipe[i], F_SETFD, fdfl | FD_CLOEXEC);
        }
    } else {
        g_sig_pipe[0] = g_sig_pipe[1] = -1;
    }
    install_signal_handlers();

    XRaiseWindow(dpy, win);
    XMapWindow(dpy, win);

    double t0 = now_ms();
    double term_t = 0.0;
    double hold_ms = 0.0;
    State state = ST_ACTIVE;
    bool need_draw = true;
    bool first_frame = true;
    double frame_interval = 1000.0 / 60.0;
    double next_frame = t0;
    double last_parent_check = t0 - 200.0;
    int exit_code = 0;
    bool normal_exit = false;

    while (!normal_exit) {
        drain_signal_pipe();
        if (g_got_term) {
            exit_code = 0;
            break;
        }
        double now = now_ms();

        /* First terminal signal wins (recorded in handler). */
        if (state == ST_ACTIVE && g_term_sig != TERM_NONE) {
            switch (g_term_sig) {
            case TERM_SUCCESS: state = ST_SUCCESS; break;
            case TERM_EMPTY: state = ST_EMPTY; break;
            case TERM_FAILED: state = ST_FAILED; break;
            case TERM_CANCELLED: state = ST_CANCELLED; break;
            default: break;
            }
            if (state != ST_ACTIVE) {
                term_t = now;
                if (state == ST_FAILED) {
                    hold_ms = cfg.has_err_hold ? (double)cfg.err_hold_ms : 1600.0;
                } else if (state == ST_CANCELLED) {
                    hold_ms = cfg.has_hold ? (double)cfg.hold_ms : 300.0;
                } else {
                    hold_ms = cfg.has_hold ? (double)cfg.hold_ms : 1200.0;
                }
                need_draw = true;
            }
        }

        /* Parent liveness while active, every ~100ms. */
        if (state == ST_ACTIVE && now - last_parent_check >= 100.0) {
            last_parent_check = now;
            if (!parent_alive(cfg.parent_pid)) {
                state = ST_CANCELLED;
                term_t = now;
                hold_ms = 0.0; /* parent-death: quick fade & exit */
                need_draw = true;
            }
        }

        if (state != ST_ACTIVE) {
            double el = now - term_t;
            double total = hold_ms + (cfg.motion_on ? 160.0 : 0.0);
            if (el >= total) {
                normal_exit = true;
                break;
            }
        }

        bool animating = false;
        if (state == ST_ACTIVE) {
            animating = cfg.motion_on;
        } else if (cfg.motion_on) {
            double el = now - term_t;
            double trans_dur = (state == ST_CANCELLED) ? 120.0 : 160.0;
            /* Keep drawing one extra frame interval so the final settled
             * frame is actually painted before the static hold. */
            bool transition = el < trans_dur + frame_interval;
            bool fading = (el >= hold_ms && el < hold_ms + 160.0);
            animating = transition || fading;
        }

        bool time_to_draw = need_draw || (animating && now >= next_frame);
        if (time_to_draw) {
            render_frame(bcr, &cv, state, now, t0,
                         (state == ST_ACTIVE) ? 0.0 : term_t,
                         (state == ST_ACTIVE) ? 0.0 : hold_ms);
            cairo_surface_flush(back);

            cairo_save(xcr);
            cairo_identity_matrix(xcr);
            cairo_reset_clip(xcr);
            cairo_set_operator(xcr, CAIRO_OPERATOR_SOURCE);
            cairo_set_source_surface(xcr, back, 0, 0);
            cairo_pattern_set_filter(cairo_get_source(xcr), CAIRO_FILTER_NEAREST);
            cairo_paint(xcr);
            cairo_restore(xcr);
            cairo_surface_flush(xsurf);

            if (first_frame) {
                XSync(dpy, False);
                int rr = write_ready_fifo(cfg.ready_fifo);
                if (g_got_term) { exit_code = 0; break; }
                if (rr < 0) { exit_code = 1; break; }
                first_frame = false;
                need_draw = false;
                next_frame = now_ms() + frame_interval;
            } else {
                XFlush(dpy);
                need_draw = false;
                next_frame = now + frame_interval;
            }
        }

        /* Wait until next frame/expiry/signal. Static states sleep in
         * ~100ms chunks (<= parent poll cadence) and signals wake poll
         * immediately via the self-pipe. */
        double sleep_for;
        now = now_ms();
        if (state == ST_ACTIVE) {
            if (cfg.motion_on) {
                double dt = next_frame - now;
                if (dt < 0.0) dt = 0.0;
                sleep_for = dt;
            } else {
                sleep_for = 100.0;
            }
        } else {
            double el = now - term_t;
            double total = hold_ms + (cfg.motion_on ? 160.0 : 0.0);
            double rem = total - el;
            if (rem < 0.0) rem = 0.0;
            if (cfg.motion_on && animating) {
                double dt = next_frame - now;
                if (dt < 0.0) dt = 0.0;
                sleep_for = dt;
                if (rem < sleep_for) sleep_for = rem;
            } else {
                sleep_for = 100.0;
                if (rem < sleep_for) sleep_for = rem;
            }
        }
        if (sleep_for < 1.0) sleep_for = 1.0;
        if (sleep_for > 1000.0) sleep_for = 1000.0;
        wait_event_ms(sleep_for);
    }

    if (normal_exit || g_got_term) exit_code = 0;

    if (g_sig_pipe[0] >= 0) close(g_sig_pipe[0]);
    if (g_sig_pipe[1] >= 0) close(g_sig_pipe[1]);
    cairo_destroy(bcr);
    cairo_surface_destroy(back);
    cairo_destroy(xcr);
    cairo_surface_destroy(xsurf);
    XDestroyWindow(dpy, win);
    XFreeColormap(dpy, cmap);
    XCloseDisplay(dpy);
    if (cv.crop) cairo_surface_destroy(cv.crop);
    free(cfg.crop_bmp);
    free(cfg.ready_fifo);
    return exit_code;
}
