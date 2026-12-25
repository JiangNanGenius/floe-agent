#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run against a local FloeCoreHost only. No model, web service or tool is invoked."""
import json
import os
import secrets
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from http.server import ThreadingHTTPServer

import mock_endpoint_test as fixture


class Model(fixture.MockHandler):
    def do_GET(self):
        self.server.requests.append(False)
        self.send_error(400)

    def do_POST(self):
        cfg = self.server
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        safe = self._auth_ok() and self.headers.get('Cache-Control') == 'no-store' and not self.headers.get('Cookie')
        if cfg.protocol != 'anthropic':
            safe &= body.get('store') is False
        if cfg.requests:
            safe &= cfg.result in json.dumps(body)
        cfg.requests.append(safe)
        if cfg.case == 'redirect':
            self.send_response(307)
            self.send_header('Location', cfg.url + '/ignored')
            self.end_headers()
            return
        events = cfg.begin() if len(cfg.requests) == 1 and cfg.case in ('web', 'forbidden', 'wrong-id') else cfg.final()
        if cfg.protocol == 'chat':
            events.append(b'data: [DONE]\n\n')
        if cfg.case == 'partial':
            events.pop()
        if cfg.case in ('web', 'wrong-id'):
            events = [p.replace(b'exec.shell', b'web_search').replace(b'command', b'query') for p in events]
        # The ordinary mock appends [DONE] even to deliberately truncated fixtures.
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        if cfg.case == 'cancel':
            self.wfile.writelines(events[:-1])
            self.wfile.flush()
            cfg.release.wait(5)
        else:
            self.wfile.writelines(events)


def check(host, server, protocol, case):
    server.case, server.protocol = case, protocol
    server.requests = []
    server.release = threading.Event()
    server.result = secrets.token_hex(8)
    name = 'chat_completion' if protocol == 'chat' else protocol
    server.begin = getattr(fixture, name + '_events')
    server.final = getattr(fixture, name + '_final')
    token = secrets.token_hex(24)
    req = dict(v=1, op='temporary', id='probe', provider=protocol, key=fixture.API_KEY, model='synthetic',
               baseUrl=server.url, messages=[dict(role='user', content=token)])
    if case in ('web', 'wrong-id'):
        req['tools'] = [dict(name='web_search', description='Public text search',
                             parameters=dict(type='object', properties=dict(query=dict(type='string')),
                                             required=['query']))]
    with tempfile.TemporaryDirectory() as work:
        env = dict(HOME=work, TMP=work, TEMP=work, TMPDIR=work, CFFIXED_USER_HOME=work)
        if os.name == 'nt':
            env['SystemRoot'] = os.environ['SystemRoot']
            env['PATH'] = os.path.join(env['SystemRoot'], 'System32')
        with subprocess.Popen([host, '--temporary-chat'], cwd=work, env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            timer = threading.Timer(10, child.kill)
            timer.start()
            try:
                def write(obj):
                    child.stdin.write(json.dumps(obj).encode() + b'\n')
                    child.stdin.flush()

                def read():
                    data = child.stdout.readline(2097152)
                    assert data.endswith(b'\n') and all(s.encode() not in data for s in (token, fixture.API_KEY, server.result))
                    return json.loads(data)

                assert read() == dict(v=1, op='temporary', event='ready')
                write(req)
                calls = 0
                reply = ''
                while True:
                    item = read()
                    assert item['id'] == req['id'] and item['v'] == 1
                    if item['event'] == 'delta':
                        reply += item['text']
                        if case == 'cancel':
                            assert child.poll() is None
                            child.kill()
                            child.wait(timeout=3)
                            server.release.set()
                            break
                    elif item['event'] == 'tool':
                        calls += 1
                        assert case in ('web', 'wrong-id') and calls == 1
                        assert item['name'] == 'web_search' and item['arguments'] == dict(query=fixture.EXPECTED_COMMAND)
                        write(dict(v=1, op='result', id='stale' if case == 'wrong-id' else req['id'],
                                   callId=item['callId'], text=server.result, error=False))
                    else:
                        break
                if case == 'cancel':
                    assert not child.stderr.read() and b'"event":"done"' not in child.stdout.read()
                else:
                    assert child.wait(timeout=5) == 0 and not child.stderr.read() and not child.stdout.read()
            finally:
                timer.cancel()
                if child.poll() is None:
                    child.kill()
            if case == 'cancel':
                assert reply and not calls
            elif case in ('web', 'text'):
                assert item['event'] == 'done' and reply.endswith('done:ok')
            else:
                assert item['event'] == 'error'
            assert server.requests == ([True, True] if case == 'web' else [True])
            assert not any(p.is_file() and (p.suffix in ('.sqlite', '.db', '.log', '.json') or
                           token.encode() in p.read_bytes()) for p in Path(work).rglob('*'))
    print('PASS', protocol, case, flush=True)


if __name__ == '__main__':
    fixture.API_KEY = secrets.token_hex(24)
    with ThreadingHTTPServer(('127.0.0.1', 0), Model) as server:
        server.url = 'http://127.0.0.1:' + str(server.server_port)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            for protocol in ('chat', 'responses', 'anthropic'):
                for case in ('text', 'partial', 'cancel', 'forbidden', 'redirect', 'web', 'wrong-id'):
                    check(Path(sys.argv[1]).resolve(strict=True), server, protocol, case)
        finally:
            server.shutdown()
