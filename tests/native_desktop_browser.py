"""Render synthetic first-install, upgraded and rolled-back ASAR resources.

LaunchServices, signing, Python runtime and all devices are mocked. Only the
real public entry scripts extracted from the synthetic ASARs reach Chromium.
Requires the legacy commit locally; never fetches or installs dependencies.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess

from playwright.sync_api import sync_playwright, expect
from native_desktop_payloads import packaged_resources

ROOT = Path(__file__).resolve().parents[1]


def contrast(foreground, background):
    def luminance(color):
        rgb = [float(value) for value in re.findall(r'[\d.]+', color)]
        assert len(rgb) == 3 or len(rgb) == 4 and rgb[3] == 1, color
        linear = [value / 255 / 12.92 if value / 255 <= .04045 else ((value / 255 + .055) / 1.055) ** 2.4 for value in rgb[:3]]
        return sum(value * weight for value, weight in zip(linear, [.2126, .7152, .0722]))
    a, b = sorted([luminance(foreground), luminance(background)])
    return (b + .05) / (a + .05)


def check_dialog(page, dialog, width, height):
    dialog.evaluate('(node) => node.scrollTop = 0')
    box = dialog.bounding_box()
    assert abs(box['x'] - (width - box['width']) / 2) <= 1, box
    assert abs(box['y'] - (height - box['height']) / 2) <= 1, box
    assert 0 <= box['x'] and box['x'] + box['width'] <= width
    assert 0 <= box['y'] and box['y'] + box['height'] <= height
    assert dialog.locator('h2').bounding_box()['y'] >= 32, 'title overlaps the window controls'
    assert dialog.evaluate('(node) => node.scrollWidth <= node.clientWidth'), 'dialog overflows horizontally'
    assert page.evaluate('document.documentElement.scrollWidth<=innerWidth')
    styles = {}
    for name in ['取消', '保存', '保存并打开']:
        button = dialog.get_by_role('button', name=name, exact=True)
        metrics = lambda: button.evaluate('''node => {
            const s = getComputedStyle(node);
            return {color:s.color, background:s.backgroundColor, border:s.borderStyle,
                radius:parseFloat(s.borderRadius), cursor:s.cursor};
        }''')
        normal = metrics()
        assert normal['border'] == 'solid' and normal['radius'] >= 4, normal
        ratios = {'normal': contrast(normal['color'], normal['background'])}
        button.hover()
        hovered = metrics()
        assert hovered['background'] != normal['background'], hovered
        ratios['hover'] = contrast(hovered['color'], hovered['background'])
        button.evaluate('(node) => node.disabled = true')
        try:
            disabled = metrics()
            assert disabled['cursor'] == 'not-allowed', disabled
            ratios['disabled'] = contrast(disabled['color'], disabled['background'])
        finally:
            button.evaluate('(node) => node.disabled = false')
        assert min(ratios.values()) >= 4.5, (name, ratios)
        styles[name] = {'background': normal['background'], 'contrast': ratios}
        page.mouse.move(0, 0)
    assert styles['保存并打开']['background'] != styles['保存']['background']
    dialog.locator('input').focus()
    page.keyboard.press('Tab')
    cancel = dialog.get_by_role('button', name='取消', exact=True)
    expect(cancel).to_be_focused()
    assert cancel.evaluate('''node => {
        const s = getComputedStyle(node);
        return node.matches(':focus-visible') && s.outlineStyle === 'solid' && parseFloat(s.outlineWidth) >= 2;
    }'''), 'keyboard focus must be visible'
    save = dialog.get_by_role('button', name='保存并打开', exact=True)
    save.scroll_into_view_if_needed()
    button = save.bounding_box()
    assert 0 <= button['y'] and button['y'] + button['height'] <= height
    return {'viewport': [width, height], 'box': box, 'buttons': styles, 'keyboardFocusVisible': True}


def run(output, chromium, legacy_ref):
    output.mkdir(parents=True, exist_ok=True)
    payloads = packaged_resources(output, legacy_ref)
    results = {}
    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=chromium, args=['--no-sandbox'])
        try:
            for label in payloads:
                server = subprocess.Popen(['node', 'tests/native_desktop_fixture.js'], cwd=ROOT,
                    env={**os.environ, 'GMSSH_NATIVE_TEST_ASSETS': str(output / label)}, stdout=subprocess.PIPE, text=True)
                context = None
                try:
                    address = json.loads(server.stdout.readline())['url']
                    context = browser.new_context(viewport={'width': 1440, 'height': 900}, locale='zh-CN')
                    context.route('**/*', lambda route: route.continue_() if route.request.url.startswith(address) else route.abort())
                    page = context.new_page()
                    errors = []
                    page.on('pageerror', lambda error: errors.append(str(error)))
                    page.goto(address, wait_until='networkidle')
                    # Reproduce the host page reset without relying on vendor CSS.
                    page.add_style_tag(content='*{margin:0;padding:0}button{color:#000;background:transparent;border:0;border-radius:0}')
                    if label == 'rolled-back':
                        page.locator('[data-windows-machine] iframe').wait_for()
                        assert page.locator('.gm-native-desktop-dialog').count() == 0
                        assert page.request.get(address + 'state').json()['attempts'] == 0
                        page.screenshot(path=str(output / 'rolled-back.png'))
                        results[label] = {'passed': 3, 'checks': ['historical embedded viewer restored', 'native UI/module absent', 'no native handoff']}
                    else:
                        page.get_by_role('button', name='运行原生入口验收').click()
                        page.wait_for_function('window.fixtureResult', timeout=30000)
                        result = page.evaluate('window.fixtureResult')
                        if result.get('error'):
                            page.screenshot(path=str(output / (label + '-failure.png')))
                            (output / (label + '-failure.json')).write_text(json.dumps({
                                'result': result, 'state': page.request.get(address + 'state').json()}, ensure_ascii=False, indent=2))
                            raise AssertionError(result)
                        dialog = page.get_by_role('dialog', name='RustDesk 连接设置')
                        expect(dialog).to_be_visible()
                        layouts = []
                        for width, height in [(1440, 900), (420, 700), (360, 400), (360, 240)]:
                            page.set_viewport_size({'width': width, 'height': height})
                            layouts.append(check_dialog(page, dialog, width, height))
                            page.screenshot(path=str(output / f'{label}-{width}x{height}.png'))
                        result['layoutViewports'] = [layout['viewport'] for layout in layouts]
                        result['dialogStyles'] = layouts
                        results[label] = result
                    assert not errors, errors
                finally:
                    if context:
                        context.close()
                    server.terminate()
                    server.wait(timeout=10)
        finally:
            browser.close()
    (output / 'results.json').write_text(json.dumps(results, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(results, ensure_ascii=False))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--chromium', default=shutil.which('chromium'))
    parser.add_argument('--legacy-ref', default='69d09ab2dcfb0c852a7e81a56b53e72a9e5a85a2')
    args = parser.parse_args()
    if not args.chromium:
        parser.error('Chromium is required; dependencies are never installed automatically')
    run(args.output.resolve(), args.chromium, args.legacy_ref)
