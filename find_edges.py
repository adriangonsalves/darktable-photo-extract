#!/usr/bin/env python3
"""Find the photo or document in each picture and work out the darktable settings
(rotate and perspective + crop) that flatten it.

  find_edges.py serve <folder> [error file]
      works on one picture after another while darktable exports the next:
        <id>.detect.job    id, exported picture, orientation (-1 = from the file), original file, file to write
        <id>.verify.job    id, picture before, picture after, file written by detect, the crop that was set (4 numbers)
      and answers with <id>.detect.result or <id>.verify.result: id, ok|review|fail, note.
      ends when a file called stop appears, or when nobody has touched the file called alive for a while. it removes
      the folder and everything in it

the file detect writes has one line for each thing found:
  ashift       rotation, lens shift (vertical), lens shift (horizontal), shear, aspect
  outer        left, top, right, bottom of the crop that just contains the photo, from 0 to 1
  inner        the same for the crop that shows no background
  pixel        the size of one pixel on that scale, across and down
  orientation  how the picture was turned when it was measured, in darktable's bits
  auto         1 if that came from the file, 0 if it was set in darktable
  unsure       1 if the photo should be reviewed
  size         width and height of the exported picture
"""
import io, os, re, shutil, subprocess, sys, time, traceback
from concurrent.futures import ProcessPoolExecutor
import cv2
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
SIDES = ('top', 'right', 'bottom', 'left')
MIN_SCORE = .50     # outlines weaker than this are not used
SURE_SCORE = .60    # and below this they are marked for review
MIN_LEAD = .02      # distance to the next best, clearly different outline
MIN_SEEN = .55      # share of every side where the exact edge must be visible
WORKERS = 4
ABANDONED = 300     # seconds without a sign of life from darktable before cleaning up

# ---------------------------------------------------------------- pictures

def load(path):
    """picture as 8-bit sRGB (BGR order), whatever profile it was exported in"""
    from PIL import Image, ImageCms
    Image.MAX_IMAGE_PIXELS = None
    im = Image.open(path)
    icc = im.info.get('icc_profile')
    im = im.convert('RGB')
    name = ImageCms.getProfileDescription(ImageCms.ImageCmsProfile(io.BytesIO(icc))) if icc else ''
    if name.startswith(('PQ', 'HLG')): return from_hdr(np.asarray(im), name)
    if icc:
        im = ImageCms.profileToProfile(im, ImageCms.ImageCmsProfile(io.BytesIO(icc)),
                                       ImageCms.createProfile('sRGB'))
    return cv2.cvtColor(np.asarray(im), cv2.COLOR_RGB2BGR)

def from_hdr(rgb, name):
    """an HDR export as an ordinary picture. a plain profile conversion would clip everything brighter than paper white"""
    v = np.arange(256) / 255
    if name.startswith('PQ'):
        x = v ** (1 / 78.84375); lin = (np.maximum(x - .8359375, 0) / (18.8515625 - 18.6875 * x)) ** (1 / .1593017578125) * 10000 / 203
    else:
        lin = np.where(v <= .5, v * v / 3, (np.exp((v - .55991073) / .17883277) + .28466892) / 12) ** 1.2 * 1000 / 203
    im = lin.astype(np.float32)[rgb]
    m = ([[1.2249, -.2247, 0], [-.0420, 1.0419, 0], [-.0197, -.0786, 1.0979]] if 'P3' in name
         else [[1.6605, -.5876, -.0728], [-.1246, 1.1329, -.0083], [-.0182, -.1006, 1.1187]])
    im = np.maximum(im @ np.array(m, np.float32).T, 0)
    im = np.minimum(im / max(1e-3, np.percentile(im[::4, ::4].max(2), 99.5)), 1)
    im = np.where(im <= .0031308, 12.92 * im, 1.055 * im ** (1 / 2.4) - .055)
    return (im[:, :, ::-1] * 255 + .5).astype(np.uint8).copy()

def stretch(im):
    lo, hi = np.percentile(im[::4, ::4], (.5, 99.5))
    return np.clip((im.astype(np.float32) - lo) * 255 / max(hi - lo, 1), 0, 255).astype(np.uint8)

