"""Drumless app icon: macOS squircle, dark gradient, a snare drum with a slash, and click dots."""
import math, sys, cairocffi as cairo
from PIL import Image

OUT_PNG = sys.argv[1] if len(sys.argv) > 1 else "work/icon_1024.png"
OUT_ICNS = sys.argv[2] if len(sys.argv) > 2 else "work/AppIcon.icns"
S = 1024

surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, S, S)
c = cairo.Context(surf)
c.set_antialias(cairo.ANTIALIAS_BEST)

def squircle(ctx, x, y, w, h, r):
    ctx.new_path()
    ctx.move_to(x + r, y)
    ctx.line_to(x + w - r, y)
    ctx.curve_to(x + w - r * 0.45, y, x + w, y + r * 0.45, x + w, y + r)
    ctx.line_to(x + w, y + h - r)
    ctx.curve_to(x + w, y + h - r * 0.45, x + w - r * 0.45, y + h, x + w - r, y + h)
    ctx.line_to(x + r, y + h)
    ctx.curve_to(x + r * 0.45, y + h, x, y + h - r * 0.45, x, y + h - r)
    ctx.line_to(x, y + r)
    ctx.curve_to(x, y + r * 0.45, x + r * 0.45, y, x + r, y)
    ctx.close_path()

# background (Apple icon grid: 824 px body centred in 1024)
m = 100
squircle(c, m, m, S - 2 * m, S - 2 * m, 185)
g = cairo.LinearGradient(0, m, 0, S - m)
g.add_color_stop_rgb(0, 0.16, 0.16, 0.20)
g.add_color_stop_rgb(1, 0.05, 0.05, 0.07)
c.set_source(g)
c.fill_preserve()
c.set_source_rgba(1, 1, 1, 0.08)
c.set_line_width(4)
c.stroke()

cx, cy = S / 2, S / 2 + 40
# drum shell
shell_w, shell_h, top_ry = 440, 190, 80
c.new_path()
c.save(); c.translate(cx, cy - shell_h / 2); c.scale(shell_w / 2, top_ry); c.arc(0, 0, 1, 0, math.pi); c.restore()
c.line_to(cx - shell_w / 2, cy - shell_h / 2)
c.save(); c.translate(cx, cy + shell_h / 2); c.scale(shell_w / 2, top_ry); c.arc(0, 0, 1, math.pi, 2 * math.pi); c.restore()
c.close_path()
c.new_path()
c.move_to(cx - shell_w / 2, cy - shell_h / 2)
c.line_to(cx - shell_w / 2, cy + shell_h / 2)
c.save(); c.translate(cx, cy + shell_h / 2); c.scale(shell_w / 2, top_ry); c.arc_negative(0, 0, 1, math.pi, 0); c.restore()
c.line_to(cx + shell_w / 2, cy - shell_h / 2)
c.save(); c.translate(cx, cy - shell_h / 2); c.scale(shell_w / 2, top_ry); c.arc(0, 0, 1, 0, math.pi); c.restore()
c.close_path()
sg = cairo.LinearGradient(cx - shell_w / 2, 0, cx + shell_w / 2, 0)
sg.add_color_stop_rgb(0, 0.85, 0.42, 0.08)
sg.add_color_stop_rgb(0.45, 1.0, 0.66, 0.25)
sg.add_color_stop_rgb(1, 0.78, 0.36, 0.06)
c.set_source(sg)
c.fill()
# lugs
c.set_source_rgba(1, 1, 1, 0.55)
for i in range(7):
    a = math.pi * (0.08 + 0.84 * i / 6)
    x = cx - math.cos(a) * shell_w / 2 * 0.98
    c.rectangle(x - 7, cy - shell_h / 2 + top_ry * math.sin(a) * 0.9 + 18, 14, shell_h - 40)
    c.fill()
# drum head
c.save(); c.translate(cx, cy - shell_h / 2); c.scale(shell_w / 2, top_ry)
c.arc(0, 0, 1, 0, 2 * math.pi); c.restore()
hg = cairo.LinearGradient(0, cy - shell_h / 2 - top_ry, 0, cy - shell_h / 2 + top_ry)
hg.add_color_stop_rgb(0, 0.97, 0.96, 0.93)
hg.add_color_stop_rgb(1, 0.80, 0.79, 0.76)
c.set_source(hg)
c.fill_preserve()
c.set_source_rgb(0.55, 0.55, 0.58)
c.set_line_width(10)
c.stroke()
# "drumless" slash
c.set_line_cap(cairo.LINE_CAP_ROUND)
c.set_source_rgba(0.05, 0.05, 0.07, 0.9)
c.set_line_width(64)
c.move_to(cx - 270, cy + 230); c.line_to(cx + 270, cy - 330); c.stroke()
c.set_source_rgb(1.0, 0.36, 0.28)
c.set_line_width(36)
c.move_to(cx - 270, cy + 230); c.line_to(cx + 270, cy - 330); c.stroke()
# metronome click dots
for i in range(4):
    x = cx - 150 + i * 100
    y = 236
    c.arc(x, y, 30 if i == 0 else 22, 0, 2 * math.pi)
    c.set_source_rgb(1.0, 0.62, 0.18) if i == 0 else c.set_source_rgba(1, 1, 1, 0.75)
    c.fill()

surf.write_to_png(OUT_PNG)
img = Image.open(OUT_PNG).convert("RGBA")
img.save(OUT_ICNS, format="ICNS", sizes=[(16, 16), (32, 32), (64, 64), (128, 128), (256, 256), (512, 512), (1024, 1024)])
print("wrote", OUT_PNG, OUT_ICNS)
