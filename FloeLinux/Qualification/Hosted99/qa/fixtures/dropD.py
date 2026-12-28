import ctypes as c,os,sys,resource,struct
root,phase,digest=sys.argv[1:]
L=c.CDLL(None,use_errno=True)
def ok(r):
 if r!=0:raise OSError(c.get_errno())
for i in range(41):ok(L.prctl(24,i,0,0,0))
os.chroot(root);os.chdir("/");os.setgroups([]);os.setresgid(61921,61921,61921);os.setresuid(61921,61921,61921)
ok(L.prctl(38,1,0,0,0));resource.setrlimit(resource.RLIMIT_CORE,(0,0));os.umask(0o077);os.closerange(3,1048576)
class I(c.Structure):
 _fields_=[("op",c.c_ushort),("a",c.c_ubyte),("b",c.c_ubyte),("v",c.c_uint)]
class P(c.Structure):
 _fields_=[("n",c.c_ushort),("p",c.POINTER(I))]
deny=I(6,0,0,0x50001);allow=I(6,0,0,0x7fff0000)
ins=[I(32,0,0,4),I(21,1,0,0xc000003e),I(6,0,0,0x80000000),I(32,0,0,0),I(53,0,1,0x40000000),deny]
for num in [425,426,427,101,310,311,438,321,323,298]+[42,50,43,288,44]+([49] if phase=='probe' else []):
 ins += [I(21,0,1,num),deny]
ins += [I(21,2,0,41),I(21,1,0,53),allow,I(32,0,0,16),I(21,1,0,1),deny,allow]
arr=(I*len(ins))(*ins);ok(L.prctl(22,2,c.byref(P(len(ins),arr)),0,0))
assert all(int(x.split(':')[1].strip(),16)==0 for x in open('/proc/self/status') if x.startswith('Cap'))
assert not os.access('/work/inputs',os.W_OK) and not os.access('/',os.W_OK) and not os.access('/work/app',os.W_OK)
assert [i.split(':')[0].strip() for i in open('/proc/net/dev').readlines()[2:]]==['lo']
assert not open('/proc/net/route').readlines()[1:]
assert os.getuid()==os.getgid()==61921 and L.prctl(39,0,0,0,0)==1
print('GATE',phase,'uid=61921 caps=0 nnp=1 readonly=1 netns=lo-only routes=0 seccomp=UNIX',flush=True)
env=dict(FLOE_OFFLINE_DESKTOP_QA='1',PATH='/usr/bin:/bin',LANG='C.UTF-8',LC_ALL='C.UTF-8',HOME='/tmp',TMPDIR='/tmp',SWIFT_BACKTRACE='enable=no')
assert phase in ('probe','unit')
assert not os.listdir('/opt/swift') and not os.listdir('/work/build')
assert not os.access('/work/before',os.W_OK)
for i in (0,1,2):assert not os.readlink('/proc/self/fd/'+str(i)).startswith("socket:")
if phase=="probe":
 os.execve('/usr/bin/python3',['/usr/bin/python3','-IB','/work/control/probe.py'],env)
os.execve('/bin/bash',['bash','--noprofile','--norc','/work/control/unit.sh'],env)
