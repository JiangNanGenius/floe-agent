import ctypes as c,os,sys,resource,struct
root,phase=sys.argv[1:]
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
loop=phase=='apply'
for num in [425,426,427,101,310,311,438,321,323,298]:
 ins += [I(21,0,1,num),deny]
ins += [I(21,2,0,41),I(21,1,0,53),allow,I(32,0,0,16)]
families=[1] + ([2,10] if loop else [])
for i,num in enumerate(families):
 ins.append(I(21,len(families)-i,0,num))
ins.extend([deny,allow])
arr=(I*len(ins))(*ins);ok(L.prctl(22,2,c.byref(P(len(ins),arr)),0,0))
assert all(int(x.split(':')[1].strip(),16)==0 for x in open('/proc/self/status') if x.startswith('Cap'))
assert all(not os.access(x,os.W_OK) for x in ['/','/work/repo','/work/qa','/work/check','/work/mirror','/work/controllers'])
assert [i.split(':')[0].strip() for i in open('/proc/net/dev').readlines()[2:]]==['lo']
assert not open('/proc/net/route').readlines()[1:]
assert os.getuid()==os.getgid()==61921 and L.prctl(39,0,0,0,0)==1
print('GATE',phase,'uid=61921 caps=0 nnp=1 readonly=1 netns=lo-only routes=0 seccomp families',families,flush=True)
env=dict(PATH='/opt/swift/usr/bin:/opt/rust/bin:/usr/bin:/bin',LANG='C.UTF-8',LC_ALL='C.UTF-8',HOME='/work/home',TMPDIR='/work/tmp',SWIFT_BACKTRACE='enable=no',FLOE_BUILD_JOBS='1',CARGO_BUILD_JOBS='1',FLOE_DISPOSABLE_QA='1')
os.execve('/bin/bash',['bash','--noprofile','--norc','/work/controllers/'+phase],env)
