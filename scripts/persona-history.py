"""Download up to five attributed Commons photo candidates per historical person."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import time
from urllib.parse import urlencode, urlsplit
from urllib.request import Request, urlopen
from urllib.error import HTTPError

from PIL import Image, ImageOps, UnidentifiedImageError

CATALOG = Path(__file__).resolve().parents[1] / "server/src/personas/master.json"


def fetch(url):
    for attempt in range(4):
        time.sleep(1)
        try:
            request = Request(url, headers={"User-Agent": "ArgoPersona/1.0 (https://github.com/kon-rad/luminalog-oss)"})
            with urlopen(request, timeout=35) as response:
                data = response.read(16_000_001)
                if len(data) > 16_000_000:
                    raise ValueError("oversize response")
                return data
        except HTTPError as exc:
            if exc.code not in (429, 502, 503, 504) or attempt == 3:
                raise
            time.sleep(max(2 ** (attempt + 2), int(exc.headers.get("Retry-After", "0"))))


def query(site, **params):
    args = urlencode(dict(action="query", format="json", formatversion=2, **params))
    result = json.loads(fetch(f"https://{site}/w/api.php?{args}"))
    if "error" in result:
        raise ValueError(result["error"]["code"])
    return result.get("query", {}).get("pages", [])


def resolve(person):
    page, = query("en.wikipedia.org", titles=person["name"], redirects=1, prop="pageprops")
    props = page.get("pageprops", {})
    if "disambiguation" in props or "wikibase_item" not in props:
        return None, "unresolved name"
    qid = props["wikibase_item"]
    claims = json.loads(fetch(f"https://www.wikidata.org/wiki/Special:EntityData/{qid}.json"))["entities"][qid]["claims"]

    def values(prop):
        for claim in claims.get(prop, []):
            snak = claim["mainsnak"]
            if claim["rank"] != "deprecated" and "datavalue" in snak:
                yield snak["datavalue"]["value"]

    if not any(v["id"] == "Q5" for v in values("P31")):
        return qid, "unconfirmed human"
    deaths = [v["time"] for v in values("P570")]
    if not deaths and person["kind"] != "historical":
        return qid, "no recorded death"
    if deaths and all(t.startswith("-") or int(t[1:].split("-")[0]) < 1839 for t in deaths):
        return qid, "predates routine portrait photography"
    return qid, None


def candidates(qid):
    for offset in (0, 50, 100):
        pages = query("commons.wikimedia.org", generator="search", gsrnamespace=6,
                      gsrsearch=f"haswbstatement:P180={qid} filetype:bitmap",
                      gsrlimit=50, gsroffset=offset, prop="imageinfo",
                      iiprop="url|extmetadata|sha1|mime", iiurlwidth=960)
        for page in pages:
            if not page.get("imageinfo"):
                continue
            info = page["imageinfo"][0]
            if info["mime"] not in ("image/jpeg", "image/png", "image/tiff"):
                continue
            meta = {k: v["value"] for k, v in info["extmetadata"].items()}
            desc = " ".join([page["title"], meta.get("ImageDescription", ""), meta.get("Categories", "")])
            if re.search(r"(?i)paintings?|engraving|sculpture|drawing|lithograph|statue|illustration|caricature|bust of|gravestone|photomontage", desc):
                continue
            if not re.search(r"(?i)\b(photo(s|graphs?|graphy)?|portrait photographs|daguerreotypes?|negatives?|fotograf\w*)\b", desc):
                continue
            license_name = meta.get("LicenseShortName", "")
            if not re.fullmatch(r"(?i)public domain|CC0(?: 1.0)?|CC BY(?:-SA)? [1-4]\.\d", license_name):
                continue
            if not meta.get("Artist") and license_name.upper().startswith("CC BY"):
                continue
            yield dict(title=page["title"], source=info["descriptionurl"], original=info["url"],
                       download=info.get("thumburl", info["url"]), sha1=info["sha1"],
                       license=license_name, terms=meta.get("LicenseUrl"), artist=meta.get("Artist"),
                       credit=meta.get("Credit"), attribution=meta.get("Attribution"))
        if len(pages) < 50:
            break


def collect(person, folder):
    folder.mkdir(parents=True, exist_ok=True)
    report = folder / "sources.json"
    data = json.loads(report.read_text()) if report.exists() else dict(id=person["id"], name=person["name"], photos=[])
    photos = data["photos"]
    photos[:] = [p for p in photos if all((folder / p[k]).is_file() for k in ("file", "thumb"))]

    def save(status):
        data.update(status=status, missing=5-len(photos))
        tmp = report.with_suffix(".tmp")
        tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False))
        tmp.replace(report)

    if len(photos) == 5:
        return
    try:
        qid, reason = resolve(person)
        if photos and data["qid"] != qid:
            raise ValueError("identity changed")
        data["qid"] = qid
        if reason:
            return save(reason)
        for item in candidates(qid):
            if any(p["sha1"] == item["sha1"] for p in photos):
                continue
            url = urlsplit(item["download"])
            if url.scheme != "https" or url.hostname != "upload.wikimedia.org":
                continue
            try:
                with Image.open(io.BytesIO(fetch(item["download"]))) as raw:
                    if min(raw.size) < 256 or raw.width * raw.height > 40_000_000:
                        continue
                    image = ImageOps.exif_transpose(raw).convert("RGB")
            except HTTPError as exc:
                if exc.code in (404, 410):
                    continue
                raise
            except (ValueError, UnidentifiedImageError):
                continue
            digest = hashlib.sha256(image.tobytes()).hexdigest()
            if any(p["pixels"] == digest for p in photos):
                continue
            item.update(file=digest+".jpg", thumb=digest+"-thumb.jpg", pixels=digest)
            image.save(folder / item["file"], quality=94)
            ImageOps.fit(image, (256, 256)).save(folder / item["thumb"], quality=90)
            photos.append(item)
            save("review required")
            if len(photos) == 5:
                return
        save("shortfall, review required")
    except Exception as exc:
        save(f"retry: {type(exc).__name__} {exc}")
        raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--id")
    args = parser.parse_args()
    people = [p for p in json.loads(CATALOG.read_text()) if not p["isFictional"]
              and p["kind"] in ("historical", "public_figure") and (not args.id or p["id"] == args.id)]
    if not people:
        parser.error("no matching historical or public figure")
    errors = 0
    for person in people:
        try:
            collect(person, args.output / person["id"])
        except HTTPError as exc:
            if exc.code in (403, 429):
                raise
            errors += 1
        except (OSError, ValueError, KeyError) as exc:
            print(person["id"], type(exc).__name__)
            errors += 1
    if errors:
        raise SystemExit(f"{errors} incomplete requests, see sources.json")
