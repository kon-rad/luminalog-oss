"""One foreground render-queue worker. Run only through the queue."""
import json
import subprocess
import sys
import time
import urllib.request
import zipfile
from pathlib import Path

from PIL import Image, ImageOps


def ready():
    try:
        with urllib.request.urlopen("http://127.0.0.1:8188/system_stats", timeout=3) as r:
            return "system" in json.load(r)
    except OSError:
        return False


def render(source, qwen, start, output):
    pack = json.loads(source.read_text())
    server = None
    try:
        if not ready():
            server = subprocess.Popen([start])
            for _ in range(120):
                if ready():
                    break
                if server.poll() is not None:
                    raise RuntimeError("ComfyUI stopped")
                time.sleep(2)
            else:
                raise TimeoutError("ComfyUI startup")
        main = output.with_suffix(".jpg")
        with zipfile.ZipFile(output.with_suffix(".partial"), "w") as archive:
            archive.write(source, "prompts.json")
            for i, prompt in enumerate(pack["images"]):
                label = f"gallery-{i}" if i else "main"
                cmd = [sys.executable, qwen, prompt, "--turbo", "-W", "768", "-H", "768",
                       "--seed", str((pack["seed"] + i) % 2**32)]
                if i:
                    cmd.extend(["--ref", str(main)])
                path = subprocess.check_output(cmd, text=True, timeout=750).strip().splitlines()[-1]
                with Image.open(path) as raw:
                    image = raw.convert("RGB")
                    if min(image.size) < 512:
                        raise ValueError("undersized render")
                    for suffix, photo in [("", image), ("-thumb", ImageOps.fit(image, (256, 256)))]:
                        name = label + suffix + ".jpg"
                        dest = main if name == "main.jpg" else output.parent / name
                        photo.save(dest, quality=93)
                        archive.write(dest, name)
        output.with_suffix(".partial").replace(output)
    finally:
        if server is not None:
            server.terminate()
            server.wait(timeout=30)


if __name__ == "__main__":
    render(*map(Path, sys.argv[1:]))
