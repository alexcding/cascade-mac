"""Render the same inventory as CascadeTests and align each window in points."""
from pathlib import Path
import argparse
import base64
import json
import shutil
import struct
import subprocess

ROOT = Path(__file__).resolve().parent
OUT = ROOT / 'target/native-comparison'
MAC = ROOT.parent.parent / 'macos/.build'
PATHS = {'overview': [], 'pulls': ['nav-Pulls'], 'automation': ['nav-Automation'],
         'new-task': ['new-task'], 'project': ['edit-p'], 'tickets': ['nav-Tickets'], 'board': ['nav-Board("p")']}
EXPECTED = {
    'overview': 'dashboard-totals', 'tickets': 'ticket-search', 'board': 'board-query',
    'project': 'project-settings-page', 'automation': 'automation-search',
    'pulls': 'pull-search', 'new-task': 'start-submit',
}
for section in ('general', 'browser', 'worktrees', 'terminal', 'text-editor', 'integrations',
                'voice', 'shortcuts', 'remote', 'system', 'activity'):
    PATHS['settings-' + section] = ['account', 'account-settings', 'settings-' + section.removeprefix('text-')]


def check_size(path, w, h):
    with path.open('rb') as stream:
        header = stream.read(24)
    width, height = struct.unpack('>II', header[16:24])
    if (width, height) not in [(w, h), (2*w, 2*h)]:
        raise ValueError(f'{path} is {width}×{height}, expected {w}×{h} points at 1× or 2×')


def render(name, compact):
    settings = name.startswith('settings-')
    w, h = ((720, 560) if compact else (820, 720)) if settings else (
        (760, 480) if compact else (1000, 680))
    # Match the content bounds of the Mac window inside Rune's in-window sheet.
    size = f'{w + 32}x{h + 36}' if settings else f'{w}x{h}'
    base = OUT / f'{name}-{w}'
    clicks = [dict(t=(i+1)*.13, type='click', key=key) for i, key in enumerate(PATHS[name])]
    script = base.with_suffix('.steps.json')
    script.write_text(json.dumps(clicks))
    image = base.with_suffix('.png')
    tree = base.with_suffix('.json')
    subprocess.run([ROOT / 'target/debug/cascade-rune', '--scene', 'native-reference',
                    '--size', size, '--theme', 'dark' if compact else 'light', '--scale', '2',
                    '--script', script, '--at', '1.0', '--tree', tree, '--snap', image],
                   cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    check_size(image, *(int(n) for n in size.split('x')))
    layout = json.loads(tree.read_text())
    nodes = layout['elements']
    for node in nodes:
        if node.get('role') in {'button', 'dialog', 'textbox'}:
            x, _, width, _ = node['rect']
            if x < -0.5 or x + width > layout['viewport'][0] + 0.5:
                raise ValueError(f"{name} overflow at {size} in {node['path']}")
    if not settings:
        if not any(node.get('key') == EXPECTED[name] for node in nodes):
            raise ValueError(f'Navigation failed for {name} at {size}')
    else:
        sheet, = [n for n in nodes if n['path'].endswith('/sheet-Settings')]
        assert sheet['rect'] == [16, 18, w, h], (name, sheet['rect'])
        section = PATHS[name][-1].split('-')[-1].title()
        assert any(n['path'].endswith('/preferences-' + section) for n in nodes), name
    refs = {}
    for title, folder in [('SwiftUI', 'SWIFT-REFERENCE'), ('AppKit', 'APPKIT-REFERENCE')]:
        original = MAC / folder / image.name
        if original.exists():
            check_size(original, w, h)
            dest = OUT / (title + '-' + image.name)
            shutil.copyfile(original, dest)
            refs[title] = dest.name
    return dict(id=name, w=w, h=h, compact=compact, sheet=settings, rune=image.name, refs=refs)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-appkit', action='store_true')
    parser.add_argument('--portable', action='store_true', help='Also embed images in one HTML file')
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    subprocess.run(['cargo', 'build', '--locked'], cwd=ROOT, check=True)
    rows = [render(name, compact) for compact in (False, True) for name in PATHS]
    html = (ROOT / 'comparison.html').read_text().replace('__FRAMES__', json.dumps(rows))
    (OUT / 'index.html').write_text(html)
    print(OUT / 'index.html')
    for key in ('SwiftUI', 'AppKit'):
        print(key, sum(key in r['refs'] for r in rows), 'of', len(rows))

    if args.require_appkit and any('AppKit' not in row['refs'] for row in rows):
        raise SystemExit('Incomplete AppKit capture. Run RuneReferenceTests with CASCADE_NATIVE_REFERENCE=1.')
    if args.portable:
        for row in rows:
            for images, key in [(row, 'rune'), *((row['refs'], k) for k in row['refs'])]:
                encoded = base64.b64encode((OUT / images[key]).read_bytes()).decode('ascii')
                images[key] = 'data:image/png;base64,' + encoded
        page = (ROOT / 'comparison.html').read_text().replace('__FRAMES__', json.dumps(rows))
        portable = OUT / 'Cascade-comparison.html'
        portable.write_text(page)
        print(portable)