def to_lab(im):
    return cv2.cvtColor(im.astype(np.float32) / 255, cv2.COLOR_BGR2Lab)

def order(q):
    """corners as top left, top right, bottom right, bottom left"""
    q = np.array(q, float)
    q = q[np.argsort(np.arctan2(*(q - q.mean(0)).T[::-1]))]
    return np.roll(q, -np.argmin(q.sum(1)), 0)

# ---------------------------------------------------------------- rough outline
#
# whatever a photo lies on, it has four long straight edges that end at its corners.
# drawings behind it and things pictured in it rarely do

DEBUG = False
PIECES = 64          # parts each line is judged in

def cross(l1, l2):
    t = np.linalg.solve(np.array([l1[1], -l2[1]]).T, l2[0] - l1[0])
    return l1[0] + t[0] * l1[1]

def ridge(L):
    """how clearly a horizontal color step runs through each pixel, compared with its surroundings"""
    L = L * np.float32([.8, 1.4, 1.4])
    def step(L):
        g = np.zeros(L.shape[:2], np.float32)
        g[2:-2] = np.linalg.norm(L[3:-1] + L[4:] - L[:-4] - L[1:-3], axis=2) / 2
        return g
    g = step(L); gx = step(L.transpose(1, 0, 2)).T
    e = g / (g + 5) * np.clip(1.6 * g / (g + gx + 1e-3) - .3, 0, 1)
    e = cv2.blur(e, (9, 1))
    r = np.clip(e - .9 * cv2.blur(e, (9, 19)), 0, None) * 1.8
    return np.minimum(cv2.dilate(r, np.ones((5, 1), np.uint8)), 1)

def long_lines(R, top=40, slope=.27):
    """the strongest nearly horizontal lines: slope, height at the middle, strength of each piece"""
    h, w = R.shape; S = np.arange(-slope * w / 2, slope * w / 2 + .1, 3) / (w / 2)
    parts = np.zeros((len(S), h, PIECES), np.float32); wn = w // PIECES * PIECES
    for i, s in enumerate(S):
        r = cv2.warpAffine(R, np.float32([[1, 0, 0], [s, 1, -s * w / 2]]), (w, h), flags=cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP)
        parts[i] = r[:, :wn].reshape(h, PIECES, -1).mean(2)
    c = np.concatenate([np.zeros((len(S), h, 1), np.float32), np.cumsum(parts - .30, 2)], 2)
    best = (c - np.minimum.accumulate(c, 2)).max(2)          # the best unbroken stretch
    out = []
    for _ in range(top):
        i, y = np.unravel_index(best.argmax(), best.shape)
        if best[i, y] < PIECES * .08: break
        out.append((S[i], y - S[i] * w / 2, parts[i, y].copy()))
        best[abs(S - S[i]) * w / 2 < 9, max(0, y - 7):y + 8] = 0
    return out

