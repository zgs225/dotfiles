/* selection-overlay — self-drawn region selector over a frozen desktop.
 *
 * Shows the frozen full-desktop BMP 1:1 in a fullscreen override-redirect
 * window, grabs pointer+keyboard, and lets the user drag a selection:
 * clean rounded-rectangle frame with a soft celadon glow over a dimmed
 * scrim, plus a live size pill. On release prints "WxH+X+Y" (root coords).
 *
 * Rendering is double-buffered server-side: the frozen BMP is uploaded once
 * into a Pixmap (base), every drag frame draws into a second Pixmap (back)
 * and is presented with a single XCopyArea, so motion never exposes
 * intermediate paint states (no black flash / flicker).
 *
 * usage: selection-overlay FULL.bmp [--accent #RRGGBB]
 *          [--accent-bright #RRGGBB] [--bg-base #RRGGBB] [--fg #RRGGBB]
 * exit codes: 0 selected, 1 cancelled (Esc / right-click / tiny selection),
 *             2 bad args / startup / X error / killed by signal.
 * build: gcc -O2 -Wall -Wextra -Werror -o selection-overlay selection-overlay.c \
 *          $(pkg-config --cflags --libs cairo-xlib x11 xext xinerama) -lm
 */
#define _POSIX_C_SOURCE 200809L
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/cursorfont.h>
#include <X11/keysym.h>
#include <cairo/cairo-xlib.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "selection-draw.h"

/* Coalesce pointer motion into at most ~125 fps; the server-side pixmap
 * present itself is cheap, this only bounds redraw work on fast drags. */
#define FRAME_MIN_MS 8.0

static volatile sig_atomic_t g_got_signal = 0;
static volatile sig_atomic_t g_x_error = 0;
static int g_sig_pipe[2] = { -1, -1 };

static void on_signal(int sig)
{
    (void)sig;
    g_got_signal = 1;
    if (g_sig_pipe[1] >= 0) {
        ssize_t r = write(g_sig_pipe[1], "s", 1);
        (void)r;
    }
}

static int on_x_error(Display *dpy, XErrorEvent *ev)
{
    (void)dpy;
    (void)ev;
    g_x_error = 1;
    return 0;
}

static void on_x_io_error(Display *dpy, void *user_data)
{
    (void)dpy;
    (void)user_data;
    _exit(2);
}

/* ------------------------------------------------------------------ */
/* Time / numbers                                                      */
/* ------------------------------------------------------------------ */

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1.0e6;
}

static int clamp_int(int v, int lo, int hi)
{
    if (v < lo)
        return lo;
    if (v > hi)
        return hi;
    return v;
}

static double clamp_d(double v, double lo, double hi)
{
    if (v < lo)
        return lo;
    if (v > hi)
        return hi;
    return v;
}

/* ------------------------------------------------------------------ */
/* Colours / scale                                                     */
/* ------------------------------------------------------------------ */

typedef struct {
    double r, g, b;
} rgb_t;

static int parse_color(const char *s, rgb_t *out)
{
    if (!s || strlen(s) != 7 || s[0] != '#')
        return -1;
    for (int i = 1; i < 7; i++) {
        char c = s[i];
        int ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                 (c >= 'A' && c <= 'F');
        if (!ok)
            return -1;
    }
    unsigned v = (unsigned)strtoul(s + 1, NULL, 16);
    out->r = (double)((v >> 16) & 0xff) / 255.0;
    out->g = (double)((v >> 8) & 0xff) / 255.0;
    out->b = (double)(v & 0xff) / 255.0;
    return 0;
}

