"""Real drag-and-drop smoke test for a Mac with a logged-in desktop.

It serves the HTML5 drop fixture on 127.0.0.1, opens it in a browser, creates test files with
known SHA-256 digests, runs the probe (Cloudglide's real drag executor) and checks that the page
received exactly those files through a real `drop` event.

The process that runs this script (Terminal, or the agent host) needs Accessibility access,
because the probe posts mouse events. The pointer moves during the test; do not touch the mouse.

Examples:
  python3 scripts/drag-drop/smoke-test.py --browser safari --scenario files --mode armed
  python3 scripts/drag-drop/smoke-test.py --browser chrome --scenario finder --mode basic --legacy
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent
BROWSERS = {
    'safari': ('Safari', 'com.apple.Safari'),
    'chrome': ('Google Chrome', 'com.google.Chrome'),
    'aside': ('Aside', 'at.studio.AsideBrowser'),
    'helium': ('Helium', 'net.imput.helium'),
}


def osascript(script):
    subprocess.run(['osascript', '-e', script], check=True, capture_output=True, timeout=20)


def screen_size():
    out = subprocess.run(['osascript', '-e', 'tell application "Finder" to get bounds of window of desktop'],
                         check=True, capture_output=True, text=True).stdout
    _, _, width, height = [int(v.strip()) for v in out.split(',')]
    return width, height


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--browser', choices=BROWSERS, default='safari')
    parser.add_argument('--scenario', choices=['files', 'finder'], default='files')
    parser.add_argument('--mode', choices=['basic', 'armed', 'reject'], default='armed')
    parser.add_argument('--legacy', action='store_true', help='Replay the pre-fix event sequence (finder only)')
    parser.add_argument('--count', type=int, default=1, help='Number of files to drop (files scenario)')
    parser.add_argument('--probe', type=Path, default=HERE.parents[1] / '.build/drag-drop-qa/probe')
    parser.add_argument('--port', type=int, default=8765)
    args = parser.parse_args()

    app_name, bundle_id = BROWSERS[args.browser]
    run_id = uuid.uuid4().hex[:8]
    work = Path(tempfile.mkdtemp(prefix='cloudglide-drop-'))
    log = work / 'events.jsonl'
    files = []
    for i in range(args.count if args.scenario == 'files' else 1):
        path = work / f'drop-test-{run_id}-{i + 1}.png'
        path.write_bytes(os.urandom(64 * 1024 + i))
        files.append(path)
    expected = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in files}

    server = subprocess.Popen([sys.executable, str(HERE / 'server.py'), '--port', str(args.port), '--log', str(log)])
    try:
        time.sleep(0.6)
        width, height = screen_size()
        url = f'http://127.0.0.1:{args.port}/?mode={args.mode}&run={run_id}'
        split = int(width * 0.62) if args.scenario == 'finder' else width
        osascript(f'tell application "{app_name}" to activate')
        if args.browser == 'safari':
            osascript(f'tell application "Safari" to make new document with properties {{URL:"{url}"}}')
        else:
            # Chromium-based browsers share Chrome's scripting dictionary.
            osascript(f'tell application "{app_name}" to make new window')
            osascript(f'tell application "{app_name}" to set URL of active tab of front window to "{url}"')
        time.sleep(1.5)
        osascript(f'tell application "{app_name}" to set bounds of front window to {{0, 30, {split}, {height}}}')
        if args.scenario == 'finder':
            osascript(f'tell application "Finder" to open (POSIX file "{work}" as alias)')
            time.sleep(0.8)
            osascript('tell application "Finder" to set current view of front window to icon view')
            # Keep the icons below the top-right corner, where notification banners appear.
            top = int(height * 0.35)
            osascript(f'tell application "Finder" to set bounds of front window to {{{split + 10}, {top}, {width - 10}, {height - 90}}}')
            osascript('tell application "Finder" to activate')
        time.sleep(1.0)

        command = [str(args.probe.resolve()), args.scenario, '--target', 'DROPZONE', '--app', bundle_id]
        if args.scenario == 'finder':
            command += ['--icon', files[0].name] + (['--legacy'] if args.legacy else [])
        else:
            command += [str(p) for p in files]
        started = time.monotonic()
        probe = subprocess.run(command, capture_output=True, text=True, timeout=60)
        print('probe:', probe.stdout.strip() or probe.stderr.strip())
        time.sleep(1.5)

        events = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        events = [e for e in events if e.get('run') == run_id]
        drops = [e for e in events if e['event'] == 'drop']
        received = {f['name']: f['sha256'] for d in drops for f in d.get('files', [])}
        counts = (drops[-1] if drops else next((e for e in reversed(events) if 'counts' in e), {})).get('counts', {})
        navigated = any(e['event'] == 'leave' for e in events) and not drops
        try:
            outcome = json.loads(probe.stdout.strip().splitlines()[-1])
        except (ValueError, IndexError):
            outcome = {}
        reported = outcome.get('succeeded')  # None for --legacy, which has no outcome
        ready = any(e['event'] == 'ready' for e in events)
        file_count = sum(len(d.get('files', [])) for d in drops)
        if args.mode == 'reject':
            # The page must receive nothing, and Cloudglide must report the drop as failed whether the
            # browser refused it or opened the file itself.
            detail = outcome.get('detail', '')
            ok = (probe.returncode == 0 and ready and not drops and reported is False
                  and ('opened' in detail or 'rejected' in detail))
        else:
            ok = (probe.returncode == 0 and ready and len(drops) == 1 and file_count == len(expected)
                  and received == expected and reported is not False)
        print(json.dumps({
            'browser': args.browser, 'scenario': args.scenario, 'mode': args.mode, 'legacy': args.legacy,
            'run': run_id, 'passed': ok, 'drops': len(drops), 'files_match': received == expected,
            'received': sorted(received), 'counts': counts, 'browser_opened_file_instead': navigated,
            'seconds': round(time.monotonic() - started, 2),
        }, sort_keys=True))
        return 0 if ok else 1
    finally:
        server.terminate()
        try:
            osascript(f'tell application "{app_name}" to close front window')
        except subprocess.CalledProcessError:
            pass
        if args.scenario == 'finder':
            try:
                osascript('tell application "Finder" to close front window')
            except subprocess.CalledProcessError:
                pass


if __name__ == '__main__':
    sys.exit(main())