def outlines(im):
    """im: about 1000 px on the long side. every plausible outline with its score and the strength of its sides"""
    L = to_lab(cv2.GaussianBlur(im, (0, 0), .9)); h, w = L.shape[:2]
    H = long_lines(ridge(L)); V = long_lines(ridge(L.transpose(1, 0, 2)))
    if len(H) < 2 or len(V) < 2: return None
    hs = np.array([l[:2] for l in H]); vs = np.array([l[:2] for l in V])          # y = s x + b, x = s y + b
    HC, VC = (np.stack([np.r_[0, np.cumsum(l[2])] for l in Z]) for Z in (H, V))
    X = (vs[None, :, 0] * hs[:, None, 1] + vs[None, :, 1]) / (1 - hs[:, None, 0] * vs[None, :, 0])
    Y = hs[:, None, 0] * X + hs[:, None, 1]
    a, b = np.triu_indices(len(H), 1); c, d = np.triu_indices(len(V), 1)
    A, C = (z.ravel() for z in np.meshgrid(np.arange(len(a)), np.arange(len(c)), indexing='ij'))
    def sort(i, j, l, size):
        m = l[:, 0] * size / 2 + l[:, 1]; k = m[i] > m[j]
        return np.where(k, j, i), np.where(k, i, j)
    t, bo = sort(a[A], b[A], hs, w); l, r = sort(c[C], d[C], vs, h)
    P = np.stack([np.stack([X[i, j], Y[i, j]], -1) for i, j in ((t, l), (t, r), (bo, r), (bo, l))], 1)
    ww = np.minimum(P[:, 1, 0] - P[:, 0, 0], P[:, 2, 0] - P[:, 3, 0]); hh = np.minimum(P[:, 3, 1] - P[:, 0, 1], P[:, 2, 1] - P[:, 1, 1])
    e = [np.maximum(np.linalg.norm(P[:, (i + 1) % 4] - P[:, i], axis=1), 1) for i in range(4)]; m = .02 * w
    ok = ((np.minimum(ww / w, hh / h) > .3) & (np.maximum(ww, hh) < 2.6 * np.maximum(np.minimum(ww, hh), 1))
          & (P > -m).all((1, 2)) & (P[..., 0] < w + m).all(1) & (P[..., 1] < h + m).all(1)
          & (np.maximum(e[0] / e[2], e[2] / e[0]) < 1.25) & (np.maximum(e[1] / e[3], e[3] / e[1]) < 1.25))
    t, bo, l, r, P = t[ok], bo[ok], l[ok], r[ok], P[ok]
    if not len(P): return None
    def strength(CU, i, p, q, size):
        def f(z):
            k = np.floor(z).astype(int)
            return CU[i, k] + (z - k) * (CU[i, np.minimum(k + 1, PIECES)] - CU[i, k])
        u, v = (np.clip(z / size * PIECES, 0, PIECES) for z in (p, q))
        return np.where(v - u > 1, (f(v) - f(u)) / np.maximum(v - u, 1e-6), np.nan)
    side, weak, past = [], [], []
    for CU, i, p, q, size in ((HC, t, P[:, 0, 0], P[:, 1, 0], w), (VC, r, P[:, 1, 1], P[:, 2, 1], h),
                              (HC, bo, P[:, 3, 0], P[:, 2, 0], w), (VC, l, P[:, 0, 1], P[:, 3, 1], h)):
        g = q - p; side.append(strength(CU, i, p + .07 * g, q - .07 * g, size))
        weak.append(np.nanmin([strength(CU, i, p + x * g, p + (x + .18) * g, size) for x in (.07, .2, .41, .62, .75)], 0))
        for x in (-.13, 1.015): past.append(np.nan_to_num(strength(CU, i, p + x * g, p + (x + .115) * g, size), nan=.1))
    side = np.nan_to_num(np.stack(side, 1)); low = np.sort(side, 1)
    score = .35 * side.mean(1) + .3 * low[:, 0] + .15 * low[:, 1] + .2 * np.nan_to_num(np.stack(weak, 1)).mean(1) - .12 * np.stack(past, 1).mean(1)
    k = np.argsort(-score)[:6000]
    def along(horizontal, i, p, q):
        return float(strength(HC if horizontal else VC, np.array([i]), np.array([p]), np.array([q]), w if horizontal else h)[0])
    return P[k], score[k], side[k], np.stack([t, r, bo, l], 1)[k], along

