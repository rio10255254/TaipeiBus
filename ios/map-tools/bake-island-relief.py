"""Bake the island's Web-Mercator hillshade from AWS terrarium DEM tiles, leaving room for the finer
one of greater Taipei (bake-relief.py): where that one fades in, this one fades out."""
# Usage: python3 -I bake-island-relief.py dem-cache-dir ../TaipeiBus/hillshade-island.png
import math, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
import numpy as np
from PIL import Image
cache, out = sys.argv[1], sys.argv[2]
WEST, EAST, SOUTH, NORTH = 119.95, 122.10, 21.80, 25.40
TAIPEI = (120.95, 122.10, 24.55, 25.36)
Z, WIDTH = 11, 1800
def tx(lon): return (lon + 180) / 360 * 2**Z
def ty(lat): r = math.radians(lat); return (1 - math.log(math.tan(r) + 1 / math.cos(r)) / math.pi) / 2 * 2**Z
x0, x1, y0, y1 = tx(WEST), tx(EAST), ty(NORTH), ty(SOUTH)
xs, ys = range(int(x0), int(x1) + 1), range(int(y0), int(y1) + 1)
def fetch(tile):
    path = f'{cache}/{Z}_{tile[0]}_{tile[1]}.png'
    if not os.path.exists(path):
        subprocess.run(['curl', '-sf', '--retry', '3', '-o', path, f'https://s3.amazonaws.com/elevation-tiles-prod/terrarium/{Z}/{tile[0]}/{tile[1]}.png'], check=True)
with ThreadPoolExecutor(16) as pool: list(pool.map(fetch, [(x, y) for x in xs for y in ys]))
mosaic = np.zeros((len(ys) * 256, len(xs) * 256), np.float32)
for j, y in enumerate(ys):
    for i, x in enumerate(xs):
        c = np.asarray(Image.open(f'{cache}/{Z}_{x}_{y}.png').convert('RGB'), np.float32)
        mosaic[j*256:j*256+256, i*256:i*256+256] = c[..., 0] * 256 + c[..., 1] + c[..., 2] / 256 - 32768
elev = np.maximum(mosaic[int((y0-ys[0])*256):int((y1-ys[0])*256), int((x0-xs[0])*256):int((x1-xs[0])*256)], 0)
h, w = elev.shape
rows = (y0 + (np.arange(h) + 0.5) / 256)
lats = np.degrees(np.arctan(np.sinh(math.pi * (1 - 2 * rows / 2**Z))))
lons = WEST + (np.arange(w) + 0.5) / w * (EAST - WEST)
pixel = (40075016.686 * np.cos(np.radians(lats)) / (256 * 2**Z))[:, None]
gy, gx = np.gradient(elev); gy, gx = gy / pixel, gx / pixel
slope, aspect = np.arctan(1.6 * np.hypot(gx, gy)), np.arctan2(-gx, gy)
azimuth, altitude = math.radians(315), math.radians(45)
shade = math.sin(altitude) * np.cos(slope) + math.cos(altitude) * np.sin(slope) * np.cos(azimuth - math.pi / 2 - aspect)
flat = math.sin(altitude)
sa = np.clip(np.clip((flat - shade) / flat, 0, 1) * 1.35, 0, 1) * 0.62
la = np.clip(np.clip((shade - flat) / (1 - flat), 0, 1) * 1.2, 0, 1) * 0.38
shadow = sa >= la
def ease(t): t = np.clip(t, 0, 1); return t * t * (3 - 2 * t)
west, east, south, north = TAIPEI  # the same 9 % and 12 % edges as the finer picture
across = ease(np.minimum(lons - west, east - lons) / ((east - west) * 0.09)) * (lons > west)
down = ease(np.minimum(lats - south, north - lats) / ((north - south) * 0.12)) * ((lats > south) & (lats < north))
fine = down[:, None] * across[None, :]
fine[:, :] = np.maximum(fine, 0)
rgba = np.zeros((h, w, 4), np.float32)
for k, (dark, light) in enumerate([(52, 255), (66, 255), (54, 255)]): rgba[..., k] = np.where(shadow, dark, light)
rgba[..., 3] = np.where(shadow, sa, la) * 255 * (1 - fine)
image = Image.fromarray(rgba.astype(np.uint8), 'RGBA').resize((WIDTH, round(h * WIDTH / w)), Image.LANCZOS)
image.quantize(colors=128, method=Image.Quantize.FASTOCTREE).save(out, optimize=True)
print(image.size, os.path.getsize(out))
