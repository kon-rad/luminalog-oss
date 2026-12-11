#!/usr/bin/env python3
"""Generate 256 px persona thumbnails from public HTTPS image URLs on macOS.

Writes only to --output. It does not upload, alter persona records, or accept
credentials. After upload, set thumbnail to the chosen avatar's public URL.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
from urllib.parse import urlparse
from urllib.request import Request, urlopen


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path, default=Path('server/data/personas'))
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    jobs = []
    for file in sorted(args.input.glob('*.json')):
        persona = json.loads(file.read_text())
        images = list(dict.fromkeys(filter(None, [persona.get('avatarURL'), *(persona.get('images') or [])])))
        for index, url in enumerate(images):
            digest = hashlib.sha256(url.encode()).hexdigest()[:12]
            jobs.append((file.name, index + 1, url, args.output / f'{file.stem}-{index + 1}-{digest}.jpg'))

    def generate(job):
        name, index, url, destination = job
        if destination.exists():
            return None
        if urlparse(url).scheme != 'https':
            return f'{name}: non-HTTPS image'
        try:
            with urlopen(Request(url, headers={'User-Agent': 'ArgoPersonaThumbnails/1.0'}), timeout=30) as response:
                data = response.read(20_000_001)
            if len(data) > 20_000_000:
                raise ValueError('image exceeds 20 MB')
            with tempfile.TemporaryDirectory() as temp:
                source = Path(temp) / 'source'
                source.write_bytes(data)
                subprocess.run(['sips', '-s', 'format', 'jpeg', '-s', 'formatOptions', '80',
                                '-Z', '256', str(source), '--out', str(destination)],
                               check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            return None
        except Exception as exc:
            return f'{name} image {index}: {type(exc).__name__}'

    with ThreadPoolExecutor(max_workers=4) as pool:
        failures = [result for result in pool.map(generate, jobs) if result]
    generated = len(jobs) - len(failures)
    print(f'Generated {generated} thumbnails; {len(failures)} failures.')
    for failure in failures:
        print(failure)
    if failures:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