def rough(im):
    """best outline, its score, and the score of the best clearly different one"""
    s = 1000 / max(im.shape[:2]); sm = stretch(cv2.resize(im, None, fx=s, fy=s, interpolation=cv2.INTER_AREA))
    o = outlines(sm)
    if o is None: return None
    P, score, side, line, along = o; size = np.linalg.norm(P[0][2] - P[0][0]); use = 0; settled = set()
    # two outlines that differ in one side only: the longer one is right if the edges carry on that far
    for k in range(1, min(len(P), 400)):
        if score[k] < score[0] - .1: break
        apart = abs(P[k] - P[use]).max(1); near = .015 * size
        differ = [j for j in range(4) if apart[j] > near and apart[(j + 1) % 4] > near
                  and abs(P[k] - P[use])[[j, (j + 1) % 4], j % 2].max() < near and max(apart[(j + 2) % 4], apart[(j + 3) % 4]) < near]
        if len(differ) != 1: continue
        j = differ[0]; horizontal = j % 2 == 1; ax = 0 if horizontal else 1; carry = []
        for n in ((j - 1) % 4, (j + 1) % 4):          # the two sides that get longer or shorter
            c = j if n == (j - 1) % 4 else (j + 1) % 4
            u, v = sorted((P[use][c][ax], P[k][c][ax]))
            carry.append(along(horizontal, line[k][n], u + .1 * (v - u), v - .1 * (v - u)) if v - u > .04 * size else np.nan)
        if not np.isfinite(carry).all(): continue
        longer = cv2.contourArea(P[k].astype(np.float32)) > cv2.contourArea(P[use].astype(np.float32))
        close = use == 0 and score[k] > score[0] - .03       # switch once at most, and only between near equals
        if min(carry) > .7 and side[k].min() > .5:
            if not longer: settled.add(k)
            elif close: settled.add(use); use = k
        elif max(carry) < .3:
            if longer: settled.add(k)
            elif close: settled.add(use); use = k
        if DEBUG: print('   ', k, 'longer' if longer else 'shorter', 'score %.2f' % score[k], 'carry', np.round(carry, 2), 'use', use)
    q = P[use]; first = use
    # a white border: an outline a little further out, on some or all sides, with a band of plain paper all along its inside
    L = to_lab(cv2.GaussianBlur(sm, (0, 0), 1)); n = np.array([[-1, -1], [1, -1], [1, 1], [-1, 1]]); found = 0
    for k in np.nonzero((score > .72 * score[0]) & (side.min(1) > .5))[0]:
        if k == first: continue
        gap = (P[k] - q) * n
        if gap.min() < -.008 * size or not .012 * size < gap.max() < .12 * size: continue
        w = .45 * gap.max(); band = np.zeros(L.shape[:2], np.uint8)
        cv2.fillConvexPoly(band, (P[k] - n * .12 * gap.max()).round().astype(int), 1)
        cv2.fillConvexPoly(band, (P[k] - n * w).round().astype(int), 0)
        v = L[band > 0]
        if len(v) < 200 or np.percentile(np.linalg.norm(v - np.median(v, 0), axis=1), 88) > 9: continue
        if gap.sum() > found: found = gap.sum(); use = k
    q = P[use]
    def same(k):
        """not a rival: the outline again, or lines within a print that has a white border all around"""
        return (np.abs(P[k] - q).max() < .04 * size or use != first and ((q - P[k]) * n).min() > -.03 * size
                or any(np.abs(P[k] - P[x]).max() < .04 * size for x in settled))
    other = [score[k] for k in range(min(len(P), 1500)) if not same(k)]
    return q / s, float(score[use]), float(other[0]) if other else 0.

# ---------------------------------------------------------------- exact edges

def step_map(L, a, b, half, k, n=160):
    """strength of the color step across the side a -> b (offsets + is inside), compared with its surroundings"""
    d = b - a; ln = np.linalg.norm(d); d = d / ln; nin = np.array([-d[1], d[0]])
    t = np.linspace(-.9, .9, n); off = np.arange(-half - 12, half + 13); tang = np.arange(-14, 15, 2) * k
    X = (a + ((t + 1) / 2 * ln)[:, None, None, None] * d + (off * k)[None, :, None, None] * nin + tang[None, None, :, None] * d).astype(np.float32)
    m = len(off)
    M = cv2.remap(L, X[..., 0].reshape(n, -1), X[..., 1].reshape(n, -1), cv2.INTER_LINEAR,
                  borderMode=cv2.BORDER_REPLICATE).reshape(n, m, len(tang), 3).mean(2)
    M = sum(np.pad(M, ((0, 0), (2, 2), (0, 0)), 'edge')[:, j:j + m] for j in range(5)) / 5
    g = np.zeros((n, m), np.float32); g[:, 4:-4] = np.linalg.norm((M[:, 8:] - M[:, :-8]) * [.7, 1.4, 1.4], axis=2)
    g = np.clip(g - .6 * cv2.blur(g, (41, 1)), 0, None)[:, 12:-12]
    return np.minimum(g, 40) / 40 + .5 * g / (g + 3), t, d, nin, ln

