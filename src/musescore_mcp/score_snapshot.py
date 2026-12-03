"""Score Snapshot 0.1 contract. Keep identical in both MCP distributions.

This is a musical read model, not an archival format or an edit transaction.
IDs are local to one snapshot; the digest identifies content, not live state.
"""

import hashlib
import json
from fractions import Fraction
from typing import Annotated, Any, Literal, Self
from uuid import uuid4

from pydantic import BaseModel, ConfigDict, Field, model_validator

MAX_BYTES = 20 * 1024 * 1024
Integer = Annotated[int, Field(strict=True, ge=-(2**53 - 1), le=2**53 - 1)]
Identifier = Annotated[str, Field(min_length=1, max_length=256)]
Status = Literal["complete", "partial", "unsupported", "unknown"]


class Model(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)


class Rational(Model):
    numerator: Integer
    denominator: Annotated[Integer, Field(gt=0)]

    def value(self) -> Fraction:
        return Fraction(self.numerator, self.denominator)


def rat(value: Any) -> dict[str, int]:
    value = Fraction(value)
    return {"numerator": value.numerator, "denominator": value.denominator}


class Source(Model):
    application: str
    exporter_version: str
    document_id: str | None
    revision: str


class Coverage(Model):
    structure: Status
    voices: Status
    timing: Status
    pitches: Status
    spelling: Status
    ties: Status
    lyrics: Status
    lyric_spans: Status
    tuplets: Status
    meter: Status
    keys: Status
    clefs: Status
    transposition: Status
    grace_notes: Status
    cross_staff: Status
    percussion: Status
    microtones: Status
    spanners: Status
    layout: Status
    playback: Status


class Part(Model):
    id: Identifier
    name: str
    instrument: str | None


class Staff(Model):
    id: Identifier
    part_id: Identifier
    source_index: Annotated[int, Field(ge=0)] | None


class Measure(Model):
    id: Identifier
    staff_id: Identifier
    ordinal: Annotated[int, Field(ge=1)]
    label: str | None
    onset: Rational
    duration: Rational
    meter: str | None


class Tuplet(Model):
    actual: Annotated[int, Field(gt=0, le=1024)]
    normal: Annotated[int, Field(gt=0, le=1024)]


class Tone(Model):
    id: Identifier
    step: Literal["C", "D", "E", "F", "G", "A", "B"]
    alter: Annotated[int, Field(ge=-3, le=3)]
    octave: Annotated[int, Field(ge=-2, le=10)]
    tie_back: bool
    tie_forward: bool


class Lyric(Model):
    verse: Annotated[int, Field(ge=1)]
    text: str
    syllabic: Literal["single", "begin", "middle", "end"] | None
    span: Rational | None


class Event(Model):
    id: Identifier
    staff_id: Identifier
    measure_id: Identifier
    voice: Identifier
    onset: Rational
    duration: Rational
    notated_duration: Rational
    tuplets: Annotated[list[Tuplet], Field(max_length=16)]
    tones: Annotated[list[Tone], Field(max_length=256)]
    lyrics: Annotated[list[Lyric], Field(max_length=100)]


class Context(Model):
    staff_id: Identifier
    onset: Rational
    kind: Literal["key", "clef", "transposition"]
    # key: fifths; clef: sign/line/octave; transposition: diatonic/chromatic.
    value: dict[str, str | Integer]


