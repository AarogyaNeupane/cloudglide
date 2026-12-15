"""Serve the drop fixture on 127.0.0.1 and append every report it sends to a JSON Lines log.

Usage: python3 scripts/drag-drop/server.py --port 8765 --log /tmp/drops.jsonl
"""
import argparse
import http.server
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, default=8765)
    parser.add_argument('--log', type=Path, required=True)
    args = parser.parse_args()

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.split('?')[0] not in ('/', '/fixture.html'):
                self.send_error(404)
                return
            body = (ROOT / 'fixture.html').read_bytes()
            self.send_response(200)
            self.send_header('Content-Type', 'text/html; charset=utf-8')
            self.send_header('Cache-Control', 'no-store')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            length = int(self.headers.get('Content-Length') or 0)
            raw = self.rfile.read(length)
            try:
                payload = json.loads(raw or b'{}')
            except ValueError:
                payload = {'raw': raw.decode('utf-8', 'replace')}
            payload['event'] = self.path.strip('/')
            with args.log.open('a') as handle:
                handle.write(json.dumps(payload) + '\n')
            self.send_response(204)
            self.end_headers()

        def log_message(self, *_):
            pass

    http.server.ThreadingHTTPServer(('127.0.0.1', args.port), Handler).serve_forever()


if __name__ == '__main__':
    main()
