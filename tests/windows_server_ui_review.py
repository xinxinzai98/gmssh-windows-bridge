"""Render a clearly labelled HTML layout review from production PowerShell state.

This is not a Windows screenshot or a substitute for the native control fixture.
No services, credentials, production connections or installations are used.
"""
import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
from threading import Thread


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--powershell', default='pwsh')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parent
    result = subprocess.run([args.powershell, '-NoProfile', '-File', str(root / 'windows-controller-ui-preview-data.ps1')],
                            check=True, capture_output=True, encoding='utf-8')
    states = json.loads(result.stdout)
    data = json.dumps(states, ensure_ascii=False).replace('<', '\\u003c')
    html = (root / 'windows-server-ui-review.html').read_text(encoding='utf-8').replace('__GMSSH_PREVIEW_DATA__', data)
    args.output.mkdir(parents=True, exist_ok=True)
    target = args.output / 'windows-server-ui.html'
    target.write_text(html, encoding='utf-8')
    from playwright.sync_api import sync_playwright
    class Handler(SimpleHTTPRequestHandler):
        def log_message(self, *_):
            pass
    server = ThreadingHTTPServer(('127.0.0.1', 0), partial(Handler, directory=str(args.output)))
    worker = Thread(target=server.serve_forever, daemon=True)
    worker.start()
    try:
        with sync_playwright() as p:
            browser = p.chromium.launch(executable_path='/usr/bin/chromium', headless=True,
                                        args=['--no-sandbox'])
            page = browser.new_page(viewport={'width': 1120, 'height': 1120}, device_scale_factor=1)
            errors = []
            page.on('pageerror', lambda error: errors.append(str(error)))
            page.goto(f'http://127.0.0.1:{server.server_port}/{target.name}')
            for state in ('ready', 'draft', 'offline', 'readonly', 'new'):
                page.locator(f'[data-id="{state}"]').click()
                terminal = page.get_by_role('checkbox', name='终端 / 命令执行', exact=True)
                assert terminal.is_checked() == (state in ('draft', 'offline')), state
                assert terminal.is_disabled() == (state == 'offline'), state
                save = page.get_by_role('button', name='创建授权' if state == 'new' else '保存权限', exact=True)
                assert save.is_enabled() == (state == 'draft'), state
                assert page.locator('.listrow').count() == 2, state
                page.screenshot(path=str(args.output / f'windows-server-{state}.png'), full_page=True)
            page.locator('[data-id="ready"]').click()
            page.locator('#overview-tab').click()
            page.screenshot(path=str(args.output / 'windows-server-overview.png'), full_page=True)
            browser.close()
            if errors:
                raise RuntimeError(errors)
    finally:
        server.shutdown()
        server.server_close()
        worker.join(timeout=2)
    print(json.dumps({'review': str(target), 'screenshots': 6, 'stateAssertions': 20, 'browserErrors': errors,
                      'nativeWindowsValidated': False}))


if __name__ == '__main__':
    main()
