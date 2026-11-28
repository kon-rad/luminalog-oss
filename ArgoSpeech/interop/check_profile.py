"""Check the v1 JSON profile fixture with only the Python standard library.

This is a Linux-readable interoperability check, not a speech engine.
"""

import json
import pathlib
import re
import sys


def correct(text: str, profile: dict, locale: str) -> str:
    if profile.get("format") != "argo-speech-context" or profile.get("version") != 1:
        raise ValueError("unsupported profile")
    if profile.get("preferences", {}).get("correctionMode") == "off":
        return text
    pairs = []
    for term in profile.get("terms", []):
        if term.get("locale") == locale and term.get("enabled") and term.get("confirmed"):
            pairs.extend((alias, term["canonical"]) for alias in term.get("aliases", []))
    for alias, replacement in sorted(pairs, key=lambda pair: -len(pair[0])):
        text = re.sub(r"(?<!\w)" + re.escape(alias) + r"(?!\w)",
                      lambda match: replacement, text, flags=re.IGNORECASE)
    return text


def main() -> None:
    fixture = pathlib.Path(__file__).resolve().parents[1] / "Tests/ArgoSpeechTests/Fixtures/profile-v1.json"
    profile = json.loads(fixture.read_text(encoding="utf-8"))
    result = correct("our go", profile, "en-US")
    if result != "Argo":
        raise SystemExit(f"profile interoperability failed: {result!r}")
    print("profile-v1.json: our go -> Argo")


if __name__ == "__main__":
    main()
