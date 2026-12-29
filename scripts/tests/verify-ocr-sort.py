#!/usr/bin/env python3
"""Self-contained tests for line/column ordering in ocr-preload.py.

Run (any python3 >=3.9, no RapidOCR needed — the sort functions are pure stdlib):

    python3 verify-ocr-sort.py [--preload PATH] [--cases DIR]

Cases cover: single column (original order preserved), two columns,
empty/no boxes, mismatched txts/boxes lengths, three-column gutter
boundary, quads vs [x0,y0,x1,y1] boxes, determinism, disabled sort,
and same-visual-line fragment merging (wide gaps, mixed sizes, URL rows).
Exit 0 = all pass, 1 = any failure.
"""
import argparse
import importlib.util
import sys
from pathlib import Path


def load_preload(path):
    spec = importlib.util.spec_from_file_location("ocr_preload", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def quad(x0, y0, x1, y1):
    return [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]


def main():
    ap = argparse.ArgumentParser()
    script_dir = Path(__file__).resolve().parent
    # From repo root: scripts/tests/ -> ../../dot_config/i3/scripts/executable_ocr-preload.py
    # Live fallback: ~/.config/i3/scripts/ocr-preload.py
    repo = script_dir.parent.parent
    candidates = [
        repo / "dot_config/i3/scripts/executable_ocr-preload.py",
        Path.home() / ".config/i3/scripts/ocr-preload.py",
    ]
    default_preload = next((c for c in candidates if c.exists()), candidates[0])
    ap.add_argument("--preload", default=str(default_preload))
    ap.add_argument("--cases", default="", help="optional dir with real RapidOCR box dumps (unused by default)")
    args = ap.parse_args()

    preload = load_preload(args.preload)
    order = preload.order_txts_by_boxes
    failures = []

    def check(name, got, want):
        if got == want:
            print(f"  ok   {name}")
        else:
            failures.append(name)
            print(f"  FAIL {name}\n       got : {got!r}\n       want: {want!r}")

    # 1. Single column: original RapidOCR order must be preserved verbatim
    #    (even when y is not monotonic — no gutter => no re-sort).
    txts = ["alpha", "beta", "gamma"]
    boxes = [quad(10, 100, 200, 120), quad(10, 10, 190, 30), quad(10, 50, 210, 70)]
    check("single-column preserves order", order(txts, boxes), txts)

    # 2. Two columns, RapidOCR interleaves by y -> column-major output.
    txts = ["L1", "R1", "L2", "R2", "L3", "R3"]
    boxes = [
        quad(10, 10, 200, 30),      # L1
        quad(300, 10, 500, 30),     # R1
        quad(10, 50, 220, 70),      # L2
        quad(300, 50, 520, 70),     # R2
        quad(10, 90, 210, 110),     # L3
        quad(300, 90, 510, 110),    # R3
    ]
    check("two-column column-major", order(txts, boxes),
          ["L1", "L2", "L3", "R1", "R2", "R3"])

    # 3. Empty / None boxes, empty txts.
    check("empty txts", order([], []), [])
    check("None boxes", order(["a", "b"], None), ["a", "b"])
    check("empty boxes", order(["a"], []), ["a"])

    # 4. Mismatched lengths: txts without boxes keep trailing place.
    check("more txts than boxes", order(["a", "b", "c"], boxes[:1]), ["a", "b", "c"])
    check("more boxes than txts", order(["L1"], [
        quad(10, 10, 200, 30), quad(300, 10, 500, 30)]), ["L1"])

    # 5. [x0,y0,x1,y1] box form.
    check("xyxy boxes", order(txts, [
        [10, 10, 200, 30], [300, 10, 500, 30], [10, 50, 220, 70],
        [300, 50, 520, 70], [10, 90, 210, 110], [300, 90, 510, 110]]),
        ["L1", "L2", "L3", "R1", "R2", "R3"])

    # 6. Disabled sort keeps interleaved order.
    check("column_sort disabled", order(txts, boxes, column_sort=False), txts)

    # 7. Unparseable box -> fall back to original order (no crash).
    check("bad box falls back", order(["a", "b"], [[[1]], quad(10, 10, 20, 20)]), ["a", "b"])

    # 8. Determinism: same input twice -> same output.
    check("deterministic", order(txts, boxes), order(txts, boxes))

    # 9. projection_gutter sanity: no items < 3/column -> no gutter.
    g = preload.projection_gutter([(0, 100), (300, 400)], 600)
    check("gutter needs >=3 per side", g, None)

    # 10. Three-column-ish layout: widest central gutter wins; output groups
    #     left band first, then the rest by y (only one gutter is applied).
    t3 = ["A1", "B1", "C1", "A2", "B2", "C2", "A3", "B3", "C3"]
    b3 = []
    for i, x in enumerate((10, 300, 600)):
        for j in range(3):
            b3.append(quad(x, 10 + 40 * j, x + 180, 30 + 40 * j))
    # interleave by row to mimic RapidOCR y-order
    interleaved_t = ["A1", "B1", "C1", "A2", "B2", "C2", "A3", "B3", "C3"]
    interleaved_b = [b3[j * 3 + 0] for j in range(3) for _ in (0,)]  # placeholder replaced below
    # build truly interleaved box list in row order:
    by_row = []
    labels_row = []
    for j in range(3):
        for i, x in enumerate((10, 300, 600)):
            by_row.append(quad(x, 10 + 40 * j, x + 180, 30 + 40 * j))
            labels_row.append(chr(ord("A") + i) + str(j + 1))
    got = order(labels_row, by_row)
    check("three-col: left column first, no crash", got[:3], ["A1", "A2", "A3"])
    check("three-col: all lines preserved", sorted(got), sorted(labels_row))

    # 11. Same visual line split by RapidOCR into multiple boxes (reproduced
    #     with single_gaps.png / single_url.png / single_mixed_size.png).
    check("wide-gap same-line fragments merge", order(
        ["会议时间：2026年12月28日14:30", "地点：A栋302会议室", "主持人：张三"],
        [quad(27, 35, 457, 69), quad(500, 34, 781, 70), quad(824, 34, 997, 69)]),
        ["会议时间：2026年12月28日14:30 地点：A栋302会议室 主持人：张三"])
    check("URL same-line fragments merge", order(
        ["请访问", "https://example.com/docs?id=42", "获取详情"],
        [quad(26, 33, 119, 72), quad(139, 33, 581, 75), quad(595, 33, 715, 70)]),
        ["请访问 https://example.com/docs?id=42 获取详情"])
    check("mixed-size same-line fragments merge", order(
        ["标题Name", "副标题 sub-title 版本 v2.4.1"],
        [quad(23, 32, 197, 79), quad(197, 29, 496, 67)]),
        ["标题Name 副标题 sub-title 版本 v2.4.1"])
    check("same-line fragments sorted by x", order(
        ["world", "hello"],
        [quad(100, 10, 220, 40), quad(10, 10, 90, 40)]),
        ["hello world"])
    check("touching CJK fragments merge without space", order(
        ["你好", "世界"],
        [quad(0, 0, 100, 40), quad(100, 0, 200, 40)]),
        ["你好世界"])
    check("touching Latin fragments merge without space", order(
        ["Hel", "lo"],
        [quad(0, 0, 80, 40), quad(80, 0, 130, 40)]),
        ["Hello"])
    check("separate visual lines stay separate", order(
        ["line A", "line B"],
        [quad(10, 10, 200, 35), quad(10, 60, 200, 85)]),
        ["line A", "line B"])

    if args.cases:
        print(f"note: --cases {args.cases} accepted but synthetic cases cover the contract; "
              "real-box dumps are verified separately via ocr-preload integration tests")

    print()
    if failures:
        print(f"FAILED: {len(failures)} case(s): {', '.join(failures)}")
        return 1
    print("OK: all column-sort cases passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
