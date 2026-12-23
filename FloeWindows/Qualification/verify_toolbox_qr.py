# SPDX-License-Identifier: MPL-2.0
"""Optional independent offline check of the application's PNG outputs."""
from pathlib import Path
import sys
import cv2

cv2.setNumThreads(1)
detector = cv2.QRCodeDetector()
root = Path(sys.argv[1])
limits = [[17,32,53,78,106,134,154,192,230,271], [14,26,42,62,84,106,122,152,180,213],
          [11,20,32,46,60,74,86,108,130,151], [7,14,24,34,44,58,64,84,98,119]]
failed = []
for level, sizes in zip("LMQH", limits):
    for v, capacity in enumerate([0]+sizes):
        expected = ("Floe-" + level + "-").ljust(capacity, chr(ord("a")+v)) if v else "中文 + 100%\n测试"
        file = root / (level + (str(v) if v else "") + ".png")
        image = cv2.imread(str(file))
        assert image is not None
        if v:
            assert image.shape[:2] == ((25+4*v)*8,)*2
        result, corners, _ = detector.detectAndDecode(image)
        if corners is None:
            # A separate check of decoding, without claiming automatic detection.
            import numpy as np
            a, b = 32, image.shape[0] - 33
            points = np.array([[[a,a],[b,a],[b,b],[a,b]]], dtype=np.float32)
            result, _ = detector.decode(image, points)
            print("BOUNDS", file.stem)
        if result != expected:
            failed.append(file.stem)
        else:
            print("PASS", file.stem)
assert not failed, failed