def fit_side(G, t, half, bow, tight, deg):
    """the gentle curve with the strongest step along it: value at both ends and bow, then the exact peaks near it"""
    n, m = G.shape; S = cv2.blur(G, (5, 1)); st = 2 if half > 25 else 1
    ends = np.arange(0, m, st); bows = np.arange(-bow, bow + .1, st); I = np.arange(0, n, 2); u = (t[I] / .9 + 1) / 2; arch = 1 - (t[I] / .9) ** 2
    E = np.stack(np.meshgrid(ends, ends, bows, indexing='ij'), -1).reshape(-1, 3)
    pos = np.rint(E[:, :1] * (1 - u) + E[:, 1:2] * u + E[:, 2:] * arch).astype(int)
    val = np.where((pos >= 0) & (pos < m), S[I, np.clip(pos, 0, m - 1)], 0).mean(1) - .0008 * abs(E[:, :2] - half).mean(1)
    e = E[val.argmax()]; c = e[0] * (1 - (t / .9 + 1) / 2) + e[1] * (t / .9 + 1) / 2 + e[2] * (1 - (t / .9) ** 2)
    o = np.full(n, np.nan)
    for i in range(n):
        j0 = int(round(c[i])); lo, hi = max(1, j0 - tight), min(m - 1, j0 + tight + 1)
        if hi - lo < 3: continue
        j = lo + int(G[i, lo:hi].argmax()); q = G[i, j - 1] - 2 * G[i, j] + G[i, min(j + 1, m - 1)]
        if G[i, j] < .1 or j in (lo, hi - 1) and G[i, j] < max(G[i, j - 1], G[i, min(j + 1, m - 1)]): continue
        o[i] = j + (np.clip(.5 * (G[i, j - 1] - G[i, min(j + 1, m - 1)]) / q, -1, 1) if q < 0 else 0)
    ok = np.isfinite(o)
    if ok.sum() < 25: return None
    for _ in range(4):
        p = np.polyfit(t[ok], o[ok], deg); r = abs(np.polyval(p, t) - o); ok = np.isfinite(o) & (r < 4)
        if ok.sum() < 25: return None
    p[-1] -= half
    return p, ok.sum() / n

def refine(L, q):
    """corners, share of each side where the edge was seen, and the four edges as 200 points each"""
    k = max(L.shape[:2]) / 5472
    for half, bow, tight in ((60, 40, 10), (18, 10, 8)):
        S = []; seen = [];
        for i in range(4):
            a, b = q[i], q[(i + 1) % 4]
            if np.linalg.norm(b - a) < 200 * k: return None
            G, t, d, nn, ln = step_map(L, a, b, half, k)
            f = fit_side(G, t, half, bow, tight, 2 if half > 25 else 3)
            if f is None: return None
            S.append((a, d, nn, ln, f[0] * k)); seen.append(f[1])
        def P(s, t):
            a, d, nn, ln, c = s
            return a + ((t + 1) / 2 * ln)[..., None] * d + np.polyval(c, t)[..., None] * nn
        new = []
        for i in range(4):
            s1, s2 = S[i - 1], S[i]; x = np.array([1., -1.]); e = 1e-4
            for _ in range(12):
                f = P(s1, x[:1])[0] - P(s2, x[1:])[0]
                J = np.stack([(P(s1, x[:1] + e)[0] - P(s1, x[:1])[0]) / e, -(P(s2, x[1:] + e)[0] - P(s2, x[1:])[0]) / e], 1)
                x = x - np.linalg.solve(J, f)
            new.append((P(s1, x[:1])[0], x[0], x[1]))
        q = np.array([p[0] for p in new])
    return q, seen, [P(S[i], np.linspace(new[i][2], new[(i + 1) % 4][1], 200)) for i in range(4)]

