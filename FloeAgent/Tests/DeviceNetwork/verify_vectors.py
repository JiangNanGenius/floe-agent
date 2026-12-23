"""Check the public v2 frames independently of the host implementation."""
import base64
import hashlib
import json
from pathlib import Path
import unittest

vectors = Path(__file__).resolve().parents[3] / "docs/vectors/device-network-v2"


class DeviceFrames(unittest.TestCase):
    def check_frames(self, name, kind, count):
        source = json.loads((vectors / (name + ".json")).read_bytes())
        self.assertEqual(len(source["cases"]), count)
        for case in source["cases"]:
            with self.subTest(case=case["name"]):
                for side in ("request", "response"):
                    wire = case["wire" + side.title()]
                    self.assertEqual(wire["version"], 1)
                    if side == "response" and "failure" in case:
                        self.assertEqual(wire, {"version": 1, "failure": case["failure"]})
                        continue
                    if side == "request":
                        self.assertEqual(wire["operation"], kind)
                    payload = base64.b64decode(wire["remotePayload"], validate=True)
                    self.assertLessEqual(len(payload), 720 * 1024)
                    message = json.loads(payload)
                    self.assertEqual(message, case[side])
                    self.assertEqual(message["version"], 2)
                    self.assertEqual(message["operation"], case["request"]["operation"])
        return {case["name"]: case for case in source["cases"]}

    def test_tasks(self):
        items = self.check_frames("tasks", "deviceTask", 12)
        for key in ("request", "response"):
            self.assertEqual(items["create"][key], items["repeat"][key])
        self.assertEqual(items["differentText"]["failure"], "conflict")
        self.assertEqual(items["recover"]["response"]["receipt"], items["create"]["response"]["receipt"])
        self.assertEqual(items["unknown"]["response"]["receipt"]["state"], "unknown")
        self.assertEqual(items["snapshot"]["response"]["nextCursor"], items["unchanged"]["request"]["after"])
        self.assertNotIn("detail", items["unchanged"]["response"])
        stop = items["stop"]["request"]
        self.assertEqual(stop["command"]["operationID"], stop["operationID"])
        output = items["output"]["response"]
        result = base64.b64decode(output["bytes"], validate=True)
        self.assertEqual(hashlib.sha256(result).hexdigest(), output["digest"])
        self.assertEqual(len(result), output["size"])
        for case in ("fileDenied", "revoked"):
            self.assertEqual(items[case]["failure"], "notShared")

    def test_network(self):
        items = self.check_frames("network", "deviceNetwork", 6)
        self.assertNotIn("endpointID", items["register"]["request"])
        self.assertEqual(items["register"]["response"]["leaseSeconds"], 60)
        for member in items["members"]["response"]["members"]:
            self.assertRegex(member["endpointID"], "^[0-9a-f]{64}$")
        for case, side, identity in (("send", "request", "to"), ("receive", "response", "from")):
            for packet in items[case][side]["packets"]:
                self.assertEqual(set(packet), {identity, "bytes"})
                self.assertRegex(packet[identity], "^[0-9a-f]{64}$")
                self.assertIn(len(base64.b64decode(packet["bytes"], validate=True)), range(1, 2049))
        self.assertEqual(items["denied"]["failure"], "notShared")


if __name__ == "__main__":
    unittest.main()