class Snapshot(Model):
    format: Literal["score-snapshot"]
    version: Literal["0.1"]
    snapshot_id: Identifier
    source: Source
    pitch_basis: Literal["written", "sounding"]
    coverage: Coverage
    warnings: Annotated[list[str], Field(max_length=100)]
    parts: Annotated[list[Part], Field(min_length=1, max_length=1024)]
    staves: Annotated[list[Staff], Field(min_length=1, max_length=1024)]
    measures: Annotated[list[Measure], Field(max_length=100000)]
    events: Annotated[list[Event], Field(max_length=100000)]
    contexts: Annotated[list[Context], Field(max_length=100000)]

    @model_validator(mode="after")
    def check_relations(self) -> Self:
        ids: set[str] = set()
        items: list[Any] = [*self.parts, *self.staves, *self.measures, *self.events]
        for item in items:
            if item.id in ids:
                raise ValueError("Duplicate snapshot ID")
            ids.add(item.id)
        parts = {p.id for p in self.parts}
        staves = {s.id for s in self.staves}
        measures = {m.id: m for m in self.measures}
        frames_by_staff: dict[str, list[Measure]] = {}
        for staff in self.staves:
            if staff.part_id not in parts:
                raise ValueError("Unknown part reference")
        for measure in self.measures:
            if measure.staff_id not in staves or measure.onset.value() < 0:
                raise ValueError("Invalid measure position or staff")
            if measure.duration.value() <= 0:
                raise ValueError("Measure duration must be positive")
            frames_by_staff.setdefault(measure.staff_id, []).append(measure)
        for frames in frames_by_staff.values():
            ordered = sorted(frames, key=lambda m: m.onset.value())
            if len({m.ordinal for m in ordered}) != len(ordered):
                raise ValueError("Duplicate measure ordinal")
            for left, right in zip(ordered, ordered[1:]):
                if left.onset.value() + left.duration.value() > right.onset.value():
                    raise ValueError("Overlapping measures")
        lanes: dict[tuple[str, str], list[Event]] = {}
        for event in self.events:
            frame = measures.get(event.measure_id)
            if frame is None or event.staff_id != frame.staff_id:
                raise ValueError("Invalid event measure/staff reference")
            if (
                not frame.onset.value()
                <= event.onset.value()
                < (frame.onset.value() + frame.duration.value())
            ):
                raise ValueError("Event onset outside measure")
            if event.duration.value() <= 0 or event.notated_duration.value() <= 0:
                raise ValueError("Grace/zero-duration events are not supported in 0.1")
            if event.onset.value() + event.duration.value() > (
                frame.onset.value() + frame.duration.value()
            ):
                raise ValueError("Event duration extends beyond its measure")
            actual = event.notated_duration.value()
            for tuplet in event.tuplets:
                actual *= Fraction(tuplet.normal, tuplet.actual)
            if actual != event.duration.value():
                raise ValueError("Notated duration and tuplets disagree with duration")
            lanes.setdefault((event.staff_id, event.voice), []).append(event)
            for tone in event.tones:
                if tone.id in ids:
                    raise ValueError("Duplicate tone ID")
                ids.add(tone.id)
            for lyric in event.lyrics:
                if lyric.span is not None and lyric.span.value() < 0:
                    raise ValueError("Negative lyric span")
        for events in lanes.values():
            ordered_events = sorted(events, key=lambda e: e.onset.value())
            for first, second in zip(ordered_events, ordered_events[1:]):
                if first.onset.value() + first.duration.value() > second.onset.value():
                    raise ValueError("Overlapping events in one voice")
        for context in self.contexts:
            if context.staff_id not in staves or context.onset.value() < 0:
                raise ValueError("Invalid context reference or onset")
            keys = set(context.value)
            expected = {
                "key": {"fifths"},
                "clef": {"sign", "line", "octave"},
                "transposition": {"diatonic", "chromatic"},
            }[context.kind]
            if keys != expected:
                raise ValueError("Invalid context fields")
            for key, value in context.value.items():
                if key == "sign":
                    if value not in {"G", "F", "C"}:
                        raise ValueError("Unsupported clef")
                elif type(value) is not int:
                    raise ValueError("Context value must be an integer")
        return self


def digest(value: dict[str, Any]) -> str:
    value = {**value, "source": {**value["source"], "revision": ""}, "snapshot_id": ""}
    encoded = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return "sha256:" + hashlib.sha256(encoded.encode()).hexdigest()


def seal(value: dict[str, Any]) -> Snapshot:
    value = {**value, "snapshot_id": "snap-" + uuid4().hex}
    snapshot = Snapshot.model_validate(value)
    snapshot.source.revision = digest(snapshot.model_dump())
    return snapshot


def load_snapshot(data: bytes) -> Snapshot:
    if len(data) > MAX_BYTES:
        raise ValueError("Snapshot exceeds 20 MiB")
    snapshot = Snapshot.model_validate_json(data)
    if digest(snapshot.model_dump()) != snapshot.source.revision:
        raise ValueError("Snapshot checksum mismatch")
    return snapshot