def find(im):
    """best outline, or None; plus the reasons to have a look at it"""
    r = rough(im)
    if r is None or r[1] < MIN_SCORE: return None, ['nothing found' if r is None else 'nothing clear enough (%.2f)' % r[1]]
    start, score, other = r; h, w = im.shape[:2]; diag = np.hypot(w, h); why = []
    L = cv2.GaussianBlur(to_lab(im), (0, 0), 1.2 * max(w, h) / 5472 + .01)
    try: found = refine(L, start)
    except np.linalg.LinAlgError: found = None
    if found is None: return None, ['edges too unclear']
    q, seen, _ = found
    if np.abs(q - start).max() > .03 * diag: return None, ['edges too unclear']
    if score < SURE_SCORE: why.append('faint outline (%.2f)' % score)
    if min(seen) < MIN_SEEN: why.append('unclear %s edge' % SIDES[int(np.argmin(seen))])
    if score - other < MIN_LEAD: why.append('more than one possible outline')
    if (q < -2).any() or (q[:, 0] > w + 1).any() or (q[:, 1] > h + 1).any(): why.append('runs off the picture')
    if cv2.contourArea(q.astype(np.float32)) < .3 * w * h: why.append('smaller than usual')
    found = (q, seen, found[2]); find.last = dict(score=score, lead=score - other, seen=seen)
    return found, why

# ---------------------------------------------------------------- darktable settings

def apply(M, p):
    q = np.c_[p, np.ones(len(p))] @ M.T
    return q[:, :2] / q[:, 2:]

def homography(p, w, h):
    """rotate and perspective with lens dependence 0, see _homography() in darktable's src/iop/ashift.c"""
    rot, sv, sh, shear, asp = p; u, v = w, h; a = np.deg2rad(rot); c, s = np.cos(a), np.sin(a)
    F = np.array([[0, 1, 0], [1, 0, 0], [0, 0, 1.]])
    R = np.array([[c, -s, -.5 * v * c + .5 * u * s + .5 * v], [s, c, -.5 * v * s - .5 * u * c + .5 * u], [0, 0, 1]])
    S = np.array([[1, shear, 0], [shear, 1, 0], [0, 0, 1.]])
    def shift(e, u, v):
        return np.array([[e, 0, 0], [.5 * (e - 1) * u / v, 2 * e / (e + 1), -.5 * (e - 1) * u / (e + 1)], [(e - 1) / v, 0, 1]])
    M = np.diag([np.sqrt(asp), 1 / np.sqrt(asp), 1]) @ shift(np.exp(sh), v, u) @ F @ shift(np.exp(sv), u, v) @ S @ R @ F
    c4 = apply(M, np.array([[0, 0], [w - 1, 0], [0, h - 1], [w - 1, h - 1]], float)); lo = c4.min(0)
    return np.array([[1, 0, -lo[0]], [0, 1, -lo[1]], [0, 0, 1]]) @ M, c4.max(0) - lo + 1

def solve(q, ratio, w, h):
    def f(p):
        tl, tr, br, bl = apply(homography(p, w, h)[0], q)
        return np.array([tr[1] - tl[1], br[1] - bl[1], bl[0] - tl[0], br[0] - tr[0],
                         ((tr - tl)[0] + (br - bl)[0]) / 2 - ratio * ((bl - tl)[1] + (br - tr)[1]) / 2])
    d0 = q[1] - q[0]; p = np.array([-np.degrees(np.arctan2(d0[1], d0[0])), 0, 0, 0, 1.]); best = None
    for start in (p, p * [-1, 1, 1, 1, 1], np.array([0, 0, 0, 0, 1.])):
        p = start.copy()
        for _ in range(80):
            r = f(p); J = np.stack([(f(p + e) - r) / 1e-5 for e in np.eye(5) * 1e-5], 1)
            d = np.linalg.lstsq(J, -r, rcond=None)[0]
            p = p + d / max(1, np.abs(d / [5, .3, .3, .1, .2]).max()); p[4] = np.clip(p[4], .5, 2)
        e = np.abs(f(p)).max()
        if np.isfinite(e) and (best is None or e < best[1]): best = p, e
    p, e = best
    good = e < .5 and abs(p[0]) < 180 and max(abs(p[1]), abs(p[2])) < 2 and abs(p[3]) < .5
    return p if good else None

def flip(p, o, w, h):
    """darktable's orientation bits: 1 mirrors y, 2 mirrors x, 4 swaps them afterwards"""
    p = np.array(p, float)
    if o & 2: p[:, 0] = w - 1 - p[:, 0]
    if o & 1: p[:, 1] = h - 1 - p[:, 1]
    return p[:, ::-1].copy() if o & 4 else p

