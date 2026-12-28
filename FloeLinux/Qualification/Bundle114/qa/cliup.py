import hashlib,sys,pathlib,os
s=pathlib.Path('/work/qa/cloud-upgrade.py').read_bytes()
assert hashlib.sha256(s).hexdigest()=="c80a32148fdba033f7463e43fc96f7b7ede9a8acb0c3f1b4b9e60fb916c520dd"
s=s.decode().split("def service(root):")[0]
assert s.count('for p in desktop, cli:')==1
s=s.replace('for p in desktop, cli:','for p in cli, old, desktop, old:')
exec(compile(s,"cli-upgrade-only.py","exec"))
assert prior[0].name=="floe-linux-cli-1.1.3-x86_64" and not (prior[0]/"Device").exists()
modes(base)
print("VERIFIED standalone CLI bridge selector execution history unchanged 113 to 114 rollback",flush=True)
