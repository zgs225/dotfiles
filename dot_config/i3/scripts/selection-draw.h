/* selection-draw.h - Stroke & Corner System helpers for Cairo selection overlays.
 * Pure header: depends only on <cairo/cairo.h> (pkg-config cairo / cairo-xlib).
 * All sizes are in reference pixels at SD_REF_DPI; multiply by `scale`
 * (= dpi / SD_REF_DPI) at call sites via the scale parameters below.
 */
#ifndef SELECTION_DRAW_H
#define SELECTION_DRAW_H

#include <cairo/cairo.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define SD_REF_DPI 168.0
#define SD_STROKE_HAIRLINE 1.0
#define SD_STROKE_RIM 2.0
#define SD_STROKE_BOLD 3.0
#define SD_STROKE_KEYLINE 4.0
#define SD_RADIUS_XS 6.0
#define SD_RADIUS_SM 8.0
#define SD_RADIUS_MD 12.0
#define SD_RADIUS_LG 14.0
#define SD_RADIUS_XL 16.0
#define SD_ARC_BRACKET_RADIUS 8.0

static inline double sd_clamp_nonnegative(double v)
{
    return v < 0.0 ? 0.0 : v;
}

static inline double sd_clamp_radius(double w, double h, double r)
{
    double max_r = (w < h ? w : h) * 0.5;
    if (max_r < 0.0)
        max_r = 0.0;
    if (r > max_r)
        r = max_r;
    return r < 0.0 ? 0.0 : r;
}

/* Append a rounded-rectangle path (not closed until stroked/filled by caller).
 * r <= 0 falls back to a plain rectangle; r is clamped to min(w,h)/2. */
static inline void sd_round_rect_path(cairo_t *cr, double x, double y,
                                      double w, double h, double r)
{
    if (!cr || w <= 0.0 || h <= 0.0)
        return;
    r = sd_clamp_radius(w, h, r);
    if (r <= 0.0) {
        cairo_move_to(cr, x, y);
        cairo_line_to(cr, x + w, y);
        cairo_line_to(cr, x + w, y + h);
        cairo_line_to(cr, x, y + h);
        cairo_close_path(cr);
        return;
    }
    cairo_move_to(cr, x + r, y);
    cairo_line_to(cr, x + w - r, y);
    cairo_arc(cr, x + w - r, y + r, r, -M_PI / 2.0, 0.0);
    cairo_line_to(cr, x + w, y + h - r);
    cairo_arc(cr, x + w - r, y + h - r, r, 0.0, M_PI / 2.0);
    cairo_line_to(cr, x + r, y + h);
    cairo_arc(cr, x + r, y + h - r, r, M_PI / 2.0, M_PI);
    cairo_line_to(cr, x, y + r);
    cairo_arc(cr, x + r, y + r, r, M_PI, 3.0 * M_PI / 2.0);
    cairo_close_path(cr);
}

/* Double-layer selection frame centred on the (sx,sy,sw,sh) path:
 * 1) optional keyline: same path, width (border_w + 2*keyline_w)*scale,
 * 2) main border: width border_w*scale, colour (main_r,main_g,main_b,main_a),
 * 3) optional hairline inset 3*scale inside, 1*scale wide.
 * radius is in reference px and multiplied by scale. Round joins/caps. */
static inline void sd_draw_round_frame(
    cairo_t *cr, double sx, double sy, double sw, double sh, double scale,
    double radius, double border_w, double keyline_w,
    double main_r, double main_g, double main_b, double main_a,
    double key_r, double key_g, double key_b, double key_a,
    double hair_r, double hair_g, double hair_b, double hair_a,
    int draw_keyline, int draw_hairline)
{
    if (!cr || sw <= 0.0 || sh <= 0.0 || scale <= 0.0)
        return;
    double r = radius * scale;
    double bw = sd_clamp_nonnegative(border_w) * scale;
    double kw = sd_clamp_nonnegative(keyline_w);

    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);

    if (draw_keyline && kw > 0.0) {
        cairo_set_source_rgba(cr, key_r, key_g, key_b, key_a);
        cairo_set_line_width(cr, bw + 2.0 * kw * scale);
        sd_round_rect_path(cr, sx, sy, sw, sh, r);
        cairo_stroke(cr);
    }
    if (bw > 0.0) {
        cairo_set_source_rgba(cr, main_r, main_g, main_b, main_a);
        cairo_set_line_width(cr, bw);
        sd_round_rect_path(cr, sx, sy, sw, sh, r);
        cairo_stroke(cr);
    }
    if (draw_hairline) {
        double inset = 3.0 * scale;
        double iw = sw - 2.0 * inset;
        double ih = sh - 2.0 * inset;
        if (iw > 0.0 && ih > 0.0) {
            double hr = r - inset;
            if (hr < 0.0)
                hr = 0.0;
            cairo_set_source_rgba(cr, hair_r, hair_g, hair_b, hair_a);
            cairo_set_line_width(cr, 1.0 * scale);
            sd_round_rect_path(cr, sx + inset, sy + inset, iw, ih, hr);
            cairo_stroke(cr);
        }
    }
}

