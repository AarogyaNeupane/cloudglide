"""Relay an isolated, already open Calculator to the signed-in host for QA."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
from uuid import uuid4


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('session', help='Active disposable Revyl macOS guest')
    parser.add_argument('probe', type=Path, help='The same probe binary as on the guest')
    parser.add_argument('instruction', help='Only a reversible Calculator task')
    parser.add_argument('expected', help='Independent AX postcondition, never sent to the model')
    parser.add_argument('--share-test-screen', action='store_true', required=True,
                        help='Allow the local Codex subscription to see the clean guest screen')
    args = parser.parse_args()
    job = 'probe-' + uuid4().hex
    os.environ.setdefault('REVYL_CALLER', 'skill:revyl-cli/router@0.2.70')

    def guest(operation, *parts, check=True):
        command = ['revyl', 'computer', *operation.split(), args.session, '--intent',
                   'Check a disposable desktop interaction', *parts]
        return subprocess.run(command, check=check, capture_output=True, timeout=30)

    def display():
        tree = json.loads(guest('ax', '--json').stdout)
        if tree['app'] != 'Calculator' or tree['window'] != 'Calculator' or tree['truncated']:
            raise RuntimeError('Requires an isolated Calculator window')
        return [node['name'] for node in tree['elements'] if node['role'] == 'text']

    if display() != ['0']:
        raise RuntimeError('Expected a fresh zero display')
    if args.expected == '0':
        raise RuntimeError('Choose a nonzero test result')

    with tempfile.TemporaryDirectory(prefix='cloudglide-probe-') as root:
        # Only the clean guest executes proposed actions. The host has no input executor.
        start = time.monotonic()
        shell = ('set -eu; umask 077; mkdir "$1"; '
                 'export DYLD_FRAMEWORK_PATH="$PWD/Cloudglide.app/Contents/Frameworks"; '
                 'nohup ./probe guest "$1" "$2" </dev/null > "$1/report" 2>&1 &')
        guest('exec', '--', '/bin/zsh', '-c', shell, 'test', job, args.instruction)
        report = b''
        for step in range(1, 12):
            request = Path(root) / f'request-{step}.json'
            response = Path(root) / f'response-{step}.json'
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                data = guest('files read', f'{job}/{request.name}', check=False)
                if data.returncode == 0 and data.stdout.strip():
                    json.loads(data.stdout)
                    request.write_bytes(data.stdout)
                    break
                status = guest('files read', f'{job}/report', check=False)
                report = status.stdout
                if report.strip():
                    break
                time.sleep(0.16)
            if not request.exists():
                break
            print('Step', step, 'at', round(time.monotonic()-start, 2), 'seconds', flush=True)
            subprocess.run([args.probe.resolve(), 'host', request, response, '--share-test-screen'],
                           check=True, timeout=23)
            guest('exec', '--stdin', response, '--', '/bin/zsh', '-c',
                  'umask 077; cat > "$1.part" && mv "$1.part" "$1"', 'reply', f'{job}/{response.name}')
        print(report.decode('utf-8', 'replace'))
        observed = display()
        print('Final AX display', observed, 'after', round(time.monotonic()-start, 2), 'seconds')
        if not report.strip() or json.loads(report).get("succeeded") is not True or observed != [args.expected]:
            raise RuntimeError('Result unverified. Inspect guest before retrying.')


if __name__ == '__main__':
    main()
