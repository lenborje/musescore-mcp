"""Name selected SATB parts in a closed .mscz, numbering only duplicates."""
import collections
import datetime
import os
from pathlib import Path
import re
import shutil
import tempfile
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape
import zipfile

VOICE_NAMES = {
    "soprano": ("Sopran", "S."),
    "alto": ("Alt", "A."),
    "tenor": ("Tenor", "T."),
    "bass": ("Bas", "B."),
}


def rename_parts_xml(xml, part_ids):
    """Only change name fields in explicitly selected main-score parts."""
    wanted = set(map(str, part_ids))
    if not wanted:
        raise ValueError("Select at least one copy part with --parts")
    root = ET.fromstring(xml)
    score = root if root.tag == "Score" else root.find("Score")
    if score is None:
        raise ValueError("No main Score element")
    parts = {p.get("id"): p for p in score.findall("Part")}
    if wanted - parts.keys():
        raise ValueError("Unknown main-score part IDs: " + ", ".join(sorted(wanted - parts.keys())))
    selected = []
    for part in score.findall("Part"):
        pid = part.get("id")
        if pid not in wanted:
            continue
        instruments = part.findall("Instrument")
        if len(instruments) != 1:
            raise ValueError(f"Part {pid}: expected one instrument; resolve instrument changes first")
        voice = instruments[0].get("id")
        if voice not in VOICE_NAMES:
            raise ValueError(f"Part {pid}: unsupported SATB instrument {voice!r}")
        selected.append((pid, voice))
    totals = collections.Counter(voice for _, voice in selected)
    ordinals = collections.Counter()
    names = {}
    changes = []
    for pid, voice in selected:
        ordinals[voice] += 1
        suffix = f" {ordinals[voice]}" if totals[voice] > 1 else ""
        long, short = VOICE_NAMES[voice]
        names[pid] = (long + suffix, short + suffix)
        changes.append({"partId": pid, "longName": long + suffix, "shortName": short + suffix})
    seen = collections.Counter()

    def replace_part(match):
        block = match.group(0)
        pid = ET.fromstring(block).get("id")
        if pid not in names:
            return block
        seen[pid] += 1
        long, short = names[pid]
        for tag, value, expected_count in [("trackName", long, 2), ("longName", long, 1), ("shortName", short, 1)]:
            # Keep the rest of the archive/XML byte-for-byte, including musical data.
            pattern = rf"(<{tag}(?:\s[^>]*)?>).*?(</{tag}>)"
            block, count = re.subn(pattern, lambda m: m[1] + escape(value) + m[2], block, flags=re.S)
            if count != expected_count:
                raise ValueError(f"Part {pid}: expected {expected_count} {tag} field(s), found {count}")
        return block

    updated = re.sub(r"<Part\b[^>]*>.*?</Part>", replace_part, xml, flags=re.S)
    if any(seen[pid] != 1 for pid in wanted):
        raise ValueError("Selected part IDs must occur exactly once; excerpts need separate handling")
    ET.fromstring(updated)
    return updated, changes


def rename_archive(path, part_ids, dry_run=False):
    """Atomic archive update with a separate backup; caller must close the score."""
    path = Path(path)
    original = path.read_bytes()
    with zipfile.ZipFile(path) as archive:
        entries = [(entry, archive.read(entry)) for entry in archive.infolist()]
        comment = archive.comment
    scores = [entry.filename for entry, _ in entries if entry.filename.endswith(".mscx")]
    if len(scores) != 1:
        raise ValueError("Expected exactly one .mscx in the archive")
    score_name = scores[0]
    xml = next(data for entry, data in entries if entry.filename == score_name).decode("utf-8")
    updated, changes = rename_parts_xml(xml, part_ids)
    if dry_run or updated == xml:
        return changes, None
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    backup = path.with_name(path.name + f".names-{stamp}.bak")
    temp_path = None
    try:
        with tempfile.NamedTemporaryFile(dir=path.parent, suffix=".mscz", delete=False) as temp:
            temp_path = Path(temp.name)
        with zipfile.ZipFile(temp_path, "w") as archive:
            archive.comment = comment
            for entry, data in entries:
                archive.writestr(entry, updated.encode("utf-8") if entry.filename == score_name else data)
        with zipfile.ZipFile(temp_path) as archive:
            if archive.testzip() is not None:
                raise ValueError("Rewritten archive failed its integrity check")
        if path.read_bytes() != original:
            raise ValueError("Score changed on disk during naming; close it and retry")
        shutil.copy2(path, backup)
        shutil.copymode(path, temp_path)
        os.replace(temp_path, path)
        temp_path = None
    finally:
        if temp_path is not None:
            temp_path.unlink(missing_ok=True)
    return changes, backup


def add_arguments(parser):
    parser.add_argument("score", help="saved .mscz with the score closed in MuseScore")
    parser.add_argument("--parts", nargs="+", required=True, help="IDs of the new copy parts (from set-mixer-sound --list)")
    parser.add_argument("--dry-run", action="store_true")
    parser.set_defaults(func=run)


def run(args):
    changes, backup = rename_archive(args.score, args.parts, args.dry_run)
    for change in changes:
        print(f"part {change['partId']}: {change['longName']} ({change['shortName']})")
    if backup:
        print(f"backup: {backup}")