def unflip(p, o, w, h):
    """w, h: size before the flip"""
    p = np.array(p, float)
    if o & 4: p = p[:, ::-1].copy()
    if o & 2: p[:, 0] = w - 1 - p[:, 0]
    if o & 1: p[:, 1] = h - 1 - p[:, 1]
    return p

BITS = {0: 0, 1: 0, 2: 2, 3: 3, 4: 1, 5: 4, 6: 5, 7: 7, 8: 6}        # camera's orientation tag to darktable's bits

def read_orientation(path):
    """the orientation tag of the picture itself, or None"""
    with open(path, 'rb') as f: d = f.read(1 << 20)
    # canon cr3 keeps it in a box called CMT1, jpeg, heif and raf after the word Exif, other raws at the start
    at = [d.find(b'CMT1') + 4] if b'CMT1' in d else [m.end() for m in re.finditer(b'Exif\0\0', d)] + [0]
    for t in at:
        end = {b'II': 'little', b'MM': 'big'}.get(d[t:t + 2])
        if end is None: continue
        num = lambda i, n: int.from_bytes(d[t + i:t + i + n], end)
        ifd = num(4, 4)
        for i in range(min(num(ifd, 2), 200)):
            if num(ifd + 2 + 12 * i, 2) == 0x112: return num(ifd + 2 + 12 * i + 8, 2)
        return 1
    return 1 if d[:3] in (b'\xff\xd8\xff', b'\x89PN') else None      # nothing to say about it

def file_orientation(path):
    """darktable's orientation bits for a picture, or None"""
    val = None
    try: val = read_orientation(path)
    except OSError: pass
    if val is None:
        for tool in ('exiftool', '/opt/homebrew/bin/exiftool', '/usr/local/bin/exiftool'):
            try:
                val = subprocess.run([tool, '-n', '-s3', '-IFD0:Orientation', path], capture_output=True, text=True,
                                     creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0)).stdout.strip()
                val = int(val) if val.isdigit() else 1
            except OSError: continue
            break
    return BITS.get(val)

def settings(found, w, h, o):
    """w, h: size of the exported picture, which is after darktable's own orientation step"""
    q, _, edges = found
    bw, bh = (h, w) if o & 4 else (w, h)
    qb = order(unflip(q, o, bw, bh))
    e = [np.linalg.norm(qb[(i + 1) % 4] - qb[i]) for i in range(4)]
    p = solve(qb, (e[0] + e[2]) / (e[1] + e[3]), bw, bh)
    if p is None: return None
    M, size = homography(p, bw, bh)
    E = [flip(apply(M, unflip(c, o, bw, bh)), o, *size) for c in edges]
    fw, fh = size[::-1] if o & 4 else size
    l, t, r, b = E[3][:, 0], E[0][:, 1], E[1][:, 0], E[2][:, 1]; scale = np.array([fw, fh, fw, fh])
    return dict(ashift=p, outer=np.array([l.min(), t.min(), r.max(), b.max()]) / scale,
                inner=np.array([l.max(), t.max(), r.min(), b.min()]) / scale, pixel=[1 / fw, 1 / fh], orientation=[o], size=[w, h])

def save(path, s):
    with open(path + '.new', 'w') as f:
        for k, v in s.items(): f.write(k + ' ' + ' '.join('%.9g' % x for x in v) + '\n')
    os.replace(path + '.new', path)

def restore(path):
    return {l.split()[0]: [float(x) for x in l.split()[1:]] for l in open(path) if l.strip()}

# ---------------------------------------------------------------- jobs

def detect_one(job):
    id_, picture, orient, original, base = job
    cv2.setNumThreads(2)
    try:
        im = load(picture); h, w = im.shape[:2]; found, why = find(im)
        if found is None: return id_, 'fail', ', '.join(why)
        o = int(orient)
        if o < 0:
            o = file_orientation(original)
            if o is None: o = 0; why.append('orientation unknown')
        s = settings(found, w, h, o)
        if s is None: return id_, 'fail', 'outside what rotate and perspective can do'
        save(base, dict(s, auto=[int(orient) < 0], unsure=[bool(why)]))
        return id_, 'review' if why else 'ok', ', '.join(why)
    except Exception as e:
        return id_, 'fail', f'{type(e).__name__}: {e}'.replace('\t', ' ').replace('\n', ' ')[:200]

