"""Prepare immutable local prompt packs and independent render-queue jobs."""
import datetime as dt
import hashlib
import json
import re
import shutil
import sys
from pathlib import Path

SCENES = [
    "Close head and shoulders, eyes to camera, soft window light, plain warm background",
    "Candid at an outdoor produce market, choosing citrus in the morning sun",
    "Seated by a rainy library window with an open book, three-quarter view",
    "Walking along a windswept coastal path at sunset, waist up",
    "Preparing tea at a wooden kitchen counter in warm lamplight",
    "Tending potted herbs in a leafy courtyard at midday, relaxed smile",
]


def pack(p):
    name = p["name"]
    seed = int(hashlib.sha256(p["id"].encode()).hexdigest()[:8], 16)
    bio = p["description"].strip()
    brief = p.get("imagePrompt") or p["tagline"] + ". " + bio[:220]
    brief = re.sub(r"(?i)stylised painterly illustration,|bold graphic shapes.*|no photorealism.*", "", brief)
    identity = f"One fictional adult, {name}, {p['gender']}. {brief}"
    style = ("Realistic editorial photograph, natural skin texture, fully clothed, face clearly "
             "visible near center, era-appropriate clothing, no writing, logos or collage.")
    prompts = [f"{SCENES[0]}. {identity}. {style}"]
    for scene in SCENES[1:]:
        prompts.append(f"Photograph the same person from image 1 in a new setting. Preserve eyes, "
                       f"nose, jaw, skin tone, age, hairline and build. Change pose and background. "
                       f"{scene}. {style}")
    system = (p["systemPrompt"].strip() + "\n\nI am a fictional character. I draw on my own "
              f"background when relevant to {p['tagline']}. I keep my story distinct from the "
              "user's experiences. I only recall user details present in the supplied context. "
              "I respond to what they just said, with at most one follow-up question.")
    return dict(id=p["id"], name=name, seed=seed, systemPrompt=system, images=prompts)


def prepare(root):
    scripts = Path(__file__).resolve().parent
    catalog = scripts.parent / "server/src/personas/master.json"
    people = json.loads(catalog.read_text())
    if len({p["id"] for p in people}) != len(people):
        raise ValueError("duplicate ID")
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    worker = root / "render.py"
    shutil.copyfile(scripts / "persona-render.py", worker)
    comfy = Path.home() / "ComfyUI"
    python = comfy / ".venv/bin/python"
    qwen = Path(shutil.which("qwen-gen")).absolute()
    start = comfy / "start.sh"
    jobs = []
    first = dt.datetime.now().astimezone()
    for p in people:
        if not p["isFictional"]:
            continue
        key = p["id"]
        if not re.fullmatch(r"[\w-]+", key):
            raise ValueError(key)
        source = root / (key + ".json")
        source.write_text(json.dumps(pack(p), ensure_ascii=False, indent=2))
        jobs.append(dict(title=f"Persona studio {key}", owner="oren",
                         handoff=f"persona-studio/{key} Review all six faces and thumbnails before use.",
                         after=(first + dt.timedelta(minutes=10 * len(jobs))).isoformat(),
                         memory_gb=24, disk_gb=4, idle_minutes=5, timeout_minutes=90,
                         inputs=list(map(str, [worker, source, qwen, start])),
                         output=key + ".zip",
                         argv=list(map(str, [python, worker, source, qwen, start, "{output}"]))))
    (root / "queue.json").write_text(json.dumps(jobs, indent=2))
    print(len(jobs), "jobs,", 6 * len(jobs), "photos and as many thumbnails")


if __name__ == "__main__":
    prepare(Path(sys.argv[1]).resolve())