/* One quarter-arc bracket at a rect corner, offset outward by gap*scale.
 * sx_sign/sy_sign point outward (-1 left/top, +1 right/bottom). The arc
 * (radius arc_radius*scale) replaces the sharp L vertex; arms of length
 * arm_len*scale extend from the arc ends along the rect edges, inward. */
static inline void sd_draw_one_bracket(cairo_t *cr, double corner_x,
                                       double corner_y, int sx_sign,
                                       int sy_sign, double scale, double gap,
                                       double arm_len, double arc_radius)
{
    double a = sd_clamp_nonnegative(arc_radius) * scale;
    double arm = sd_clamp_nonnegative(arm_len) * scale;
    if (a <= 0.0)
        a = 1.0 * scale;
    (void)gap; /* outward offset already folded into corner_x/corner_y */

    double cx = corner_x - sx_sign * a;
    double cy = corner_y - sy_sign * a;
    double start, end;
    if (sx_sign < 0 && sy_sign < 0) {          /* top-left */
        start = M_PI; end = 3.0 * M_PI / 2.0;
    } else if (sx_sign > 0 && sy_sign < 0) {   /* top-right */
        start = 3.0 * M_PI / 2.0; end = 2.0 * M_PI;
    } else if (sx_sign > 0 && sy_sign > 0) {   /* bottom-right */
        start = 0.0; end = M_PI / 2.0;
    } else {                                   /* bottom-left */
        start = M_PI / 2.0; end = M_PI;
    }
    /* Arc endpoints: A on the vertical edge line, B on the horizontal. */
    double ax = corner_x, ay = cy;
    double bx = cx, by = corner_y;
    /* Start a fresh sub-path before each arc: cairo_arc() connects the
     * previous current point to the arc start when a path is live, which
     * used to draw stray diagonal curves between brackets. */
    cairo_new_sub_path(cr);
    cairo_arc(cr, cx, cy, a, start, end);
    cairo_move_to(cr, ax, ay);
    cairo_line_to(cr, ax, ay - sy_sign * arm);
    cairo_move_to(cr, bx, by);
    cairo_line_to(cr, bx - sx_sign * arm, by);
}

/* Four arc brackets outside the rect (x,y,w,h): offset gap*scale outward,
 * arc radius arc_radius*scale, line width thickness*scale, round caps.
 * Drawn strictly outside the rect corners; caller decides clamping. */
static inline void sd_draw_arc_brackets(cairo_t *cr, double x, double y,
                                        double w, double h, double scale,
                                        double gap, double arm_len,
                                        double thickness, double arc_radius,
                                        double r, double g, double b,
                                        double alpha)
{
    if (!cr || w <= 0.0 || h <= 0.0 || scale <= 0.0)
        return;
    double off = sd_clamp_nonnegative(gap) * scale;
    cairo_save(cr);
    cairo_set_source_rgba(cr, r, g, b, alpha);
    cairo_set_line_width(cr, sd_clamp_nonnegative(thickness) * scale);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    cairo_new_path(cr);
    sd_draw_one_bracket(cr, x - off, y - off, -1, -1, scale, gap, arm_len, arc_radius);
    sd_draw_one_bracket(cr, x + w + off, y - off, 1, -1, scale, gap, arm_len, arc_radius);
    sd_draw_one_bracket(cr, x + w + off, y + h + off, 1, 1, scale, gap, arm_len, arc_radius);
    sd_draw_one_bracket(cr, x - off, y + h + off, -1, 1, scale, gap, arm_len, arc_radius);
    cairo_stroke(cr);
    cairo_restore(cr);
}

/* EVEN_ODD fill: canvas rect minus a rounded-rect hole (scrim outside the
 * selection). radius is already in device px for the hole. */
static inline void sd_fill_dim_aperture(cairo_t *cr, double canvas_x,
                                        double canvas_y, double canvas_w,
                                        double canvas_h, double hole_x,
                                        double hole_y, double hole_w,
                                        double hole_h, double radius,
                                        double r, double g, double b,
                                        double alpha)
{
    if (!cr || canvas_w <= 0.0 || canvas_h <= 0.0)
        return;
    cairo_save(cr);
    cairo_set_source_rgba(cr, r, g, b, alpha);
    cairo_new_path(cr);
    cairo_rectangle(cr, canvas_x, canvas_y, canvas_w, canvas_h);
    if (hole_w > 0.0 && hole_h > 0.0)
        sd_round_rect_path(cr, hole_x, hole_y, hole_w, hole_h, radius);
    cairo_set_fill_rule(cr, CAIRO_FILL_RULE_EVEN_ODD);
    cairo_fill(cr);
    cairo_restore(cr);
}

#endif /* SELECTION_DRAW_H */