def verify_one(job):
    """does darktable's result show what the settings were meant to show?"""
    id_, before, after, out = job[:4]
    try:
        s = restore(out); a, b = load(before), load(after); o = int(s['orientation'][0]); w, h = (int(x) for x in s['size'])
        bw, bh = (h, w) if o & 4 else (w, h); M, size = homography(s['ashift'], bw, bh)
        fw, fh = size[::-1] if o & 4 else size; c = np.array([float(x) for x in job[4:8]]) * [fw, fh, fw, fh]
        W_, H_ = 480, max(8, round(480 * (c[3] - c[1]) / (c[2] - c[0])))
        real = b.shape[1] / b.shape[0]; want = (c[2] - c[0]) / (c[3] - c[1])
        if abs(real / want - 1) > .01: return id_, 'review', 'darktable gave a different shape than planned'
        g = np.stack(np.meshgrid(c[0] + (np.arange(W_) + .5) * (c[2] - c[0]) / W_, c[1] + (np.arange(H_) + .5) * (c[3] - c[1]) / H_), -1).reshape(-1, 2)
        src = flip(apply(np.linalg.inv(M), unflip(g, o, *size)), o, bw, bh).astype(np.float32).reshape(H_, W_, 2)
        k = max(1, int(w / 1400)); sm = cv2.resize(a, None, fx=1 / k, fy=1 / k, interpolation=cv2.INTER_AREA)
        x = cv2.cvtColor(cv2.remap(sm, src[..., 0] / k, src[..., 1] / k, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE), cv2.COLOR_BGR2GRAY)
        y = cv2.cvtColor(cv2.resize(b, (W_, H_), interpolation=cv2.INTER_AREA), cv2.COLOR_BGR2GRAY)
        cc = float(np.corrcoef(x.ravel().astype(float), y.ravel().astype(float))[0, 1])
        return (id_, 'ok', '%.3f' % cc) if cc > .93 else (id_, 'review', 'darktable shows a different area than planned (%.2f)' % cc)
    except Exception as e:
        return id_, 'review', f'could not check: {type(e).__name__}'

def serve(folder):
    def age():
        try: return time.time() - os.path.getmtime(folder + '/alive')
        except OSError: return 1e9
    running = {}
    with ProcessPoolExecutor(WORKERS) as ex:
        while not os.path.exists(folder + '/stop') and age() < ABANDONED:
            for name in sorted(os.listdir(folder)):
                if not name.endswith('.job'): continue
                try:
                    with open(f'{folder}/{name}', encoding='utf-8') as f: row = f.read().rstrip('\n').split('\t')
                    os.remove(f'{folder}/{name}')
                except PermissionError: continue      # on windows, a virus scanner may hold it for a moment
                running[ex.submit(detect_one if name.endswith('.detect.job') else verify_one, row)] = name[:-4]
            for f in [f for f in running if f.done()]:
                name = running.pop(f)
                try: r = f.result()
                except Exception as e: r = (name.split('.')[0], 'fail', type(e).__name__)
                with open(f'{folder}/{name}.tmp', 'w', encoding='utf-8') as o: o.write('\t'.join(r) + '\n')
                os.rename(f'{folder}/{name}.tmp', f'{folder}/{name}.result')
            time.sleep(.05)
        ex.shutdown(cancel_futures=True)
    if os.path.basename(folder).startswith('photo-extract-'): shutil.rmtree(folder, ignore_errors=True)

if __name__ == '__main__':
    if len(sys.argv) not in (3, 4) or sys.argv[1] != 'serve': sys.exit(__doc__)
    errors = sys.argv[3] if len(sys.argv) == 4 else os.devnull
    if errors != os.devnull and os.path.exists(errors): os.remove(errors)
    try: serve(sys.argv[2])
    except Exception:
        with open(errors, 'w', encoding='utf-8') as f: traceback.print_exc(file=f)
