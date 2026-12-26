"""Answer location questions directly from timestamped visual observations."""
from __future__ import annotations

import re
from datetime import datetime, timezone
from typing import Iterable

_TRACK = re.compile(r"(?:\btrack(?: id)?\s*#?|#)\s*(\d+)\b", re.I)
_PREFIX = re.compile(
    r"^(?:please )?(?:(?:where|when) (?:is|s|was|are|were)"
    r"|(?:where|when) (?:did|do|have) (?:i|we|you) (?:last )?(?:see|seen|leave|put|place|find)"
    r"|(?:what is the )?(?:last known |current )?location of|(?:can you )?(?:locate|find|show me)) "
)
_ALIASES = {"mug": "cup", "cup": "mug", "phone": "cell phone", "sofa": "couch",
            "plant": "potted plant", "television": "tv", "table": "dining table"}


def _target(question: str) -> tuple[str, str | None, str | None] | None:
    """Recognize object lookups. Leave other when/where questions to the main assistant."""
    q = question.casefold()
    track = _TRACK.search(q)
    text = " ".join(re.findall(r"\w+", _TRACK.sub(" ", q)))
    if text.startswith("when ") and not re.search(r"\b(see|seen|visible)\b", text):
        return None
    match = _PREFIX.match(text)
    if not match:
        return None
    subject = text[match.end():]
    subject = re.sub(r"^(?:my|the|a|an|our|your) ", "", subject)
    subject = re.sub(r" (?:now|right now|currently|last seen|last visible|seen last|visible|seen|please)$", "", subject)
    sides = re.findall(r"\b(?:left|center|right)\b", subject)
    if len(sides) > 1:
        return None
    subject = re.sub(r"\b(?:on the )?(?:left|center|right)(?: side)?\b", "", subject).strip()
    if not subject or len(subject.split()) > 4:
        return None
    return subject, track[1] if track else None, sides[0] if sides else None


def get_spatial_label(bbox: list[float]) -> str:
    """Grid region from a normalized top-left XYXY box."""
    x = (bbox[0] + bbox[2]) / 2
    y = (bbox[1] + bbox[3]) / 2
    horizontal = "left" if x < 0.33 else "right" if x > 0.66 else ""
    vertical = "top" if y < 0.33 else "bottom" if y > 0.66 else ""
    return f"{vertical} {horizontal}".strip() or "center"


def _describe(row: dict) -> str:
    if row["timebase"] == "episode":
        when = f"in frame {row['frame_id']}"
        if row["timestamp"] is not None:
            when += f" at {row['timestamp']:g} s"
    else:
        stamp = datetime.fromtimestamp(row["timestamp"], timezone.utc)
        when = "at " + stamp.isoformat(timespec="milliseconds").replace("+00:00", "Z")
    track = f" (track {row['track_id']})" if row.get("track_id") is not None else ""
    region = row["location"]
    if region:
        where = f"on the {region} side of the frame" if region in ("left", "right") else f"in the {region} of the frame"
    else:
        where = "at pixel box [" + ", ".join(f"{v:g}" for v in row["bbox"]) + "]"
    nearby = " near the " + ", ".join(row["near"]) if row.get("near") else ""
    return (f"The last {row['label']} sighting{track} was {when}, {where}{nearby}. "
            "Its current location is unknown.")


def answer_location(question: str, sightings: Iterable[dict], *, known_only: bool = False) -> dict | None:
    """Select a measured class observation. A label does not prove physical identity."""
    target = _target(question)
    if target is None:
        return None
    label, track, side = target
    singular = label.removesuffix("s")
    alias = _ALIASES.get(singular)
    labels = (label, singular, alias)
    matches = [row for row in sightings if row["label"].casefold() in labels]
    if known_only and not matches:
        return None
    # Prefer the actual detector label over a synonym and always report that label.
    if matches:
        selected = min(labels.index(row["label"].casefold()) for row in matches)
        matches = [row for row in matches if row["label"].casefold() == labels[selected]
                   and (track is None or str(row.get("track_id")) == track)]
    if matches:
        order = "frame_id" if matches[0]["timebase"] == "episode" else "timestamp"
        newest = max(row[order] for row in matches)
        matches = [row for row in matches if row[order] == newest
                   and (not side or side in (row["location"] or "").split())]

    memory = {"status": "unknown", "last_visible": None, "current_location": None}
    if not matches:
        answer = "I have no matching visual observation. The current location is unknown."
    elif len(matches) > 1:
        matches.sort(key=lambda row: row["bbox"][0])
        memory.update(status="ambiguous", candidates=matches[:4])
        options = [f"{row['label']} (track {row['track_id']})"
                   if row.get("track_id") is not None else f"{row['label']} ({row['location']})"
                   for row in matches[:4]]
        answer = (f"Which object do you mean? I found {', '.join(options)}. "
                  "The current location is unknown.")
    else:
        memory.update(status="last_seen", last_visible=matches[0])
        answer = _describe(matches[0])
    return {"answer": answer, "memory": memory}
