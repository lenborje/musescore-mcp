"""Write a validated read-only score snapshot without asking MuseScore to save."""

import json
from pathlib import Path
from typing import Any

from .score_snapshot import MAX_BYTES, seal


def write_snapshot(path: str, raw: dict[str, Any]) -> dict[str, Any]:
    snapshot = seal(raw)
    data = json.dumps(snapshot.model_dump(), ensure_ascii=False, separators=(",", ":")).encode()
    if len(data) > MAX_BYTES:
        raise ValueError("Snapshot exceeds 20 MiB")
    destination = Path(path).expanduser().absolute()
    # Exclusive creation: never overwrite a score, artifact or existing symlink.
    with destination.open("xb") as handle:
        try:
            handle.write(data)
        except BaseException:
            destination.unlink(missing_ok=True)
            raise
    return {
        "path": str(destination), "snapshot_id": snapshot.snapshot_id,
        "source": snapshot.source.model_dump(), "pitch_basis": snapshot.pitch_basis,
        "coverage": snapshot.coverage.model_dump(), "warnings": snapshot.warnings,
        "event_count": len(snapshot.events), "tone_count": sum(len(e.tones) for e in snapshot.events),
        "bytes": len(data),
    }
