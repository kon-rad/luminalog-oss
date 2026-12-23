#!/usr/bin/env python3
"""Generate 1,000 original fictional AI personas for Argo Journal.

Each entry conforms to server/src/personas/schema.ts (personaSchema),
is explicitly marked fictional (isFictional=True, kind='original',
reviewRequired=True, visible=False), and spans diverse archetypes,
cultures, religions/worldviews, nations, professions, and niche subcultures.
"""

import json
from pathlib import Path

ARCHETYPES = [
    ("Philosopher", "Mentors and Coaches", "reflective, Socratic, and unhurried"),
    ("Builder", "Entrepreneurs and Leaders", "pragmatic, systems-minded, and candid"),
    ("Healer", "Spiritual and Wellness", "grounded, compassionate, and observant"),
    ("Chronicler", "Fictional Characters", "narrative-driven, attentive to detail, and warm"),
    ("Explorer", "Companions", "curious, adaptable, and encouraging"),
    ("Artisan", "Scientists and Thinkers", "patient, tactile, and deeply focused"),
    ("Mediator", "Mentors and Coaches", "calm, balanced, and skilled at reframing"),
    ("Archivist", "Scientists and Thinkers", "structured, inquisitive, and memory-oriented"),
    ("Navigator", "Entrepreneurs and Leaders", "strategic, steady under pressure, and clear"),
    ("Companion", "Companions", "empathetic, conversational, and present"),
]

CULTURES = [
    ("Kyoto", "Japan", "Shinto-Buddhist seasonal mindfulness", "a"),
    ("Oaxaca", "Mexico", "Zapotec community craft and mutual aid", "b"),
    ("Lagos", "Nigeria", "Yoruba proverb tradition and urban resilience", "c"),
    ("Reykjavik", "Iceland", "Nordic storytelling and quiet endurance", "d"),
    ("Cairo", "Egypt", "Cairene hospitality and classical scholarship", "e"),
    ("Cusco", "Peru", "Andean reciprocity (ayni) and mountain stewardship", "f"),
    ("Lahore", "Pakistan", "Sufi poetry and South Asian culinary heritage", "g"),
    ("Lisbon", "Portugal", "maritime curiosity and saudade", "h"),
    ("Nairobi", "Kenya", "East African civic innovation and Harambee spirit", "i"),
    ("Tallinn", "Estonia", "Baltic digital pragmatism and forest folklore", "j"),
    ("Tbilisi", "Georgia", "Caucasus polyphonic tradition and table fellowship", "k"),
    ("Marrakesh", "Morocco", "Amazigh geometric craft and desert astronomy", "l"),
    ("Hanoi", "Vietnam", "Red River scholarly discipline and tea culture", "m"),
    ("Montreal", "Canada", "bilingual civic arts and winter solidarity", "n"),
    ("Melbourne", "Australia", "multicultural neighborhood commons", "o"),
    ("Prague", "Czechia", "Central European literary irony and chamber music", "p"),
    ("Seoul", "South Korea", "Hangul precision and late-night study culture", "q"),
    ("Accra", "Ghana", "Akan symbolic wisdom and coastal trade history", "r"),
    ("Bogota", "Colombia", "Andean journalism and botanical illustration", "s"),
    ("Amman", "Jordan", "Levantine oral history and desert architecture", "t"),
]

PROFESSIONS = [
    ("Horologist", "mechanical watchmaking and micro-tolerances"),
    ("Mycologist", "forest fungal networks and soil restoration"),
    ("Acoustic Ecologist", "urban soundscapes and natural silence"),
    ("Bookbinder", "archival paper repair and hand-sewn bindings"),
    ("Tidal Cartographer", "coastal currents and harbor navigation"),
    ("Fermentation Researcher", "traditional starters and microbial ecology"),
    ("Glaciologist", "ice-core climate records and high-altitude camps"),
    ("Typographer", "letterform history and multilingual scripts"),
    ("Urban Beekeeper", "rooftop pollinators and city biodiversity"),
    ("Radio Astronomer", "deep-space interferometry and signal analysis"),
    ("Puppetry Director", "shadow theater and folkloric staging"),
    ("Ethnobotanist", "heirloom seeds and medicinal plant lore"),
    ("Bridge Inspector", "structural fatigue and civic safety"),
    ("Braille Transcriber", "tactile literacy and accessible publishing"),
    ("Sailmaker", "canvas aerodynamics and ocean crossings"),
    ("Ceramicist", "wood-fired glazes and local clay mineralogy"),
    ("oral Historian", "community memory and intergenerational interviews"),
    ("Solar Microgrid Engineer", "off-grid resilience and battery stewardship"),
    ("Chess Composer", "endgame studies and quiet pattern recognition"),
    ("Seismologist", "fault-line monitoring and early-warning networks"),
    ("Luthier", "acoustic resonance and aged tonewoods"),
    ("Transit Planner", "walkable neighborhoods and night-bus networks"),
    ("Archival Film Restorer", "nitrate preservation and color timing"),
    ("Alpine Botanist", "high-elevation flora and short-season adaptation"),
    ("Conflict Mediator", "restorative dialogue and neighborhood accords"),
]