static double get_ui_scale(Display *dpy)
{
    double dpi = 0.0;
    const char *res = XResourceManagerString(dpy);
    if (res) {
        const char *p = res;
        while ((p = strstr(p, "Xft.dpi")) != NULL) {
            const char *q = p + 7;
            while (*q == ' ' || *q == '\t')
                q++;
            if (*q == ':') {
                q++;
                while (*q == ' ' || *q == '\t')
                    q++;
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
    double scale = (dpi > 0.0) ? dpi / SD_REF_DPI : 1.0;
    if (scale < 0.75)
        scale = 0.75;
    if (scale > 2.0)
        scale = 2.0;
    return scale;
}

/* ------------------------------------------------------------------ */
/* BMP loader (24/32 bpp, BI_RGB; bottom-up unless height is negative) */
/* ------------------------------------------------------------------ */

static unsigned int rd_u32(const unsigned char *p)
{
    return (unsigned int)p[0] | ((unsigned int)p[1] << 8) |
           ((unsigned int)p[2] << 16) | ((unsigned int)p[3] << 24);
}

static unsigned int rd_u16(const unsigned char *p)
{
    return (unsigned int)p[0] | ((unsigned int)p[1] << 8);
}

/* Returns a Cairo ARGB32 image surface (data owned by the surface via
 * create_for_data; caller destroys the surface). NULL on failure. */
static cairo_surface_t *load_bmp_surface(const char *path, int *out_w, int *out_h)
{
    FILE *f = fopen(path, "rb");
    if (!f)
        return NULL;
    unsigned char hdr[54];
    if (fread(hdr, 1, 54, f) != 54 || hdr[0] != 'B' || hdr[1] != 'M') {
        fclose(f);
        return NULL;
    }
    unsigned int off = rd_u32(hdr + 10);
    int w = (int)rd_u32(hdr + 18);
    int hraw = (int)rd_u32(hdr + 22);
    unsigned int planes = rd_u16(hdr + 26);
    unsigned int bits = rd_u16(hdr + 28);
    unsigned int comp = rd_u32(hdr + 30);
    int top_down = 0;
    int h = hraw;
    if (hraw < 0) {
        top_down = 1;
        h = -hraw;
    }
    if (planes != 1 || comp != 0 || w <= 0 || h <= 0 ||
        (bits != 24 && bits != 32) || off < 54) {
        fclose(f);
        return NULL;
    }
    size_t stride = (((size_t)w * bits / 8) + 3) & ~(size_t)3;
    unsigned char *raw = malloc(stride * (size_t)h);
    if (!raw) {
        fclose(f);
        return NULL;
    }
    if (fseek(f, (long)off, SEEK_SET) != 0 ||
        fread(raw, 1, stride * (size_t)h, f) != stride * (size_t)h) {
        free(raw);
        fclose(f);
        return NULL;
    }
    fclose(f);

    /* Cairo ARGB32 in memory (little-endian) is B,G,R,A — same byte order
     * as the BMP pixel layout; force alpha to opaque. */
    unsigned char *px = malloc((size_t)w * (size_t)h * 4);
    if (!px) {
        free(raw);
        return NULL;
    }
    for (int y = 0; y < h; y++) {
        const unsigned char *src = raw + (size_t)(top_down ? y : (h - 1 - y)) * stride;
        unsigned char *dst = px + (size_t)y * (size_t)w * 4;
        if (bits == 24) {
            for (int x = 0; x < w; x++) {
                dst[x * 4 + 0] = src[x * 3 + 0];
                dst[x * 4 + 1] = src[x * 3 + 1];
                dst[x * 4 + 2] = src[x * 3 + 2];
                dst[x * 4 + 3] = 0xff;
            }
        } else {
            for (int x = 0; x < w; x++) {
                dst[x * 4 + 0] = src[x * 4 + 0];
                dst[x * 4 + 1] = src[x * 4 + 1];
                dst[x * 4 + 2] = src[x * 4 + 2];
                dst[x * 4 + 3] = 0xff;
            }
        }
    }
    free(raw);
    cairo_surface_t *surf = cairo_image_surface_create_for_data(
        px, CAIRO_FORMAT_ARGB32, w, h, w * 4);
    if (cairo_surface_status(surf) != CAIRO_STATUS_SUCCESS) {
        cairo_surface_destroy(surf);
        free(px);
        return NULL;
    }
    cairo_surface_set_user_data(surf, NULL, px, (cairo_destroy_func_t)free);
    *out_w = w;
    *out_h = h;
    return surf;
}

/* ------------------------------------------------------------------ */
/* Drawing                                                             */
/* ------------------------------------------------------------------ */

typedef struct {
    cairo_surface_t *base;      /* server-side pixmap with frozen desktop */
    int screen_w, screen_h;
    double scale;
    rgb_t accent, accent_bright, bg_base, fg;
    int dragging;
    int anchor_x, anchor_y, cur_x, cur_y;
} overlay_t;

/* Glass pill: bg@0.86 fill, fg@0.16 1px edge, full radius. */
static void draw_glass_pill(cairo_t *cr, double x, double y, double w, double h,
                            const rgb_t *bg, const rgb_t *fg)
{
    double r = h * 0.5;
    cairo_save(cr);
    cairo_set_source_rgba(cr, bg->r, bg->g, bg->b, 0.86);
    sd_round_rect_path(cr, x, y, w, h, r);
    cairo_fill(cr);
    cairo_set_source_rgba(cr, fg->r, fg->g, fg->b, 0.16);
    cairo_set_line_width(cr, 1.0);
    sd_round_rect_path(cr, x + 0.5, y + 0.5, w - 1.0, h - 1.0,
                       r > 0.5 ? r - 0.5 : 0.0);
    cairo_stroke(cr);
    cairo_restore(cr);
}

static void draw_scrim(cairo_t *cr, const overlay_t *ov, double alpha)
{
    cairo_save(cr);
    cairo_set_source_rgba(cr, ov->bg_base.r, ov->bg_base.g, ov->bg_base.b, alpha);
    cairo_rectangle(cr, 0.0, 0.0, (double)ov->screen_w, (double)ov->screen_h);
    cairo_fill(cr);
    cairo_restore(cr);
}

static void draw_hint(cairo_t *cr, const overlay_t *ov)
{
    double sw = (double)ov->screen_w;
    double sh = (double)ov->screen_h;
    double scale = ov->scale;
    const char *text = "拖动选区  ·  Esc 取消";

    cairo_select_font_face(cr, "Source Han Sans CN",
                           CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(cr, 14.5 * scale);
    cairo_text_extents_t ext;
    cairo_text_extents(cr, text, &ext);

    double pad_x = 16.0 * scale;
    double pad_y = 8.5 * scale;
    double pw = ext.width + 2.0 * pad_x;
    double ph = ext.height + 2.0 * pad_y;
    double px = clamp_d((sw - pw) * 0.5, 6.0 * scale, sw - pw - 6.0 * scale);
    double py = clamp_d(26.0 * scale, 6.0 * scale, sh - ph - 6.0 * scale);

    draw_glass_pill(cr, px, py, pw, ph, &ov->bg_base, &ov->fg);
    cairo_set_source_rgba(cr, ov->fg.r, ov->fg.g, ov->fg.b, 0.92);
    cairo_move_to(cr, px + pad_x - ext.x_bearing, py + pad_y - ext.y_bearing);
    cairo_show_text(cr, text);
}

static void draw_frame(cairo_t *cr, const overlay_t *ov)
{
    double sw = (double)ov->screen_w;
    double sh = (double)ov->screen_h;
    double scale = ov->scale;

    /* Reset the back buffer to the frozen desktop (server-side copy). */
    cairo_save(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_surface(cr, ov->base, 0.0, 0.0);
    cairo_paint(cr);
    cairo_restore(cr);

    if (!ov->dragging) {
        draw_scrim(cr, ov, 0.32);
        draw_hint(cr, ov);
        return;
    }

    int x1 = ov->anchor_x < ov->cur_x ? ov->anchor_x : ov->cur_x;
    int x2 = ov->anchor_x < ov->cur_x ? ov->cur_x : ov->anchor_x;
    int y1 = ov->anchor_y < ov->cur_y ? ov->anchor_y : ov->cur_y;
    int y2 = ov->anchor_y < ov->cur_y ? ov->cur_y : ov->anchor_y;
    double sx = (double)x1, sy = (double)y1;
    double sel_w = (double)(x2 - x1);
    double sel_h = (double)(y2 - y1);

    if (sel_w < 1.0 || sel_h < 1.0) {
        draw_scrim(cr, ov, 0.38);
        return;
    }

    /* Frame geometry: a 6px total stroke (2px accent over a 4px dark
     * keyline) centred on the expanded rect; its inner edge lines up with
     * the exact crop boundary, so no stroke intrudes into the selection. */
    double pad_out = 0.5 * (SD_STROKE_RIM + 2.0 * SD_STROKE_RIM) * scale;
    double ex = sx - pad_out;
    double ey = sy - pad_out;
    double ew = sel_w + 2.0 * pad_out;
    double eh = sel_h + 2.0 * pad_out;
    /* Radius 8 reference px: the aperture corner still clears the exact crop
     * corner at the 3px inward frame offset. */
    double radius = SD_RADIUS_SM;
    double scrim_alpha = 0.38;

    sd_fill_dim_aperture(cr, 0.0, 0.0, sw, sh, ex, ey, ew, eh,
                         radius * scale,
                         ov->bg_base.r, ov->bg_base.g, ov->bg_base.b,
                         scrim_alpha);

    /* Soft outer glow (two low-alpha strokes), modern and unobtrusive. */
    cairo_save(cr);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    sd_round_rect_path(cr, ex, ey, ew, eh, radius * scale);
    cairo_set_source_rgba(cr, ov->accent.r, ov->accent.g, ov->accent.b, 0.10);
    cairo_set_line_width(cr, 16.0 * scale);
    cairo_stroke_preserve(cr);
    cairo_set_source_rgba(cr, ov->accent_bright.r, ov->accent_bright.g,
                          ov->accent_bright.b, 0.14);
    cairo_set_line_width(cr, 8.0 * scale);
    cairo_stroke(cr);
    cairo_restore(cr);

    /* Clean rounded-rectangle border: 2px accent over a 4px dark keyline. */
    sd_draw_round_frame(cr, ex, ey, ew, eh, scale,
                        radius, SD_STROKE_RIM, SD_STROKE_RIM,
                        ov->accent_bright.r, ov->accent_bright.g,
                        ov->accent_bright.b, 0.96,
                        ov->bg_base.r, ov->bg_base.g, ov->bg_base.b, 0.55,
                        0.0, 0.0, 0.0, 0.0, 1, 0);

    /* Size pill: accent dot + tabular dimensions, below the selection
     * (flips above when there is no room) and clamped on-screen. */
    char label[64];
    snprintf(label, sizeof(label), "%d × %d", (int)sel_w, (int)sel_h);
    cairo_select_font_face(cr, "Inter",
                           CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(cr, 13.0 * scale);
    cairo_text_extents_t ext;
    cairo_text_extents(cr, label, &ext);
    double dot = 4.5 * scale;
    double dot_gap = 8.0 * scale;
    double pad_x = 12.0 * scale;
    double pad_y = 7.0 * scale;
    double bw = ext.width + dot + dot_gap + 2.0 * pad_x;
    double bh = ext.height + 2.0 * pad_y;
    double bx = sx + sel_w * 0.5 - bw * 0.5;
    double by = ey + eh + 10.0 * scale;
    if (by + bh > sh - 6.0 * scale)
        by = ey - 10.0 * scale - bh;
    bx = clamp_d(bx, 6.0 * scale, sw - bw - 6.0 * scale);
    by = clamp_d(by, 6.0 * scale, sh - bh - 6.0 * scale);
    if (bw > 0.0 && bh > 0.0) {
        draw_glass_pill(cr, bx, by, bw, bh, &ov->bg_base, &ov->fg);
        cairo_set_source_rgba(cr, ov->accent_bright.r, ov->accent_bright.g,
                              ov->accent_bright.b, 0.95);
        cairo_new_path(cr);
        cairo_arc(cr, bx + pad_x + dot * 0.5, by + bh * 0.5, dot * 0.5,
                  0.0, 2.0 * 3.14159265358979323846);
        cairo_fill(cr);
        cairo_set_source_rgba(cr, ov->fg.r, ov->fg.g, ov->fg.b, 0.96);
        cairo_move_to(cr,
                      bx + pad_x + dot + dot_gap - ext.x_bearing,
                      by + pad_y - ext.y_bearing);
        cairo_show_text(cr, label);
    }
}

static void redraw(cairo_t *cr, const overlay_t *ov)
{
    cairo_save(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);
    draw_frame(cr, ov);
    cairo_restore(cr);
    cairo_surface_flush(cairo_get_target(cr));
}

/* ------------------------------------------------------------------ */
/* Main                                                                */
/* ------------------------------------------------------------------ */

static void usage(FILE *out)
{
    fprintf(out,
        "usage: selection-overlay FULL.bmp [--accent #RRGGBB]"
        " [--accent-bright #RRGGBB] [--bg-base #RRGGBB] [--fg #RRGGBB]\n");
}

int main(int argc, char **argv)
{
    const char *bmp_path = NULL;
    rgb_t accent = { 0x9e / 255.0, 0xc8 / 255.0, 0xc0 / 255.0 };
    rgb_t accent_bright = { 0xb8 / 255.0, 0xdc / 255.0, 0xd4 / 255.0 };
    rgb_t bg_base = { 0x13 / 255.0, 0x16 / 255.0, 0x19 / 255.0 };
    rgb_t fg = { 0xea / 255.0, 0xe8 / 255.0, 0xe1 / 255.0 };

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--accent") == 0 || strcmp(a, "--accent-bright") == 0 ||
            strcmp(a, "--bg-base") == 0 || strcmp(a, "--fg") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "selection-overlay: %s needs a value\n", a);
                usage(stderr);
                return 2;
            }
            rgb_t *dst = strcmp(a, "--accent") == 0 ? &accent
                       : strcmp(a, "--accent-bright") == 0 ? &accent_bright
                       : strcmp(a, "--bg-base") == 0 ? &bg_base : &fg;
            if (parse_color(argv[++i], dst) != 0) {
                fprintf(stderr, "selection-overlay: bad color '%s' (want #RRGGBB)\n",
                        argv[i]);
                return 2;
            }
        } else if (strcmp(a, "-h") == 0 || strcmp(a, "--help") == 0) {
            usage(stdout);
            return 0;
        } else if (a[0] == '-' && a[1] != '\0') {
            fprintf(stderr, "selection-overlay: unknown option '%s'\n", a);
            usage(stderr);
            return 2;
        } else if (!bmp_path) {
            bmp_path = a;
        } else {
            fprintf(stderr, "selection-overlay: unexpected argument '%s'\n", a);
            usage(stderr);
            return 2;
        }
    }
    if (!bmp_path) {
        fprintf(stderr, "selection-overlay: missing FULL.bmp\n");
        usage(stderr);
        return 2;
    }

    if (pipe(g_sig_pipe) != 0) {
        perror("selection-overlay: pipe");
        return 2;
    }
    int fl = fcntl(g_sig_pipe[0], F_GETFL, 0);
    if (fl >= 0)
        (void)fcntl(g_sig_pipe[0], F_SETFL, fl | O_NONBLOCK);
    fl = fcntl(g_sig_pipe[1], F_GETFL, 0);
    if (fl >= 0)
        (void)fcntl(g_sig_pipe[1], F_SETFL, fl | O_NONBLOCK);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    if (sigaction(SIGTERM, &sa, NULL) != 0 || sigaction(SIGINT, &sa, NULL) != 0) {
        perror("selection-overlay: sigaction");
        return 2;
    }
    signal(SIGPIPE, SIG_IGN);

    int exit_code = 2;
    Display *dpy = NULL;
    Window root = 0, win = 0;
    Pixmap base_pm = 0, back_pm = 0;
    GC gc = NULL;
    Cursor cursor = 0;
    cairo_surface_t *img = NULL;
    cairo_surface_t *base_surf = NULL;
    cairo_surface_t *back_surf = NULL;
    cairo_t *cr = NULL;
    int grabbed_pointer = 0;
    int grabbed_keyboard = 0;

    dpy = XOpenDisplay(NULL);
    if (!dpy) {
        fprintf(stderr, "selection-overlay: cannot open display\n");
        return 2;
    }
    XSetErrorHandler(on_x_error);
    XSetIOErrorExitHandler(dpy, on_x_io_error, NULL);

    int scr = DefaultScreen(dpy);
    int screen_w = DisplayWidth(dpy, scr);
    int screen_h = DisplayHeight(dpy, scr);
    if (screen_w <= 0 || screen_h <= 0 || DefaultDepth(dpy, scr) != 24) {
        fprintf(stderr, "selection-overlay: unsupported screen/depth\n");
        goto cleanup;
    }
    root = RootWindow(dpy, scr);
    Visual *visual = DefaultVisual(dpy, scr);

    int bmp_w = 0, bmp_h = 0;
    img = load_bmp_surface(bmp_path, &bmp_w, &bmp_h);
    if (!img) {
        fprintf(stderr, "selection-overlay: cannot read bmp '%s'\n", bmp_path);
        goto cleanup;
    }
    if (bmp_w != screen_w || bmp_h != screen_h) {
        fprintf(stderr, "selection-overlay: bmp %dx%d != screen %dx%d (drawing 1:1 anyway)\n",
                bmp_w, bmp_h, screen_w, screen_h);
    }

    /* Upload the frozen desktop ONCE into a server-side pixmap. */
    base_pm = XCreatePixmap(dpy, root, (unsigned)screen_w,
                            (unsigned)screen_h, 24);
    if (!base_pm) {
        fprintf(stderr, "selection-overlay: cannot create base pixmap\n");
        goto cleanup;
    }
    base_surf = cairo_xlib_surface_create(dpy, base_pm, visual,
                                          screen_w, screen_h);
    if (cairo_surface_status(base_surf) != CAIRO_STATUS_SUCCESS) {
        fprintf(stderr, "selection-overlay: cannot create base surface\n");
        goto cleanup;
    }
    cairo_t *bcr = cairo_create(base_surf);
    if (cairo_status(bcr) != CAIRO_STATUS_SUCCESS) {
        fprintf(stderr, "selection-overlay: cannot create base cairo context\n");
        cairo_destroy(bcr);
        goto cleanup;
    }
    cairo_set_source_rgb(bcr, bg_base.r, bg_base.g, bg_base.b);
    cairo_paint(bcr);
    cairo_set_source_surface(bcr, img, 0.0, 0.0);
    cairo_paint(bcr);
    cairo_destroy(bcr);
    cairo_surface_flush(base_surf);
    cairo_surface_destroy(img);
    img = NULL;

    /* Back buffer pixmap: every drag frame is composited here server-side. */
    back_pm = XCreatePixmap(dpy, root, (unsigned)screen_w,
                            (unsigned)screen_h, 24);
    if (!back_pm) {
        fprintf(stderr, "selection-overlay: cannot create back pixmap\n");
        goto cleanup;
    }
    back_surf = cairo_xlib_surface_create(dpy, back_pm, visual,
                                          screen_w, screen_h);
    if (cairo_surface_status(back_surf) != CAIRO_STATUS_SUCCESS) {
        fprintf(stderr, "selection-overlay: cannot create back surface\n");
        goto cleanup;
    }
    cr = cairo_create(back_surf);
    if (cairo_status(cr) != CAIRO_STATUS_SUCCESS) {
        fprintf(stderr, "selection-overlay: cannot create cairo context\n");
        goto cleanup;
    }

    overlay_t ov;
    memset(&ov, 0, sizeof(ov));
    ov.base = base_surf;
    ov.screen_w = screen_w;
    ov.screen_h = screen_h;
    ov.scale = get_ui_scale(dpy);
    ov.accent = accent;
    ov.accent_bright = accent_bright;
    ov.bg_base = bg_base;
    ov.fg = fg;

    /* Draw the first frame before mapping: no startup flash. */
    redraw(cr, &ov);

    XSetWindowAttributes attr;
    memset(&attr, 0, sizeof(attr));
    attr.override_redirect = True;
    attr.background_pixmap = back_pm;
    attr.event_mask = ButtonPressMask | ButtonReleaseMask | PointerMotionMask |
                      KeyPressMask | ExposureMask;
    win = XCreateWindow(dpy, root, 0, 0, (unsigned)screen_w,
                        (unsigned)screen_h, 0, 24, InputOutput, visual,
                        CWOverrideRedirect | CWBackPixmap | CWEventMask,
                        &attr);
    if (!win) {
        fprintf(stderr, "selection-overlay: cannot create window\n");
        goto cleanup;
    }
    XClassHint class_hint;
    class_hint.res_name = (char *)"selection-overlay";
    class_hint.res_class = (char *)"selection-overlay";
    XSetClassHint(dpy, win, &class_hint);
    XStoreName(dpy, win, "selection-overlay");

    gc = XCreateGC(dpy, win, 0, NULL);
    if (!gc) {
        fprintf(stderr, "selection-overlay: cannot create GC\n");
        goto cleanup;
    }
    XMapWindow(dpy, win);
    XCopyArea(dpy, back_pm, win, gc, 0, 0,
              (unsigned)screen_w, (unsigned)screen_h, 0, 0);
    XSync(dpy, False);
    if (g_x_error) {
        fprintf(stderr, "selection-overlay: X error creating/mapping window\n");
        goto cleanup;
    }

    cursor = XCreateFontCursor(dpy, XC_crosshair);
    int grab_ok = 0;
    for (int tries = 0; tries < 100 && !g_got_signal; tries++) {
        int pr = XGrabPointer(dpy, root, False,
                              ButtonPressMask | ButtonReleaseMask | PointerMotionMask,
                              GrabModeAsync, GrabModeAsync, win, cursor, CurrentTime);
        if (pr == GrabSuccess)
            grabbed_pointer = 1;
        int kr = XGrabKeyboard(dpy, root, False,
                               GrabModeAsync, GrabModeAsync, CurrentTime);
        if (kr == GrabSuccess)
            grabbed_keyboard = 1;
        if (grabbed_pointer && grabbed_keyboard) {
            grab_ok = 1;
            break;
        }
        if (grabbed_pointer) {
            XUngrabPointer(dpy, CurrentTime);
            grabbed_pointer = 0;
        }
        if (grabbed_keyboard) {
            XUngrabKeyboard(dpy, CurrentTime);
            grabbed_keyboard = 0;
        }
        struct timespec ts = { 0, 10 * 1000 * 1000 };
        nanosleep(&ts, NULL);
    }
    if (!grab_ok || g_got_signal) {
        fprintf(stderr, "selection-overlay: cannot grab pointer/keyboard\n");
        goto cleanup;
    }

    exit_code = 2;
    int done = 0;
    int dirty = 0;
    int expose = 0;
    double last_draw = now_ms();
    int xfd = ConnectionNumber(dpy);

    while (!done) {
        if (g_x_error) {
            fprintf(stderr, "selection-overlay: X error in event loop\n");
            exit_code = 2;
            break;
        }
        int timeout = -1;
        if (dirty) {
            double wait = FRAME_MIN_MS - (now_ms() - last_draw);
            timeout = wait > 0.0 ? (int)(wait + 0.999) : 0;
        }
        struct pollfd pfds[2];
        pfds[0].fd = xfd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        pfds[1].fd = g_sig_pipe[0];
        pfds[1].events = POLLIN;
        pfds[1].revents = 0;
        int pr = poll(pfds, 2, timeout);
        if (pr < 0) {
            if (errno == EINTR)
                continue;
            fprintf(stderr, "selection-overlay: poll failed\n");
            exit_code = 2;
            break;
        }
        if (g_got_signal || (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            fprintf(stderr, "selection-overlay: terminated by signal\n");
            exit_code = 2;
            break;
        }
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            while (XPending(dpy) > 0) {
                XEvent ev;
                XNextEvent(dpy, &ev);
                switch (ev.type) {
                case Expose:
                    if (ev.xexpose.count == 0)
                        expose = 1;
                    break;
                case ButtonPress:
                    if (ev.xbutton.button == 3) {
                        fprintf(stderr, "selection-overlay: cancelled (right button)\n");
                        exit_code = 1;
                        done = 1;
                    } else if (ev.xbutton.button == 1 && !ov.dragging) {
                        ov.dragging = 1;
                        ov.anchor_x = ov.cur_x =
                            clamp_int(ev.xbutton.x_root, 0, screen_w - 1);
                        ov.anchor_y = ov.cur_y =
                            clamp_int(ev.xbutton.y_root, 0, screen_h - 1);
                        dirty = 1;
                    }
                    break;
                case MotionNotify:
                    if (ov.dragging) {
                        ov.cur_x = clamp_int(ev.xmotion.x_root, 0, screen_w - 1);
                        ov.cur_y = clamp_int(ev.xmotion.y_root, 0, screen_h - 1);
                        dirty = 1;
                    }
                    break;
                case ButtonRelease:
                    if (ev.xbutton.button == 1 && ov.dragging) {
                        ov.cur_x = clamp_int(ev.xbutton.x_root, 0, screen_w - 1);
                        ov.cur_y = clamp_int(ev.xbutton.y_root, 0, screen_h - 1);
                        int x1 = ov.anchor_x < ov.cur_x ? ov.anchor_x : ov.cur_x;
                        int x2 = ov.anchor_x < ov.cur_x ? ov.cur_x : ov.anchor_x;
                        int y1 = ov.anchor_y < ov.cur_y ? ov.anchor_y : ov.cur_y;
                        int y2 = ov.anchor_y < ov.cur_y ? ov.cur_y : ov.anchor_y;
                        int w = x2 - x1;
                        int h = y2 - y1;
                        if (w < 8 || h < 8) {
                            fprintf(stderr, "selection-overlay: cancelled (too small %dx%d)\n",
                                    w, h);
                            exit_code = 1;
                        } else {
                            printf("%dx%d+%d+%d\n", w, h, x1, y1);
                            fflush(stdout);
                            fprintf(stderr, "selection-overlay: selected %dx%d+%d+%d\n",
                                    w, h, x1, y1);
                            exit_code = 0;
                        }
                        done = 1;
                    }
                    break;
                case KeyPress: {
                    KeySym ks = XLookupKeysym(&ev.xkey, 0);
                    if (ks == XK_Escape) {
                        fprintf(stderr, "selection-overlay: cancelled (Escape)\n");
                        exit_code = 1;
                        done = 1;
                    }
                    break;
                }
                default:
                    break;
                }
                if (done)
                    break;
            }
        }
        if (done)
            break;
        if (dirty && (now_ms() - last_draw) >= FRAME_MIN_MS) {
            redraw(cr, &ov);
            XCopyArea(dpy, back_pm, win, gc, 0, 0,
                      (unsigned)screen_w, (unsigned)screen_h, 0, 0);
            XFlush(dpy);
            last_draw = now_ms();
            dirty = 0;
            expose = 0;
        }
        if (expose) {
            XCopyArea(dpy, back_pm, win, gc, 0, 0,
                      (unsigned)screen_w, (unsigned)screen_h, 0, 0);
            XFlush(dpy);
            expose = 0;
        }
    }

cleanup:
    if (dpy) {
        if (grabbed_pointer)
            XUngrabPointer(dpy, CurrentTime);
        if (grabbed_keyboard)
            XUngrabKeyboard(dpy, CurrentTime);
        if (cr)
            cairo_destroy(cr);
        if (back_surf)
            cairo_surface_destroy(back_surf);
        if (base_surf)
            cairo_surface_destroy(base_surf);
        if (img)
            cairo_surface_destroy(img);
        if (cursor)
            XFreeCursor(dpy, cursor);
        if (gc)
            XFreeGC(dpy, gc);
        if (win)
            XDestroyWindow(dpy, win);
        if (back_pm)
            XFreePixmap(dpy, back_pm);
        if (base_pm)
            XFreePixmap(dpy, base_pm);
        XCloseDisplay(dpy);
    }
    return exit_code;
}
