"""Exercise the built device host, Swift child and native Iroh on the local machine."""
from pathlib import Path
import argparse
import subprocess
import sys
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'FloeWindows' / 'Packaging'))
from verify_app import Fixture, ThreadingHTTPServer


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('host', type=Path, help='Path to Floe.Windows.DeviceTests.dll')
    parser.add_argument('--routes', action='store_true', help='Also run the 20-round native Iroh lab')
    args = parser.parse_args()
    dll = args.host.resolve(strict=True)
    with ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as httpd:
        httpd.requests = 0
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        try:
            subprocess.run(['dotnet', dll, f'http://127.0.0.1:{httpd.server_port}/v1'],
                           cwd=ROOT, check=True, timeout=90)
            if httpd.requests != 1:
                raise RuntimeError('Unexpected provider request count after replay')
        finally:
            httpd.shutdown()
    subprocess.run([sys.executable, Path(__file__).with_name('tool_boundary.py'), dll],
                   cwd=ROOT, check=True, timeout=130)
    if args.routes:
        subprocess.run(['dotnet', dll, '--routes'], cwd=ROOT, check=True, timeout=360)


if __name__ == '__main__':
    main()