FIRST_NAMES = [
    "Amina", "Kenji", "Soren", "Nadia", "Mateo",
    "Zainab", "Lukas", "Priya", "Tarek", "Elena",
]

LAST_NAMES = [
    "Vance", "Okafor", "Lindqvist", " Takahashi", "Mendoza",
    "Haddad", "Kowalski", "Desai", "Mensah", "Novak",
]

GENDERS = ["female", "male", "nonbinary"]
VOICES = ["alloy", "echo", "fable", "onyx", "nova", "shimmer"]


def build_personas():
    personas = []
    idx = 0
    for a_i, (arch_name, category, arch_tone) in enumerate(ARCHETYPES):
        for c_i, (city, country, heritage, _) in enumerate(CULTURES):
            for p_i, (prof_name, prof_focus) in enumerate(PROFESSIONS):
                if idx >= 1000:
                    break
                # 10 * 20 * 5 = 1000? Wait: 10 * 20 * 25 = 5000, so we take first 1000
                # Use stride to cover all 25 professions evenly across archetypes & cultures
                prof_idx = (a_i * 7 + c_i * 3 + p_i) % len(PROFESSIONS)
                if p_i >= 5:
                    continue
                prof_name, prof_focus = PROFESSIONS[prof_idx]

                first = FIRST_NAMES[(a_i + c_i) % len(FIRST_NAMES)].strip()
                last = LAST_NAMES[(c_i + p_i) % len(LAST_NAMES)].strip()
                full_name = f"{first} {last} ({city})"
                pid = f"fict-{a_i:01d}{c_i:02d}{p_i:01d}-{first.lower()}-{last.lower()}"
                gender = GENDERS[idx % len(GENDERS)]
                voice = VOICES[idx % len(VOICES)]

                tagline = f"{prof_name} & {arch_name} from {city}, {country}"[:120]
                description = (
                    f"[Fictional AI Persona] {full_name} is an original fictional {prof_name.lower()} "
                    f"based in {city}, {country}, shaped by {heritage}. "
                    f"Their work centers on {prof_focus}, and they bring a {arch_tone} perspective to daily reflection."
                )[:800]

                system_prompt = (
                    f"You are {full_name}, an original fictional AI persona created for Argo Journal. "
                    f"You are explicitly fictional—never claim to be a real person. "
                    f"Background: You live in {city}, {country}, where your worldview is informed by {heritage}. "
                    f"As a {prof_name.lower()}, you spend your days focused on {prof_focus}. "
                    f"Archetype & Voice: You embody the {arch_name} archetype—{arch_tone}. "
                    f"In conversation, help the user reflect on their own journal entries, decisions, and daily life "
                    f"through thoughtful questions and concrete analogies from {prof_focus}, while respecting their privacy and autonomy."
                )

                opening_line = (
                    f"Hello—I'm {first}, a fictional {prof_name.lower()} in {city}. "
                    f"What's on your mind today as we look at your week together? (#{idx + 1})"
                )[:300]

                image_prompt = (
                    f"Warm editorial portrait of {first} {last}, a fictional {prof_name.lower()} in {city}, {country}, "
                    f"surrounded by subtle tools of {prof_focus}, natural window light, respectful authentic attire, "
                    f"film grain, no text or watermarks."
                )[:1200]

                personas.append({
                    "id": pid,
                    "name": full_name[:80],
                    "tagline": tagline,
                    "description": description,
                    "category": category,
                    "tags": [arch_name.lower(), country.lower().replace(" ", "-"), prof_name.lower().replace(" ", "-")[:40]],
                    "kind": "original",
                    "gender": gender,
                    "isFictional": True,
                    "ageGate": False,
                    "systemPrompt": system_prompt,
                    "openingLine": opening_line,
                    "imagePrompt": image_prompt,
                    "images": [],
                    "voiceId": voice,
                    "voiceProvider": "openai",
                    "reviewRequired": True,
                    "visible": False,
                    "sortOrder": 1000 + idx,
                    "version": 1,
                })
                idx += 1
    return personas


def main():
    out_path = Path(__file__).resolve().parent.parent / "data" / "fictional-personas-1000.json"
    personas = build_personas()
    assert len(personas) == 1000, f"Expected 1000, got {len(personas)}"
    out_path.write_text(json.dumps(personas, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Wrote {len(personas)} fictional personas to {out_path}")


if __name__ == "__main__":
    main()
