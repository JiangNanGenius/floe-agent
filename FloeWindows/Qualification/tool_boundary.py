"""Model loopback for the scoped Windows task qualification binary."""
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
import threading,subprocess,sys,json,time

class Agent(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def do_POST(self):
        req=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        messages=req['messages']
        scenario=next(x['content'] for x in messages if x['role']=='user')
        if isinstance(scenario,list): scenario=scenario[0]["text"]
        scenario=scenario.splitlines()[0]
        if any('private local follow-up' in str(m['content']) for m in messages if m['role']=='user'):
            scenario='local'
        desc={t['function']['name'] for t in req['tools']}
        if scenario!='local': assert not any(n.startswith(('exec','jobs','network.download','mcp')) for n in desc)
        assert ('workspace.readFile' in desc)==(scenario!='denied'),(scenario,desc)
        tool=next((m for m in messages if m['role']=='tool'),None)
        if scenario=='steer-stop':
            time.sleep(.6)
            return
        if scenario=='steer':
            if not any('include totals' in str(m['content']) for m in messages if m['role']=='user'):
                time.sleep(.4)
                delta={'content':'initial'}
            else:
                delta={'content':'steered'}
            reason='stop'
        elif tool is None:
            name='workspace.readFile'
            args=dict(path='.env' if scenario=='hidden' else 'note.txt')
            if scenario in ('write','withdraw','switch','stop'):
                name='workspace.createFile'
                args=dict(path=scenario+'.txt',content='safe')
            if scenario in ('question','local'):
                name='user.ask'
                args=dict(question='Answer this test')
            delta={'tool_calls':[{'index':0,'id':'synthetic','type':'function','function':dict(name=name,arguments=json.dumps(args))}]}
            reason='tool_calls'
        else:
            result=tool['content']
            assert ('sample-only-6819' in result)==(scenario=='read')
            assert 'blocked-only-8421' not in result
            if scenario=='question': assert 'Test answer' in result
            if scenario=='local': assert 'local only' in result
            delta={'content':'private local result' if scenario=='local' else 'done'}
            reason='stop'
        self.server.seen.add(scenario)
        self.send_response(200)
        self.send_header('Content-Type','text/event-stream')
        self.end_headers()
        for d,r in ((delta,None),({},reason)):
            chunk=dict(id='chatcmpl-1',object='chat.completion.chunk',created=1,model='fixture',choices=[dict(index=0,delta=d,finish_reason=r)])
            self.wfile.write(('data: '+json.dumps(chunk)+'\n\n').encode())
        self.wfile.write(b'data: [DONE]\n\n')

with ThreadingHTTPServer(('127.0.0.1',0),Agent) as server:
    server.seen=set()
    threading.Thread(target=server.serve_forever,daemon=True).start()
    subprocess.run(['dotnet',sys.argv[1],'--tools',f'http://127.0.0.1:{server.server_port}/v1'],check=True,timeout=120)
    assert len(server.seen - {'steer-stop'})==10
    server.shutdown()
