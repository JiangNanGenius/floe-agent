"""Download published reference tables to a private scratch directory."""

import argparse
import concurrent.futures
import subprocess
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent


def urls():
    for y in range(2024, 2051):
        yield f"T{y}c.txt", f"https://www.hko.gov.hk/tc/gts/time/calendar/text/files/T{y}c.txt"
    for y in range(2025, 2051):
        yield (
            f"easter{y}.html",
            f"https://aa.usno.navy.mil/calculated/observances/christian?year={y}",
        )
    for y in range(2025, 2029):
        yield (
            f"{y}.csv",
            f"https://data.weather.gov.hk/weatherAPI/hko_data/calendar/nongli_calendar_{y}.csv",
        )


def fetch(folder):
    folder.mkdir(exist_ok=True, parents=True)
    hashes = dict(line.split()[::-1] for line in (HERE / "inputs.sha256").read_text().splitlines())

    def validate(path):
        content = path.read_bytes()
        if path.name in hashes:
            if sha256(content).hexdigest() != hashes[path.name]:
                raise ValueError(
                    f"{path.name} changed. Review original data before updating the manifest."
                )
        elif (
            path.suffix != ".html"
            or b"<td>Easter</td>" not in content
            or b"</html>" not in content.lower()
        ):
            raise ValueError(f"Invalid USNO response for {path.name}")

    def retrieve(item):
        name, url = item
        path = folder / name
        if not path.exists():
            with TemporaryDirectory(dir=folder) as temp:
                tmp = Path(temp) / name
                subprocess.run(
                    [
                        "curl",
                        "--compressed",
                        "-fsSL",
                        "--retry",
                        "3",
                        "--connect-timeout",
                        "15",
                        "--max-time",
                        "90",
                        url,
                        "-o",
                        str(tmp),
                    ],
                    check=True,
                )
                validate(tmp)
                tmp.rename(path)
        validate(path)
        print(name, "OK")

    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        list(pool.map(retrieve, urls()))


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    cli.add_argument("sources", type=Path)
    fetch(cli.parse_args().sources)
