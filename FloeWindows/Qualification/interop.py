"""Run the isolated Windows host and the already-built Swift interop client on macOS."""
from pathlib import Path
import json, argparse, os, subprocess, threading, tempfile, sys, stat, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Fixture(BaseHTTPRequestHandler):
    def log_message(self,*args): pass

    def do_POST(self):
        req=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        results=[m['content'] for m in req['messages'] if m['role']=='tool']
        assert len(results)==self.server.requests
        if results: assert 'Report' in results[0]
        if len(results)<2:
            name,args=(('user.ask',dict(question='Which format?')),
                       ('workspace.createFile',dict(path='review.txt',content='approved only')))[len(results)]
            delta={'tool_calls':[{'index':0,'id':'synthetic'+str(len(results)+1),'type':'function',
                                 'function':dict(name=name,arguments=json.dumps(args))}]}
            reason='tool_calls'
        else:
            assert len(results)==2 and results[1]
            delta={'content':'Floe · 验证通过'}
            reason='stop'
        self.server.requests+=1
        self.send_response(200)
        self.send_header('Content-Type','text/event-stream')
        self.end_headers()
        for d,r in ((delta,None),({},reason)):
            chunk=dict(id='chatcmpl-1',object='chat.completion.chunk',created=1,model='fixture',choices=[dict(index=0,delta=d,finish_reason=r)])
            self.wfile.write(('data: '+json.dumps(chunk)+'\n\n').encode())
        self.wfile.write(b'data: [DONE]\n\n')


def read_line(fd,timeout=90):
    deadline=time.monotonic()+timeout
    data=bytearray()
    while time.monotonic()<deadline and len(data)<=8192:
        try:
            chunk=os.read(fd,8193)
        except BlockingIOError:
            chunk=None
        if chunk:
            data.extend(chunk)
            if data.endswith(b'\n'):
                if data.count(b'\n')!=1 or not data.startswith(b'floe-device:'):
                    raise ValueError('unexpected pairing frame')
                return bytes(data)
        time.sleep(.025)
    raise TimeoutError('No valid local ticket')

def main():
    p=argparse.ArgumentParser()
    p.add_argument('--app',type=Path,required=True)
    p.add_argument('--swift-cache',type=Path,required=True)
    p.add_argument('--scratch',type=Path,required=True)
    args=p.parse_args()
    if not (args.swift_cache/'debug').exists() and not (args.swift_cache/'arm64-apple-macosx').exists():
        raise SystemExit('Missing shared prebuilt Swift client')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=args.scratch.resolve()) as lab, ThreadingHTTPServer(('127.0.0.1',0),Fixture) as server:
        root=Path(lab)
        assert stat.S_IMODE(root.stat().st_mode)==0o700
        for name in ('client-out','host-out'):
            os.mkfifo(root/name,0o600)
        server.requests=0
        threading.Thread(target=server.serve_forever,daemon=True).start()
        env=dict(os.environ,FLOE_V2_LAB=lab,FLOE_V2_REVOKE='1',FLOE_V2_PROMPT='Ask for the format, then propose writing review.txt.')
        source=os.open(root/'client-out',os.O_RDONLY|os.O_NONBLOCK|os.O_NOFOLLOW)
        processes=[]
        try:
            host=subprocess.Popen(['dotnet',args.app.resolve(),'--interop',f'http://127.0.0.1:{server.server_port}/v1'],
                env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE)
            processes.append(host)
            client=subprocess.Popen(['swift','test','--package-path','FloeDeviceLink','--scratch-path',args.swift_cache.resolve(),
                '--skip-build','--filter','DeviceNetworkV2Tests/interop'],env=env)
            processes.append(client)
            host.stdin.write(read_line(source))
            host.stdin.close()
            os.set_blocking(host.stdout.fileno(),False)
            ticket=read_line(host.stdout.fileno(),20)
            out=os.open(root/'host-out',os.O_WRONLY|os.O_NONBLOCK|os.O_NOFOLLOW)
            try:
                if os.write(out,ticket)!=len(ticket): raise IOError('incomplete local pairing')
            finally: os.close(out)
            if client.wait(timeout=150)!=0: raise RuntimeError('Swift client failed')
            (root/'client-ended').touch()
            if host.wait(timeout=15)!=0 or server.requests!=3 or not (root/'result-verified').is_file():
                raise RuntimeError('Incorrect execution count or missing verified result')
            print('PASS Swift client, Windows services on macOS, one task, three model turns, answer and denied write, verified result, revoked')
        finally:
            os.close(source)
            for process in processes:
                if process.poll() is None:
                    process.terminate()
                    try: process.wait(timeout=4)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
            server.shutdown()

if __name__=='__main__':
    main()
