"""Prepare immutable local prompt packs and independent render-queue jobs."""
import datetime as dt
import hashlib
import json
import re
import shutil
import sys
from pathlib import Path

import random

EXPRESSIONS = [
    "laugh breaking out, eyes crinkling", "one brow cocked in amused disbelief",
    "intent concentration, brow gently furrowed", "a wry half grin on one side",
    "caught by surprise, eyes wide and lips slightly parted", "quiet relief on an exhale",
    "thoughtful pause, eyes lowered, mouth relaxed", "playful challenge, chin tipped up",
    "a broad toothy smile after good news", "curious squint, head slightly tilted",
    "resolute, jaw set and eyes steady", "mid-sentence, animated eyes",
    "soft affectionate recognition", "a barely contained chuckle, lips pressed together",
]
POSES = [
    "turning back over the left shoulder", "leaning forward with forearms on a table",
    "in three-quarter view looking toward someone on the right", "looking up from a notebook",
    "standing sideways, turning the face toward the lens", "resting a cheek against one hand",
    "leaning against a doorway, shoulders at an angle", "mid-stride glancing across the frame",
    "listening with head tipped toward the speaker", "seated backwards on a chair",
    "looking past the lens while adjusting a jacket collar", "leaning back with one arm draped over a chair",
]
SCENES = [
    "inside a tram at blue hour", "in a ceramics workshop with clay on the benches",
    "beside a rain-streaked cafe window", "on a shaded rooftop among potted herbs",
    "at a used book stall in winter", "backstage among coiled cables",
    "on a jetty with wind lifting the hair", "in a sunlit kitchen before breakfast",
    "on outdoor steps under autumn leaves", "beside a bicycle on a cobbled lane",
    "under a striped market awning", "in a quiet gallery with pools of light",
    "in a neighborhood courtyard at dusk", "at a workbench with scattered tools",
]
LIGHT = ["soft side light", "sunlight bouncing off a wall", "warm reflected lamp light",
         "cool sky fill", "a narrow rim of light along the hair", "diffuse light from above"]


def pack(p):
    seed = int(hashlib.sha256(("portrait-v2/" + p["id"]).encode()).hexdigest()[:8], 16)
    rng = random.Random(seed)
    brief = p.get("imagePrompt") or p["description"][:210]
    # Keep identity details while removing repeated camera and facial directions.
    brief = re.split(r"(?i)square editorial photograph|natural window light|natural lighting|tinder profile", brief)[0]
    brief = re.sub(r"(?i)stylised painterly illustration,|bold graphic shapes.*|no photorealism.*|warm editorial portrait of|thoughtful smile|strong confident posture|confident romantic expression", "", brief)
    identity = f"Fictional adult {p['name']}. {brief.strip(' ,.')}"
    style = "Candid editorial photograph, natural skin texture, fully clothed. Square crop, entire face clear at thumbnail size. No lettering."
    prompts = []
    for i, (expression, pose, scene, light) in enumerate(zip(
            *(rng.sample(pool, 6) for pool in (EXPRESSIONS, POSES, SCENES, LIGHT)))):
        if i == 0:
            subject = identity + ". Close portrait in their own surroundings"
        else:
            subject = ("Same person as the reference, preserve facial structure, age, hair and complexion. "
                       "Change expression, posture and camera position. " + scene.capitalize())
        prompts.append(f"{expression.capitalize()}, {pose}. {subject}. {light.capitalize()}. {style}")
    system = (p["systemPrompt"].strip() + "\n\nI am a fictional character. I draw on my own "
              f"background when relevant to {p['tagline']}. I keep my story distinct from the "
              "user's experiences. I only recall user details present in the supplied context. "
              "I respond to what they just said, with at most one follow-up question.")
    return dict(id=p["id"], name=p["name"], seed=seed, systemPrompt=system, images=prompts)


def prepare(root, overrides=None):
    scripts = Path(__file__).resolve().parent
    catalog = scripts.parent / "server/src/personas/master.json"
    people = json.loads(catalog.read_text())
    edits = json.loads(overrides.read_text()) if overrides else {}
    if set(edits) - {p["id"] for p in people if p["isFictional"]}:
        raise ValueError("unknown or non-fictional override")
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
        data = pack(p)
        if key in edits:
            images = edits[key]
            if not isinstance(images, list) or len(images) != 6 or not all(
                    isinstance(v, str) and 40 <= len(v.strip()) <= 2000 for v in images):
                raise ValueError("invalid image prompts for " + key)
            data["images"] = images
        source.write_text(json.dumps(data, ensure_ascii=False, indent=2))
        jobs.append(dict(title=f"Persona studio {key}", owner="oren",
                         handoff=f"persona-studio/{key} Review all six faces and thumbnails before use.",
                         after=(first + dt.timedelta(minutes=10 * len(jobs))).isoformat(),
                         memory_gb=24, disk_gb=4, timeout_minutes=90,
                         inputs=list(map(str, [worker, source, qwen, start])),
                         output=key + ".zip",
                         argv=list(map(str, [python, worker, source, qwen, start, "{output}"]))))
    (root / "queue.json").write_text(json.dumps(jobs, indent=2))
    print(len(jobs), "jobs,", 6 * len(jobs), "photos and as many thumbnails")


if __name__ == "__main__":
    prepare(Path(sys.argv[1]).resolve(), Path(sys.argv[2]) if len(sys.argv) > 2 else None)
