"""Compare the production chat renderers on a Retina Mac. See README.md."""
import argparse
import base64
import csv
import json
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess

import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
CASES = json.loads((ROOT / 'rune/markdown.json').read_text())
OUT = ROOT.parents[1] / 'macos/.build/markdown'
SIZES = {'mac': (700, 400), 'phone': (394, 600)}


def capture(job):
    engine, binary, layout, theme, name, dest = job
    dest.parent.mkdir(parents=True, exist_ok=True)
    items = dest.with_suffix('.json')
    icon = ROOT.parents[1] / 'macos/Resources/ProviderImages/webstorm.png'
    body = CASES[name].replace('{icon}', icon.as_uri())
    items.write_text(json.dumps([dict(id='1', kind='user' if name == 'bubble' else 'text', text=body, gap=14)]))
    w, h = SIZES[layout]
    env = os.environ.copy()
    for key in 'REVIEW SUMMARY DARK PHONE THREAD UP BAR STREAM WAIT_MEDIA'.split():
        env.pop(key, None)
    if theme == 'dark':
        env['DARK'] = '1'
    if name in ('inline-math', 'display-math', 'image', 'diagram', 'syntax'):
        env['WAIT_MEDIA'] = '1'
    if layout == 'phone':
        env['PHONE'] = '1'
    env.update(ITEMS=str(items), W=str(w), H=str(h), OUT=str(dest), WAIT='1100')
    cmd = [str(binary.resolve())]
    if engine != 'gpui':
        cmd.extend(['--snap', str(dest), '--size', f'{w}x{h}', '--scale', '2', '--settle'])
    for _ in range(3):
        dest.unlink(missing_ok=True)
        result = subprocess.run(cmd, env=env, cwd=ROOT, capture_output=True, timeout=20)
        if result.returncode or not dest.exists():
            raise RuntimeError(f'{dest}: {result.stderr.decode()[-500:]}')
        with Image.open(dest) as im:
            if im.size != (2*w, 2*h):
                raise ValueError(f'Check display scale and screen lock for {dest}: {im.size}')
            # Ignore the window's rounded outer corners when testing for blank frames.
            bounds = im.crop((40, 12, im.width - 40, im.height - 12)).getextrema()
            if max(hi - lo for lo, hi in bounds[:3]) >= 80:
                break
        env['WAIT'] = '1800'
    else:
        raise ValueError(f'Blank capture: {dest}')
    print(dest.relative_to(dest.parents[2]), flush=True)


def compare(reference, candidate):
    # Exclude only the non-opaque pixels of the macOS window corners.
    if candidate.shape != reference.shape:
        raise ValueError('The two captures must have identical dimensions')
    if not np.array_equal(reference[-40, 10], candidate[-40, 10]):
        raise ValueError('Capture backgrounds differ. Check the GPUI phone palette in README.md.')
    opaque = reference[:, :, 3] == 255
    a, b = reference[:, :, :3], candidate[:, :, :3]
    delta = np.abs(a - b)
    delta[~opaque] = 0
    peak = delta.max(axis=2)
    return {
        'pixels': int(opaque.sum()),
        'changed': int(np.count_nonzero(peak)),
        'over_12': int(np.count_nonzero(peak > 12)),
        'rgb_mae': round(float(delta.sum()) / (3 * opaque.sum()), 6),
    }


def report(out, selected, before):
    records = []
    for variant, name in selected:
        paths = {'gpui': out / 'gpui', 'rune': out / 'rune'}
        if before:
            paths['before'] = before
        images = {key: path / variant / f'{name}.png' for key, path in paths.items()}
        if len({p.with_suffix('.json').read_text() for p in images.values()}) != 1:
            raise ValueError(f'Inputs differ for {variant}/{name}. Regenerate the captures.')

        def pixels(path):
            with Image.open(path) as image:
                return np.asarray(image.convert('RGBA'), dtype=np.int16)

        reference = pixels(images['gpui'])
        row = {'variant': variant, 'feature': name}
        for key in images:
            if key != 'gpui':
                prefix = '' if key == 'rune' else 'before_'
                for field, value in compare(reference, pixels(images[key])).items():
                    row[prefix + field] = value
        records.append({'stats': row, 'images': {
            key: base64.b64encode(path.read_bytes()).decode() for key, path in images.items()
        }})
    with (out / 'pixels.csv').open('w', newline='') as file:
        writer = csv.DictWriter(file, fieldnames=records[0]['stats'].keys())
        writer.writeheader()
        writer.writerows(record['stats'] for record in records)
    template = (ROOT / 'rune/markdown-report.html').read_text()
    page = template.replace('/*CAPTURES*/', json.dumps(records))
    (out / 'index.html').write_text(page)
    print(f'{len(records)} comparisons in {out / "index.html"}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--before', type=Path, help='Optional additional Rune capture directory')
    parser.add_argument('--out', default=OUT, type=Path)
    parser.add_argument('--gpui', type=Path, default=ROOT / 'mac/target/release/chat-page')
    parser.add_argument('--rune', type=Path, default=ROOT / 'target/debug/rune-page')
    parser.add_argument('--render', choices=['gpui', 'rune', 'both', 'report'], default='both')
    parser.add_argument('--layout', choices=[*SIZES, 'both'], default='both')
    parser.add_argument('--theme', choices=['light', 'dark', 'both'], default='both')
    parser.add_argument('cases', nargs='*')
    args = parser.parse_args()
    out = args.out.resolve()
    selected = []
    jobs = []
    for layout in SIZES:
        if args.layout not in ('both', layout):
            continue
        for theme in ['light', 'dark']:
            if args.theme not in ('both', theme):
                continue
            for name in args.cases or CASES:
                if name not in CASES:
                    parser.error(f'Unknown case {name}')
                selected.append((f'{layout}-{theme}', name))
                for engine in ('gpui', 'rune'):
                    if args.render in ('both', engine):
                        jobs.append((engine, getattr(args, engine), layout, theme, name,
                                     out / engine / f'{layout}-{theme}' / f'{name}.png'))
    with ThreadPoolExecutor(max_workers=3) as pool:
        list(pool.map(capture, jobs))
    if args.render in ('both', 'report'):
        report(out, selected, args.before)


if __name__ == '__main__':
    main()
