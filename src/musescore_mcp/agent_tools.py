"""Small, discoverable tools for ordinary vocal-copy operations.

All edits use the existing plugin dispatcher and its native verification. No
score state or musical decisions are duplicated in this Python layer.
"""

from typing import Annotated, Any, Literal

from mcp.types import CallToolResult, ToolAnnotations
from pydantic import Field

from . import assets

Staff = Annotated[int, Field(ge=0, description="0-based staff index; re-read metadata after inserting/moving staves.")]
Voice = Annotated[int, Field(ge=0, le=3, description="0-based voice, 0–3 (GUI voices 1–4).")]
Tick = Annotated[int, Field(ge=0, description="Absolute tick, 480 ticks per quarter note. Range ends are exclusive.")]
ReplacementRule = Annotated[list[str], Field(min_length=2, max_length=2,
                                           description="Exactly two strings: search text and replacement text.")]
READ = ToolAnnotations(readOnlyHint=True, destructiveHint=False, openWorldHint=False)
EDIT = ToolAnnotations(readOnlyHint=False, destructiveHint=True, openWorldHint=False)


def register_agent_tools(mcp, send) -> None:
    async def action(name, **params):
        return await send("processSequence", {"sequence": [
            {"action": name, "params": {k: v for k, v in params.items() if v is not None}}]})

    @mcp.tool(annotations=READ)
    async def read_documentation(
        topic: Literal["overview", "cantai", "actions", "run_qml"] = "overview",
        offset: Annotated[int, Field(ge=0)] = 0,
        limit: Annotated[int, Field(ge=1, le=200)] = 100,
    ) -> dict[str, Any]:
        """Read bundled agent guidance without resource support or a MuseScore connection.

        Start with topic='cantai' for vocal-copy preparation. Follow next_offset
        until null BEFORE editing. Offsets count lines within the chosen topic.
        """
        if topic == "overview":
            text = (
                "Use get_score_metadata, get_voices and get_lyrics to inspect before editing.\n"
                "Cantai: read_documentation(topic='cantai') through all pages before editing.\n"
                "Prefer named tools. Advanced batches: get_action_schema then processSequence.\n"
                "Staff/voice indices are 0-based; ticks are 480 per quarter; range ends exclusive.\n"
                "Inserting/moving staves changes indices: re-read metadata after EVERY insertion.\n"
                "Use copy_range without voice for native copying that preserves ties/tuplets.\n"
                "Errors stop batches but do not undo earlier completed actions. Inspect before retry.\n"
                "get_score reads the entire score; ordinary action receipts are compact.\n"
                "Cantai uses ordinary tools, not run_qml. Naming/sounds use offline CLI steps.\n"
            )
        elif topic == "actions":
            text = assets.read_doc("ACTIONS.md")
        else:
            cookbook = assets.read_doc("AGENT-COOKBOOK.md")
            marker = "## Recipe: generate/update Cantai vocal staves (with optional anglification)"
            reference, recipe = cookbook.split(marker, 1)
            text = marker + recipe.split("\n## Verification status", 1)[0] if topic == "cantai" else reference
        lines = text.splitlines()
        end = offset + limit
        return {"topic": topic, "text": "\n".join(lines[offset:end]),
                "total_lines": len(lines), "next_offset": end if end < len(lines) else None}

    @mcp.tool(annotations=READ)
    async def get_score_range(staff: Staff, start_measure: Annotated[int, Field(ge=1)],
                              end_measure: Annotated[int, Field(ge=1)] | None = None) -> CallToolResult:
        """Read notes/rests and chord symbols for ONE staff, at most 16 measures per call.

        Measure numbers are 1-based; end_measure is inclusive and defaults to
        start_measure. Returned ticks and staff/voice indices stay absolute.
        numMeasures/numStaves describe whole-score totals; scope describes the slice.
        Use get_lyrics separately for underlay inspection.
        """
        return await send("getScoreRange", {k: v for k, v in {
            "staff": staff, "startMeasure": start_measure, "endMeasure": end_measure}.items() if v is not None})

    @mcp.tool(annotations=READ)
    async def get_voices(staff: Staff | None = None, per_measure: bool = False,
                         start_tick: Tick | None = None, end_tick: Tick | None = None) -> CallToolResult:
        """Count notes AND rests per voice. Omit staff for all staves; per_measure gives a census per measure.

        hasContent includes rests and does not establish whether singers are in unison.
        """
        return await action("getVoices", staff=staff, perMeasure=per_measure,
                            startTick=start_tick, endTick=end_tick)

    @mcp.tool(annotations=READ)
    async def get_lyrics(staff: Staff | None = None, start_tick: Tick | None = None,
                         end_tick: Tick | None = None) -> CallToolResult:
        """Read lyrics, verse and melisma information; omit staff to inspect all staves."""
        return await action("getLyrics", staff=staff, startTick=start_tick, endTick=end_tick)

    @mcp.tool(annotations=READ)
    async def get_mixer_info() -> CallToolResult:
        """Read instrument channels and playback flags before classifying or muting sung staves."""
        return await action("getMixerInfo")

    @mcp.tool(annotations=EDIT)
    async def insert_staff(instrument_id: str, position: Staff | None = None) -> CallToolResult:
        """Insert a single-staff instrument, e.g. soprano, alto, tenor or bass; omitted position appends.

        ALL later staff indices shift. Immediately call get_score_metadata before
        further edits. For Cantai read_documentation(topic='cantai') first.
        """
        return await action("insertStaff", instrumentId=instrument_id, position=position)

    @mcp.tool(annotations=EDIT)
    async def copy_range(src_staff: Staff, dst_staff: Staff, start_tick: Tick,
                         end_tick: Tick, voice: Voice | None = None) -> CallToolResult:
        """Copy a range into a DIFFERENT destination staff; this changes the destination.

        OMIT voice (or use null) for native all-voice copying preserving ties and
        tuplets: use this for Cantai, then extract_voice on the COPY. Explicit
        voice selects the limited single-voice reconstruction path. Copy key
        signatures separately with copy_key_signatures. End tick is exclusive.
        """
        return await action("copyRange", srcStaff=src_staff, dstStaff=dst_staff,
                            startTick=start_tick, endTick=end_tick, voice=voice)

    @mcp.tool(annotations=EDIT)
    async def copy_key_signatures(src_staff: Staff, dst_staff: Staff) -> CallToolResult:
        """Copy the effective key-signature timeline after native copy_range; pitches are preserved."""
        return await action("copyKeySignatures", srcStaff=src_staff, dstStaff=dst_staff)

    @mcp.tool(annotations=EDIT)
    async def swap_voices(staff: Staff, voice1: Voice, voice2: Voice,
                          start_tick: Tick, end_tick: Tick) -> CallToolResult:
        """Exchange two voices on one staff over WHOLE measures; endpoints must be measure boundaries.

        For Cantai normalize the wanted source voice into voice 0 on the COPY.
        """
        return await action("swapVoices", startStaff=staff, endStaff=staff + 1,
                            voice1=voice1, voice2=voice2, startTick=start_tick, endTick=end_tick)

    @mcp.tool(annotations=EDIT)
    async def extract_voice(staff: Staff, chord_note: Annotated[int, Field(ge=0)] = 0,
                            start_tick: Tick | None = None, end_tick: Tick | None = None) -> CallToolResult:
        """On a designated COPY keep one tone per chord in voice 0 and remove other pitched voices.

        chord_note orders tones low to high: 0=lowest, 1=second; single-note unisons
        survive either choice. Normalize source voice with swap_voices first.
        Afterwards clear_voice for voices 1–3 to remove replacement rests, and
        verify get_voices reports those voices empty. Never apply to originals.
        """
        return await action("extractVoice", staff=staff, chordNote=chord_note,
                            startTick=start_tick, endTick=end_tick)

    @mcp.tool(annotations=EDIT)
    async def clear_voice(staff: Staff, voice: Voice, start_tick: Tick | None = None,
                          end_tick: Tick | None = None) -> CallToolResult:
        """Remove rests from an otherwise empty voice; refuse if any pitched content remains.

        After extract_voice, clean voices 1–3 of the copy, preserving voice 0 rests.
        """
        return await action("clearVoice", staff=staff, voice=voice, startTick=start_tick, endTick=end_tick)

    @mcp.tool(annotations=EDIT)
    async def copy_lyrics(src_staff: Staff, dst_staff: Staff, src_voice: Voice = 0,
                          dst_voice: Voice = 0) -> CallToolResult:
        """Copy lyrics onto exact matching chord ticks, protecting existing verses and melismas.

        Inspect unmatched/protectedLyrics and read back lyrics before declaring
        success. Never shift unmatched syllables to the next note blindly.
        """
        return await action("copyLyrics", srcStaff=src_staff, dstStaff=dst_staff,
                            srcVoice=src_voice, dstVoice=dst_voice)

    @mcp.tool(annotations=EDIT)
    async def transform_lyrics(rules: list[ReplacementRule], staff: Staff,
                               whole_syllable: bool = False) -> CallToolResult:
        """Apply ordered text substitutions on the chosen copy staff; verify actual output with get_lyrics.

        Later rules can change earlier replacement text. Establish language and
        pronunciation rules before anglification. Preserve originals.
        """
        return await action("transformLyrics", rules=rules, staff=staff, wholeSyllable=whole_syllable)

    @mcp.tool(annotations=EDIT)
    async def set_staff_visible(staff: Staff, visible: bool) -> CallToolResult:
        """Show/hide a staff. Hiding may auto-mute it: call set_staff_mute(mute=false) AFTER hiding copies."""
        return await action("setStaffVisible", staff=staff, visible=visible)

    @mcp.tool(annotations=EDIT)
    async def set_staff_mute(staff: Staff, mute: bool) -> CallToolResult:
        """Mute/unmute staff playback. NOT undoable: retain original flags for explicit restoration.

        Unmute hidden Cantai copies after hiding; mute originals only after copy
        verification. Keep accompaniment enabled; inspect get_mixer_info afterwards.
        """
        return await action("setStaffMute", staff=staff, mute=mute)
