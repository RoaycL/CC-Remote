import math, sys
cx, cy = 452, 446
open_center, open_half = 62, 48     # degrees, screen coords (y down)
def arc(r):
    a0 = math.radians(open_center + open_half); a1 = math.radians(open_center - open_half + 360)
    x0, y0 = cx + r*math.cos(a0), cy + r*math.sin(a0)
    x1, y1 = cx + r*math.cos(a1), cy + r*math.sin(a1)
    return f"M{x0:.1f} {y0:.1f}A{r} {r} 0 1 1 {x1:.1f} {y1:.1f}"
# cursor arrow, tip at (cx,cy), classic shape (units), scaled
pts = [(0,0),(0,300),(72,236),(124,348),(178,323),(127,213),(222,213)]
s = 0.82
ox, oy = cx + 34, cy + 30
arrow = "M" + " L".join(f"{ox+x*s:.1f} {oy+y*s:.1f}" for x,y in pts) + "Z"
def fg(color, sw, tray=False):
    return (f'<path d="{arc(150)} {arc(262)}" fill="none" stroke="{color}" stroke-width="{sw}" stroke-linecap="round"/>'
            f'<path d="{arrow}" fill="{color}" stroke="{color}" stroke-width="{34 if not tray else 40}" stroke-linejoin="round"/>')
icon = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">
<defs>
<linearGradient id="bg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#3B8CFF"/><stop offset="1" stop-color="#1546C4"/></linearGradient>
<linearGradient id="hl" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity=".18"/><stop offset=".5" stop-color="#fff" stop-opacity="0"/></linearGradient>
<filter id="sh" x="-10%" y="-10%" width="120%" height="125%"><feDropShadow dx="0" dy="14" stdDeviation="18" flood-color="#0B1E4D" flood-opacity=".35"/></filter>
<filter id="fs" x="-20%" y="-20%" width="140%" height="140%"><feDropShadow dx="0" dy="10" stdDeviation="12" flood-color="#0A2A7A" flood-opacity=".35"/></filter>
</defs>
<rect x="100" y="100" width="824" height="824" rx="186" fill="url(#bg)" filter="url(#sh)"/>
<rect x="100" y="100" width="824" height="824" rx="186" fill="url(#hl)"/>
<g filter="url(#fs)" transform="translate(512 512) scale(0.84) translate(-452 -465)">{fg("#fff", 66)}</g>
</svg>'''
open("icon.svg","w").write(icon)
for name, size, color in (("tray.svg", 1024, "#000"),):
    open(name,"w").write(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><g transform="translate(512 512) scale(1.12) translate(-452 -465)">{fg(color, 74, True)}</g></svg>')

flat = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="100 100 824 824">
<defs><linearGradient id="bg" x1="100" y1="100" x2="924" y2="924" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#3B8CFF"/><stop offset="1" stop-color="#1546C4"/></linearGradient></defs>
<rect x="100" y="100" width="824" height="824" rx="186" fill="url(#bg)"/>
<g transform="translate(512 512) scale(0.84) translate(-452 -465)">{fg("#fff", 66)}</g>
</svg>'''
open("icon-flat.svg","w").write(flat)
