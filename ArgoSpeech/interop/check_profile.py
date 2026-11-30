"""Check portable profile and deterministic correction fixtures using Python stdlib."""

import json
import pathlib
import re
import unicodedata

FIXTURES = pathlib.Path(__file__).resolve().parents[1] / "Tests/ArgoSpeechTests/Fixtures"
WORD = r"[^\W_]"  # Unicode letters and digits, excluding underscore.


def correct(text: str, profile: dict, locale: str) -> str:
    if profile.get("format") != "argo-speech-context" or profile.get("version") != 1:
        raise ValueError("unsupported profile")
    normalized = " ".join(unicodedata.normalize("NFC", text).split())
    if profile.get("preferences", {}).get("correctionMode") == "off":
        return normalized
    pairs = []
    active_count = 0
    for term in profile.get("terms", []):
        if term.get("locale") != locale or not term.get("enabled", True) or not term.get("confirmed"):
            continue
        if active_count == 64:
            break
        active_count += 1
        for alias in term.get("aliases", []):
            if alias and alias.casefold() != term["canonical"].casefold():
                pairs.append((alias, term))

    def folded(value: str) -> str:
        decomposed = unicodedata.normalize("NFD", value)
        return "".join(char for char in decomposed if not unicodedata.combining(char)).casefold()

    destinations = {}
    for alias, term in pairs:
        destinations.setdefault(folded(alias), set()).add(term["canonical"])
    pairs = [(alias, term) for alias, term in pairs if len(destinations[folded(alias)]) == 1]

    candidates = []
    for alias, term in pairs:
        pattern = re.compile(rf"(?<!{WORD}){re.escape(alias)}(?!{WORD})", re.IGNORECASE)
        candidates.extend((match.start(), match.end(), term) for match in pattern.finditer(normalized))
    candidates.sort(key=lambda item: (item[0], -(item[1] - item[0]), item[2]["id"]))

    selected = []
    end = 0
    for candidate in candidates:
        if candidate[0] >= end:
            selected.append(candidate)
            end = candidate[1]

    result = normalized
    for start, stop, term in reversed(selected):
        result = result[:start] + term["canonical"] + result[stop:]
    return result


def main() -> None:
    profile = json.loads((FIXTURES / "profile-v1.json").read_text(encoding="utf-8"))
    assert correct("our go", profile, "en-US") == "Argo"
    fixture = json.loads((FIXTURES / "correction-cases-v1.json").read_text(encoding="utf-8"))
    for case in fixture["cases"]:
        actual = correct(case["input"], fixture["profile"], case["locale"])
        if actual != case["expected"]:
            raise SystemExit(f"{case['name']}: expected {case['expected']!r}, got {actual!r}")
    print(f"portable profile and {len(fixture['cases'])} correction cases passed")


if __name__ == "__main__":
    main()
