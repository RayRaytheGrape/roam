"""Reference prototype for DriveProfile.swift. Same algorithm, used to sanity-check numbers."""
import math, random

R = 6378137.0

def dist(a, b):
    la1, lo1, la2, lo2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    h = math.sin((la2-la1)/2)**2 + math.cos(la1)*math.cos(la2)*math.sin((lo2-lo1)/2)**2
    return 2*R*math.asin(min(1, math.sqrt(h)))

def bearing(a, b):
    la1, lo1, la2, lo2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    y = math.sin(lo2-lo1)*math.cos(la2)
    x = math.cos(la1)*math.sin(la2) - math.sin(la1)*math.cos(la2)*math.cos(lo2-lo1)
    return math.atan2(y, x)

def lerp(a, b, t):
    return (a[0]+(b[0]-a[0])*t, a[1]+(b[1]-a[1])*t)

def resample(pts, step):
    out, s = [pts[0]], [0.0]
    total = 0.0
    carry = 0.0  # distance since last emitted sample
    for a, b in zip(pts, pts[1:]):
        d = dist(a, b)
        if d <= 0: continue
        pos = step - carry
        while pos <= d:
            out.append(lerp(a, b, pos/d)); s.append(total+pos)
            pos += step
        carry = d - (pos - step)
        total += d
    if total - s[-1] > 0.5:
        out.append(pts[-1]); s.append(total)
    return out, s

class Stop:
    def __init__(self, s, dwell): self.s, self.dwell = s, dwell

def build(pts, cruise_ranges, stops, target=None, step=5.0, a_acc=1.8, a_dec=2.4, a_lat=2.2, rng=random):
    p, s = resample(pts, step)
    n = len(p)
    def cruise_at(x):
        for lo, hi, v in cruise_ranges:
            if lo <= x <= hi: return v
        return cruise_ranges[-1][2]
    base = [cruise_at(x) for x in s]
    # curvature limit over +-3 samples (~30 m chord)
    turn = [1e9]*n
    w = 3
    for i in range(w, n-w):
        h1 = bearing(p[i-w], p[i]); h2 = bearing(p[i], p[i+w])
        d = abs((h2-h1+math.pi) % (2*math.pi) - math.pi)
        if d > math.radians(8):
            r = (2*w*step) / d
            turn[i] = max(3.0, math.sqrt(a_lat*r))
    stop_idx = {}
    for st in stops:
        i = min(range(n), key=lambda k: abs(s[k]-st.s))
        stop_idx[i] = stop_idx.get(i, 0) + st.dwell

    def profile(k):
        vmax = [min(base[i]*k, turn[i]) for i in range(n)]
        for i in stop_idx: vmax[i] = 0.0
        vmax[0] = vmax[-1] = 0.0
        v = vmax[:]
        for i in range(1, n):
            ds = s[i]-s[i-1]
            v[i] = min(v[i], math.sqrt(v[i-1]**2 + 2*a_acc*ds))
        for i in range(n-2, -1, -1):
            ds = s[i+1]-s[i]
            v[i] = min(v[i], math.sqrt(v[i+1]**2 + 2*a_dec*ds))
        t = [0.0]*n
        for i in range(1, n):
            avg = max(0.6, (v[i-1]+v[i])/2)
            t[i] = t[i-1] + (s[i]-s[i-1])/avg + stop_idx.get(i-1, 0)
        return v, t

    k = 1.0
    v, t = profile(k)
    if target:
        for _ in range(6):
            dwell = sum(stop_idx.values())
            moving = t[-1] - dwell
            want = max(target - dwell, moving*0.6)
            k = min(1.35, max(0.75, k*moving/want))
            v, t = profile(k)
    return p, s, v, t, stop_idx

def position(p, t, stop_idx, tau):
    # binary search: arrival time t[i]; dwell at i happens between t[i] and t[i]+dwell
    lo, hi = 0, len(t)-1
    if tau >= t[-1]: return p[-1], 0
    while hi-lo > 1:
        mid = (lo+hi)//2
        if t[mid] <= tau: lo = mid
        else: hi = mid
    dwell = stop_idx.get(lo, 0)
    if tau < t[lo]+dwell: return p[lo], lo
    seg = t[hi]-(t[lo]+dwell)
    f = (tau-(t[lo]+dwell))/seg if seg > 0 else 1
    return lerp(p[lo], p[hi], f), lo

if __name__ == "__main__":
    rng = random.Random(4)
    # synthetic city route: 1.2 km east, right turn, 0.8 km south, then 3 km arterial
    o = (40.0, -75.0)
    def off(c, e, nm):
        return (c[0]+nm/R*180/math.pi, c[1]+e/(R*math.cos(math.radians(c[0])))*180/math.pi)
    a = o; b = off(o, 1200, 0); c = off(b, 0, -800); d = off(c, 3000, -300)
    pts = [a, b, c, d]
    total = 1200+800+dist(c, d)
    ranges = [(0, 1200, 40/3.6), (1200, 2000, 30/3.6), (2000, total+1, 65/3.6)]
    stops = [Stop(400, 25), Stop(1200, 0.0), Stop(1650, 3), Stop(2900, 40)]
    stops = [st for st in stops if st.dwell > 0]
    for target in (None, 560):
        p, s, v, t, si = build(pts, ranges, stops, target=target)
        print(f"target={target} samples={len(p)} dist={s[-1]:.0f}m duration={t[-1]:.0f}s "
              f"avg={s[-1]/t[-1]*3.6:.1f}km/h max={max(v)*3.6:.1f}km/h")
        # playback at 1 Hz: check jumps never exceed vmax and stops actually hold
        prev = p[0]; held = 0; maxjump = 0
        for sec in range(int(t[-1])+2):
            pos, _ = position(p, t, si, sec)
            j = dist(prev, pos); maxjump = max(maxjump, j)
            if j < 0.05: held += 1
            prev = pos
        print(f"  1Hz playback: max step {maxjump:.1f} m/s ({maxjump*3.6:.0f} km/h), seconds stationary {held}")
        # speed at the right-angle corner (s=1200)
        i = min(range(len(s)), key=lambda k: abs(s[k]-1200))
        print(f"  corner speed {v[i]*3.6:.1f} km/h; speed 100 m before light@400: "
              f"{v[min(range(len(s)), key=lambda k: abs(s[k]-300))]*3.6:.1f} km/h")
