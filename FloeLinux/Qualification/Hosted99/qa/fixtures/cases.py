# Runs only under gate.py. Model child is this fixture's JSONL script, never the provider.
import hashlib
import os
from pathlib import Path
import runpy
import sys
import traceback
import unittest

driver=Path("/work/driver")
scripts=driver/"Scripts"
app=Path("/work/app")
assert language=="unit" and not os.access(driver,os.W_OK)
for name in ("Device","Desktop","Tools"):
    assert (driver/name).resolve()==app/name
for path in scripts.glob("*.py"):
    assert path.read_bytes()==(Path("/work/inputs")/path.name).read_bytes()
sys.path.insert(0,str(app/"Tools"))
ns=runpy.run_path(str(scripts/"test-conversation-modes.py"))
class Device(ns["DeviceCenter"]):
    def setUp(self):
        super().setUp()
        # Noexec temporary areas stay noexec. Only the identical frozen child is allowed.
        script=driver/"synthetic"
        assert self.worker.engine.read_bytes()==script.read_bytes()
        self.worker.engine=script

class Log(unittest.TestResult):
    def addError(self,test,err):
        print("FIRST",test._testMethodName,err[0].__name__,
              [(Path(f.filename).name,f.lineno) for f in traceback.extract_tb(err[2])],flush=True)
        super().addError(test,err)
    def addFailure(self,test,err):
        self.addError(test,err)
    def addSuccess(self,test):
        super().addSuccess(test)
        print("UNIT",test._testMethodName,"OK",flush=True)

def group(cls,n):
    result=Log()
    result.failfast=True
    suite=unittest.defaultTestLoader.loadTestsFromTestCase(cls)
    assert suite.countTestCases()==n
    suite.run(result)
    assert result.testsRun==n and result.wasSuccessful() and not result.skipped and not result.expectedFailures
group(Device,9)
group(runpy.run_path(str(scripts/"test-center-schedules.py"))["DetailReturn"],2)
for name in ("agent","tasks","store","continuation","desktop","schedule_panel","schedule_runs"):
    mod=Path(sys.modules[name].__file__).resolve()
    assert mod==app/("Desktop" if name in ("desktop","schedule_panel","schedule_runs") else "Device")/(name+".py")
print("TRACE device=9 return=2 actual_read=1 create=0 edit=0 repeat=0 synthetic_child=1",flush=True)
