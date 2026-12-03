# GraalPy compatibility, applied before importing mcp (both mcp 1.x and 2.x
# are affected): pydantic's PydanticUndefinedAnnotation.from_name_error reads
# NameError.name, which GraalPy's NameError lacks. This breaks pydantic's
# graceful deferral of TYPE_CHECKING-only forward references, and with it the
# whole mcp import. The guard leaves CPython untouched.
try:
    NameError("probe").name
    _graalPy_nameerror_needs_patch = False
except AttributeError:
    _graalPy_nameerror_needs_patch = True

if _graalPy_nameerror_needs_patch:
    import pydantic.errors

    @classmethod
    def _from_name_error_with_message_fallback(cls, name_error):
        name = getattr(name_error, "name", None)
        if name is None:
            msg = str(name_error)
            name = msg.split("'")[1] if "'" in msg else msg
        return cls(name=name, message=str(name_error))

    pydantic.errors.PydanticUndefinedAnnotation.from_name_error = _from_name_error_with_message_fallback

"""MCP server exposing MuseScore editing to LLM agents.

The musescore_mcp server is a thin bridge: an MCP host talks to it over
stdio, and it forwards every tool call as one JSON request to the WebSocket
endpoint served by the MuseScore plugin (musescore-mcp-plugin.qml). It holds
no score state of its own; all score knowledge lives in MuseScore, and every
response is passed through verbatim.
"""

import asyncio
import json
import logging
import os
import sys
from typing import Any, Dict, List, Literal, NotRequired, Optional, Tuple, TypedDict, Union, get_args

import websockets
from mcp.server.fastmcp import FastMCP
from mcp.types import CallToolResult, TextContent, ToolAnnotations
from pydantic import TypeAdapter
from websockets.protocol import State

from . import assets, __version__

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(name)s - %(levelname)s - %(message)s",
    handlers=[logging.StreamHandler(sys.stderr)],
)
logger = logging.getLogger("MuseScoreMCP")


def _environment_settings() -> tuple[str, int, float]:
    """Host, port and response timeout, overridable for tests and hosts."""
    host = os.environ.get("MUSESCORE_MCP_HOST", "localhost")
    port = int(os.environ.get("MUSESCORE_MCP_PORT", "8765"))
    timeout = float(os.environ.get("MUSESCORE_MCP_TIMEOUT", "30"))
    return host, port, timeout


class MuseScoreClient:
    """One-request-at-a-time WebSocket client for the MuseScore plugin.

    The plugin protocol carries no request ids, so a request and its reply
    are always exchanged as one indivisible step under a lock. A request
    that fails in any way tears the socket down: a late reply can then never
    be mistaken for the answer to the next request. Nothing is ever replayed
    automatically - an action whose reply was lost may have taken effect in
    MuseScore, which the ``outcomeUnknown`` flag reports to the caller.
    """

    # Full score summaries can exceed websockets' default 1 MiB limit.
    MAX_RESPONSE_BYTES = 16 * 1024 * 1024

    def __init__(self, host: str = "localhost", port: int = 8765,
                 response_timeout: float = 30) -> None:
        self.uri = f"ws://{host}:{port}"
        self.websocket = None
        self.response_timeout = response_timeout
        self._lock = asyncio.Lock()
        self._plugin_version = None

    async def connect(self) -> bool:
        """Open the WebSocket if it is not already open. Never replaces a live socket."""
        async with self._lock:
            return await self._open_socket()

    async def send_command(self, action: str,
                           params: Optional[Dict[str, Any]] = None,
                           required_plugin_version: Optional[str] = None) -> Dict[str, Any]:
        """Deliver one action to the plugin and return its reply object.

        Returns ``{"error": ...}`` (plus ``outcomeUnknown`` on transport
        failures) rather than raising, so callers can always treat the
        result as a dict.
        """
        request = json.dumps({"action": action, "params": params or {}})
        async with self._lock:
            if not await self._open_socket():
                return {"error": "Not connected to MuseScore"}
            dispatched = False
            try:
                # Verify on this socket under the same request lock. Reconnects
                # discard the cached version, so no edit reaches an old plugin.
                if required_plugin_version is not None:
                    if self._plugin_version is None:
                        async with asyncio.timeout(self.response_timeout):
                            await self.websocket.send('{"action":"ping","params":{}}')
                            handshake = json.loads(await self.websocket.recv())
                        if not isinstance(handshake, dict) or handshake.get("status") != "success" or handshake.get("result") != "pong":
                            raise ValueError("Invalid plugin version handshake")
                        self._plugin_version = handshake.get("pluginVersion")
                    if self._plugin_version != required_plugin_version:
                        return {"error": "Plugin/server version mismatch: install the matching plugin, fully restart MuseScore and reconnect the MCP host",
                                "pluginVersion": self._plugin_version, "serverVersion": required_plugin_version,
                                "dispatched": False, "completedCount": 0}
                logger.info("Sending action %s (%d bytes)", action, len(request.encode()))
                async with asyncio.timeout(self.response_timeout):
                    dispatched = True
                    await self.websocket.send(request)
                    raw = await self.websocket.recv()
                reply = json.loads(raw)
                if not isinstance(reply, dict):
                    raise ValueError("Expected a plugin response object")
                self._plugin_version = reply.get("pluginVersion")
                logger.info("Received action %s response (%d bytes)", action, len(raw))
                return reply
            except asyncio.CancelledError:
                # A late reply must never be consumed by the next call.
                await self._teardown_socket()
                raise
            except Exception as error:
                await self._teardown_socket()
                reason = "Response timed out" if isinstance(error, TimeoutError) else str(error)
                logger.warning("Action %s transport failed (%s)", action, type(error).__name__)
                return {"error": reason,
                        "outcomeUnknown": dispatched,
                        "dispatched": dispatched,
                        "message": ("The action may have executed. Inspect the score before retrying; no automatic replay was attempted."
                                    if dispatched else "Handshake failed before the action was dispatched; no edit was sent.")}

    async def close(self) -> None:
        """Close the WebSocket, if one is open."""
        async with self._lock:
            await self._teardown_socket()

    async def _open_socket(self) -> bool:
        if self.websocket is not None and self.websocket.state is State.OPEN:
            return True
        await self._teardown_socket()
        try:
            self.websocket = await websockets.connect(
                self.uri, open_timeout=5, close_timeout=2,
                max_size=self.MAX_RESPONSE_BYTES)
            logger.info("Connected to MuseScore API at %s", self.uri)
            return True
        except Exception as error:
            logger.error("Failed to connect to MuseScore API: %s", error)
            return False

    async def _teardown_socket(self) -> None:
        websocket, self.websocket = self.websocket, None
        self._plugin_version = None
        if websocket is not None:
            try:
                await websocket.close()
            except Exception:
                logger.debug("Socket cleanup failed")


# --- processSequence action schemas ---------------------------------------
#
# These TypedDicts are the wire contract documented in docs/ACTIONS.md.
# Field names and requiredness are part of the public protocol; the plugin's
# own dispatch whitelist must stay in sync with this union.


class pingAction(TypedDict):
    action: Literal["ping"]
    params: Dict[str, Any]


class getScoreAction(TypedDict):
    action: Literal["getScore"]
    params: Dict[str, Any]


class getScoreSnapshotAction(TypedDict):
    action: Literal["getScoreSnapshot"]
    params: Dict[str, Any]


class getScoreRangeParams(TypedDict):
    staff: int
    startMeasure: int
    endMeasure: NotRequired[int]


class getScoreRangeAction(TypedDict):
    action: Literal["getScoreRange"]
    params: getScoreRangeParams


class getScoreMetadataAction(TypedDict):
    action: Literal["getScoreMetadata"]
    params: Dict[str, Any]


class syncStateAction(TypedDict):
    action: Literal["syncStateToSelection"]
    params: Dict[str, Any]


class getCursorInfoAction(TypedDict):
    action: Literal["getCursorInfo"]
    params: Dict[str, Any]


class goToMeasureParams(TypedDict):
    measure: int
    voice: NotRequired[int]


class goToMeasureAction(TypedDict):
    action: Literal["goToMeasure"]
    params: goToMeasureParams


class goToBeginningOfScoreAction(TypedDict):
    action: Literal["goToBeginningOfScore"]
    params: Dict[str, Any]


class goToFinalMeasureAction(TypedDict):
    action: Literal["goToFinalMeasure"]
    params: Dict[str, Any]


class nextElementAction(TypedDict):
    action: Literal["nextElement"]
    params: Dict[str, Any]


class prevElementAction(TypedDict):
    action: Literal["prevElement"]
    params: Dict[str, Any]


class nextStaffAction(TypedDict):
    action: Literal["nextStaff"]
    params: Dict[str, Any]


class prevStaffAction(TypedDict):
    action: Literal["prevStaff"]
    params: Dict[str, Any]


class selectCurrentMeasureAction(TypedDict):
    action: Literal["selectCurrentMeasure"]
    params: Dict[str, Any]


class selectCustomRangeParams(TypedDict):
    startTick: int
    endTick: int
    startStaff: int
    endStaff: int
    voice: NotRequired[int]


class selectCustomRangeAction(TypedDict):
    action: Literal["selectCustomRange"]
    params: selectCustomRangeParams


class addNoteParams(TypedDict):
    pitch: int
    duration: Dict[Literal["numerator", "denominator"], int]
    advanceCursorAfterAction: bool
    voice: NotRequired[int]


class addNoteAction(TypedDict):
    action: Literal["addNote"]
    params: addNoteParams


class addRestParams(TypedDict):
    duration: Dict[Literal["numerator", "denominator"], int]
    advanceCursorAfterAction: bool
    voice: NotRequired[int]


class addRestAction(TypedDict):
    action: Literal["addRest"]
    params: addRestParams


class addTupletParams(TypedDict):
    duration: Dict[Literal["numerator", "denominator"], int]
    ratio: Dict[Literal["numerator", "denominator"], int]
    advanceCursorAfterAction: bool
    voice: NotRequired[int]


class addTupletAction(TypedDict):
    action: Literal["addTuplet"]
    params: addTupletParams


class insertMeasureAction(TypedDict):
    action: Literal["insertMeasure"]
    params: Dict[str, Any]


class appendMeasureAction(TypedDict):
    action: Literal["appendMeasure"]
    params: Dict[str, Any]


class deleteSelectionAction(TypedDict):
    action: Literal["deleteSelection"]
    params: Dict[str, Any]


class undoAction(TypedDict):
    action: Literal["undo"]
    params: Dict[str, Any]


class setTimeSignatureParams(TypedDict):
    numerator: int
    denominator: int


class setTimeSignatureAction(TypedDict):
    action: Literal["setTimeSignature"]
    params: setTimeSignatureParams


class setTempoParams(TypedDict):
    bpm: float


class setTempoAction(TypedDict):
    action: Literal["setTempo"]
    params: setTempoParams


class getVoicesParams(TypedDict, total=False):
    staff: int
    startStaff: int
    endStaff: int
    startTick: int
    endTick: int
    measure: int
    perMeasure: bool


class getVoicesAction(TypedDict):
    action: Literal["getVoices"]
    params: getVoicesParams


class vocalCopyMapping(TypedDict):
    srcStaff: int
    srcVoice: int
    dstStaves: List[int]


class verifyVocalCopiesParams(TypedDict):
    mappings: List[vocalCopyMapping]
    startTick: NotRequired[int]
    endTick: NotRequired[int]
    maxIssues: NotRequired[int]


class verifyVocalCopiesAction(TypedDict):
    action: Literal["verifyVocalCopies"]
    params: verifyVocalCopiesParams


class swapVoicesParams(TypedDict):
    voice1: int
    voice2: int
    measure: NotRequired[int]
    startStaff: NotRequired[int]
    endStaff: NotRequired[int]
    startTick: NotRequired[int]
    endTick: NotRequired[int]


class swapVoicesAction(TypedDict):
    action: Literal["swapVoices"]
    params: swapVoicesParams


class setVoiceVisibilityParams(TypedDict):
    staff: int
    voice: int
    visible: bool


class setVoiceVisibilityAction(TypedDict):
    action: Literal["setVoiceVisibility"]
    params: setVoiceVisibilityParams


class setStaffMuteParams(TypedDict):
    staff: int
    mute: bool


class setStaffMuteAction(TypedDict):
    action: Literal["setStaffMute"]
    params: setStaffMuteParams


class getHarmoniesParams(TypedDict, total=False):
    staff: int
    startTick: int
    endTick: int


class getHarmoniesAction(TypedDict):
    action: Literal["getHarmonies"]
    params: getHarmoniesParams


class setHarmonyParams(TypedDict):
    staff: int
    startTick: int
    text: str
    voice: NotRequired[int]
    harmonyType: NotRequired[int]
    index: NotRequired[int]


class setHarmonyAction(TypedDict):
    action: Literal["setHarmony"]
    params: setHarmonyParams


class getMixerInfoAction(TypedDict):
    action: Literal["getMixerInfo"]
    params: Dict[str, Any]


class setChannelPropertiesParams(TypedDict):
    staff: int
    channel: NotRequired[int]
    volume: NotRequired[int]
    pan: NotRequired[int]
    chorus: NotRequired[int]
    reverb: NotRequired[int]
    midiProgram: NotRequired[int]
    midiBank: NotRequired[int]


class setChannelPropertiesAction(TypedDict):
    action: Literal["setChannelProperties"]
    params: setChannelPropertiesParams


class setVoicePlaybackParams(TypedDict):
    staff: int
    voice: int
    play: bool


class setVoicePlaybackAction(TypedDict):
    action: Literal["setVoicePlayback"]
    params: setVoicePlaybackParams


class instrumentParams(TypedDict):
    instrumentId: str


class addInstrumentAction(TypedDict):
    action: Literal["addInstrument"]
    params: instrumentParams


class setInstrumentSoundParams(TypedDict):
    staff: int
    instrumentId: str


class setInstrumentSoundAction(TypedDict):
    action: Literal["setInstrumentSound"]
    params: setInstrumentSoundParams


class insertStaffParams(TypedDict):
    instrumentId: str
    position: NotRequired[int]


class insertStaffAction(TypedDict):
    action: Literal["insertStaff"]
    params: insertStaffParams


# "from" is a Python keyword, so this one needs the functional syntax.
moveStavesParams = TypedDict("moveStavesParams", {
    "from": Union[int, List[int]],
    "toStaff": int,
    "insertMode": NotRequired[int],
})


class moveStavesAction(TypedDict):
    action: Literal["moveStaves"]
    params: moveStavesParams


class setStaffVisibleParams(TypedDict):
    staff: int
    visible: bool


class setStaffVisibleAction(TypedDict):
    action: Literal["setStaffVisible"]
    params: setStaffVisibleParams


class copyRangeParams(TypedDict):
    dstStaff: int
    srcStaff: NotRequired[int]
    startTick: NotRequired[int]
    endTick: NotRequired[int]
    voice: NotRequired[int]
    chordNote: NotRequired[int]


class copyRangeAction(TypedDict):
    action: Literal["copyRange"]
    params: copyRangeParams


class extractVoiceParams(TypedDict):
    staff: int
    chordNote: NotRequired[int]
    startTick: NotRequired[int]
    endTick: NotRequired[int]


class extractVoiceAction(TypedDict):
    action: Literal["extractVoice"]
    params: extractVoiceParams


class copyLyricsParams(TypedDict):
    srcStaff: int
    dstStaff: int
    srcVoice: NotRequired[int]
    dstVoice: NotRequired[int]


class copyLyricsAction(TypedDict):
    action: Literal["copyLyrics"]
    params: copyLyricsParams


class copyKeySignaturesParams(TypedDict):
    srcStaff: int
    dstStaff: int


class copyKeySignaturesAction(TypedDict):
    action: Literal["copyKeySignatures"]
    params: copyKeySignaturesParams


class lyricRangeParams(TypedDict):
    staff: NotRequired[int]
    startStaff: NotRequired[int]
    endStaff: NotRequired[int]
    startTick: NotRequired[int]
    endTick: NotRequired[int]


class getLyricsAction(TypedDict):
    action: Literal["getLyrics"]
    params: lyricRangeParams


class setLyricParams(TypedDict):
    staff: int
    tick: int
    voice: NotRequired[int]
    index: NotRequired[int]
    text: str


class setLyricAction(TypedDict):
    action: Literal["setLyric"]
    params: setLyricParams


class transformLyricsParams(TypedDict):
    rules: List[Tuple[str, str]]
    wholeSyllable: NotRequired[bool]
    staff: NotRequired[int]
    startStaff: NotRequired[int]
    endStaff: NotRequired[int]
    startTick: NotRequired[int]
    endTick: NotRequired[int]


class transformLyricsAction(TypedDict):
    action: Literal["transformLyrics"]
    params: transformLyricsParams


class getLayoutBreaksAction(TypedDict):
    action: Literal["getLayoutBreaks"]
    params: Dict[str, Any]


class setLayoutBreakParams(TypedDict):
    measure: int
    type: Literal["page", "line", "system", "section", "none"]


class setLayoutBreakAction(TypedDict):
    action: Literal["setLayoutBreak"]
    params: setLayoutBreakParams


class instrumentChangeRangeParams(TypedDict):
    staff: NotRequired[int]
    startStaff: NotRequired[int]
    endStaff: NotRequired[int]
    startTick: NotRequired[int]
    endTick: NotRequired[int]


class clearVoiceParams(TypedDict):
    staff: int
    voice: int
    startTick: NotRequired[int]
    endTick: NotRequired[int]


class clearVoiceAction(TypedDict):
    action: Literal["clearVoice"]
    params: clearVoiceParams


class getInstrumentChangesAction(TypedDict):
    action: Literal["getInstrumentChanges"]
    params: instrumentChangeRangeParams


class setInstrumentChangeParams(TypedDict):
    staff: int
    tick: int
    instrumentId: str


class setInstrumentChangeAction(TypedDict):
    action: Literal["setInstrumentChange"]
    params: setInstrumentChangeParams


class nestedSequenceParams(TypedDict):
    # Nested actions are checked by the plugin's same dispatcher; avoid a
    # recursive local forward reference on GraalPy.
    sequence: List[Dict[str, Any]]
    includeScore: NotRequired[bool]


class nestedSequenceAction(TypedDict):
    action: Literal["processSequence"]
    params: nestedSequenceParams


# Classic alias assignment instead of a PEP 695 `type` statement: pydantic's
# TypeAliasType schema path crashes under GraalPy, and the plain union is
# equivalent for schema generation.
ActionSequence = List[
    pingAction | getScoreAction | getScoreSnapshotAction | getScoreRangeAction | getScoreMetadataAction | syncStateAction
    | getCursorInfoAction | goToMeasureAction | goToBeginningOfScoreAction
    | goToFinalMeasureAction | nextElementAction | prevElementAction
    | nextStaffAction | prevStaffAction | selectCurrentMeasureAction
    | selectCustomRangeAction | addNoteAction | addRestAction | addTupletAction
    | insertMeasureAction | appendMeasureAction | deleteSelectionAction
    | undoAction | setTimeSignatureAction | setTempoAction | getVoicesAction | verifyVocalCopiesAction
    | swapVoicesAction | setVoiceVisibilityAction | setStaffMuteAction
    | getHarmoniesAction | setHarmonyAction | getMixerInfoAction
    | setChannelPropertiesAction | setVoicePlaybackAction | addInstrumentAction
    | setInstrumentSoundAction | insertStaffAction | moveStavesAction
    | setStaffVisibleAction | copyRangeAction | getLyricsAction | setLyricAction
    | transformLyricsAction | getLayoutBreaksAction | setLayoutBreakAction
    | getInstrumentChangesAction | setInstrumentChangeAction | clearVoiceAction
    | extractVoiceAction | copyLyricsAction | copyKeySignaturesAction | nestedSequenceAction]


# Publish a compact batch schema; retain per-action validation and expose the
# detailed contracts on demand instead of loading 50 alternatives into context.
ACTION_ADAPTERS = {
    get_args(action.__annotations__["action"])[0]: TypeAdapter(action)
    for action in get_args(get_args(ActionSequence)[0])
}
ActionName = Literal[tuple(ACTION_ADAPTERS)]


class SequenceStep(TypedDict):
    action: ActionName
    params: Dict[str, Any]


def validate_sequence(sequence: list, depth: int = 0) -> list:
    if depth >= 32:
        raise ValueError("Nested sequence depth exceeds 32")
    validated = []
    for index, entry in enumerate(sequence):
        try:
            action = entry["action"]
            if action not in ACTION_ADAPTERS:
                raise ValueError(f"Unknown action: {action}")
            item = ACTION_ADAPTERS[action].validate_python(entry)
            if action == "processSequence":
                item["params"]["sequence"] = validate_sequence(item["params"]["sequence"], depth + 1)
            validated.append(item)
        except (KeyError, TypeError, ValueError) as error:
            raise ValueError(f"sequence[{index}]: {error}") from error
    return validated


def action_failed(value: Any) -> bool:
    """Recognize both current and older plugin error envelopes."""
    if not isinstance(value, dict):
        return False
    return ("error" in value or value.get("status") == "error"
            or value.get("success") is False or value.get("outcomeUnknown") is True
            or any(action_failed(item) for item in value.get("results", [])))


def tool_reply(reply: dict) -> CallToolResult:
    """Preserve machine-readable failure receipts while setting MCP isError."""
    # Inspect the wire envelope and its action receipt, not arbitrary data
    # returned by run_qml inside that receipt's own `result` property.
    failed = action_failed(reply) or action_failed(reply.get("result"))
    if failed:
        reply = {**reply, "status": "error"}
    return CallToolResult(isError=failed, structuredContent=reply,
                          content=[TextContent(type="text", text=json.dumps(reply, ensure_ascii=False,
                                                                            separators=(",", ":")))])


class MuseScoreMCP:
    """MCP tools, compact batches and documentation resources.

    Named editing tools and advanced ``processSequence`` batches share the
    plugin dispatcher; local documentation tools need no live connection.
    """

    def __init__(self, app_name: str = "MuseScore Assistant"):
        self.mcp = FastMCP(app_name, instructions=(
            "For score inspection/editing, use the installed MCP tools and read_documentation "
            "as the authoritative interface. Read musical content through MCP. Do not inspect "
            "development checkouts, local source code, handoffs, regression histories or prior "
            "output files for a task-specific answer. Use shell/file access only for the "
            "documented offline CLI stages; source inspection belongs to explicitly requested "
            "MCP development/debugging. Derive source staves, target count, voice assignments, "
            "lyric sources and tick ranges from the current score, never from a previous example. "
            "Read get_voices across the entire source range: maxChordNotes and divisiMeasures "
            "reveal rare chordal passages. Preserve ALL source tones unless the user explicitly "
            "requests a reduction. Before hiding/finalizing copies call verify_vocal_copies "
            "for every pitched source voice; fix missing notes rather than accepting a smaller "
            "target count. read_documentation limit is 1-200; retry with 200 after an oversized request. "
            "Read read_documentation(topic='cantai') before creating Cantai vocal copies. "
            "Prefer the named editing tools; processSequence is an advanced batch interface. "
            "Named tool staff/voice indices are 0-based (legacy setVoicePlayback uses 1-4). "
            "Re-read get_score_metadata after inserting "
            "or moving staves. Sequence failures do not undo earlier completed steps: "
            "inspect results/completedCount before retrying. Use get_score only when the "
            "full score is needed. Cantai does not require run_qml. Naming and Cantai sound "
            "assignment are separate offline CLI steps described in the recipe."))
        host, port, timeout = _environment_settings()
        self.client = MuseScoreClient(host, port, timeout)
        self.register_tools()
        self.register_resources()

    def register_tools(self) -> None:
        bridge = self.client

        async def send(action, params=None):
            required = __version__ if action in {"processSequence", "runCode", "getScoreRange", "getScoreSnapshot"} else None
            return tool_reply(await bridge.send_command(action, params, required_plugin_version=required))

        @self.mcp.tool()
        async def connect_to_musescore() -> CallToolResult:
            """Open the WebSocket to the MuseScore plugin; returns {"success": bool}."""
            return tool_reply({"success": await bridge.connect()})

        @self.mcp.tool()
        async def ping_musescore() -> CallToolResult:
            """Ping the MuseScore WebSocket API to check the connection.

            Also performs a version handshake: the response carries the
            server version and the plugin's version. If versionsMatch is
            false, the installed plugin is out of sync with the server -
            fix with `musescore-mcp install-plugin` (then restart MuseScore
            and relaunch the plugin).
            """
            result = await bridge.send_command("ping")
            if isinstance(result, dict) and result.get("status") == "success":
                result["serverVersion"] = __version__
                result["versionsMatch"] = (result.get("pluginVersion") == __version__)
            return tool_reply(result)

        @self.mcp.tool(annotations=ToolAnnotations(readOnlyHint=True, destructiveHint=False))
        async def get_score() -> CallToolResult:
            """Read ALL measures/staves/notes/harmonies. Prefer get_score_range for focused inspection."""
            return await send("getScore")

        @self.mcp.tool(annotations=ToolAnnotations(readOnlyHint=True, destructiveHint=False))
        async def get_score_metadata() -> CallToolResult:
            """Get score metadata only (title, composer, measures, staves, time/key signatures)."""
            return await send("getScoreMetadata")

        @self.mcp.tool(annotations=ToolAnnotations(readOnlyHint=False, destructiveHint=False, openWorldHint=False))
        async def export_score_snapshot(path: str) -> CallToolResult:
            """Write Score Snapshot 0.1 JSON to an explicit NEW local path for music21-mcp.

            Reads the open score without modifying or saving it. Writes the artifact
            in Python, never via writeScore. Existing files are refused. Pass returned
            path directly to music21-mcp.document_open_snapshot; do not rewrite notes.
            Returns only a receipt with checksum, pitch_basis, coverage and warnings.
            Sounding pitches only; keys, clefs and instrument transposition are not
            transferred yet. Grace/cross-staff/percussion/tuned notes are rejected.
            Initial limits: 10000 events and 2 Mi JS characters. The content digest
            is NOT a live revision guard. Requires the matching installed plugin.
            """
            from .snapshot_transfer import write_snapshot

            result = await send("getScoreSnapshot")
            if result.isError:
                return result
            try:
                raw = result.structuredContent["result"]["snapshot"]
                return tool_reply(write_snapshot(path, raw))
            except FileExistsError:
                return tool_reply({"error": "Snapshot destination already exists; choose a new path"})
            except OSError:
                return tool_reply({"error": "Cannot write snapshot to the requested local path"})
            except (ValueError, KeyError, TypeError):
                return tool_reply({"error": "Plugin returned an invalid or unsupported snapshot"})

        @self.mcp.tool(annotations=ToolAnnotations(readOnlyHint=True, destructiveHint=False))
        async def get_cursor_info(verbose: bool = False) -> CallToolResult:
            """Get cursor position and selection. Set verbose=true to include the full score."""
            return await send("getCursorInfo", {"verbose": verbose})

        @self.mcp.tool()
        async def processSequence(sequence: List[SequenceStep], includeScore: bool = False) -> CallToolResult:
            """Process a sequence of documented plugin actions.

            Prefer named tools for ordinary edits. Each entry is {action, params};
            use get_action_schema(action) for its precise parameter schema.
            The entire request is validated before dispatch. Execution stops on
            the first error; earlier completed actions remain applied (NOT an
            atomic transaction). Inspect results/completedCount/failedIndex before
            retrying. Responses are compact; includeScore=true explicitly requests
            a full final score. Nested sequences have a maximum depth of 32.
            """
            try:
                validated = validate_sequence(sequence)
            except ValueError as error:
                return tool_reply({"error": str(error), "completedCount": 0,
                                   "dispatched": False})
            return await send("processSequence", {"sequence": validated, "includeScore": includeScore})

        @self.mcp.tool(annotations=ToolAnnotations(readOnlyHint=True, destructiveHint=False))
        async def get_action_schema(action: ActionName) -> Dict[str, Any]:
            """Read the precise input schema for one advanced processSequence action.

            For behavioral conventions and examples also read_documentation(topic='actions').
            This tool is local and does not connect to MuseScore.
            """
            return {"action": action, "inputSchema": ACTION_ADAPTERS[action].json_schema()}

        @self.mcp.tool()
        async def run_qml(code: str, params: Optional[Dict[str, Any]] = None) -> CallToolResult:
            """Execute QML/JavaScript code inside the MuseScore plugin and return its result.

            For complex score tasks that would otherwise need many round trips.
            The code is a function body, run as function(ctx, params, state):
            - ctx: plugin API facade - ctx.score (current Score), ctx.newCursor(),
              ctx.processCommand({action, params}), ctx.processElement(element),
              ctx.getScoreSummary(), ctx.getVoices(params), ctx.log(msg)
            - params: the params object of this call (yours to shape)
            - state: object persisting across run_qml calls (for multi-step work;
              mutate it, do not reassign it)
            The return value must be JSON-serializable (checked before commit).
            Undo-aware engraving changes in a run form one undo step; errors
            roll them back, including nested ctx actions. Playback/mixer actions,
            undo and recursive eval are rejected inside a run. Raw native writes
            bypassing MuseScore's undo stack (such as setMetaTag) are outside
            this guarantee. Call get_score before and after a
            run when you want your own before/after comparison - the server
            itself keeps no state.
            The code runs on MuseScore's GUI thread - an infinite loop freezes
            MuseScore unrecoverably. See docs/AGENT-COOKBOOK.md for patterns
            and known pitfalls. Requires the plugin property allowEval: true;
            otherwise returns an error explaining how to enable it.
            """
            return await send("runCode", {"code": code, "params": params or {}})

        from .agent_tools import register_agent_tools
        register_agent_tools(self.mcp, send)

    def register_resources(self) -> None:
        """Serve the bundled docs over MCP so agents can read them
        without a repo checkout (hosts that support resources)."""

        @self.mcp.resource("docs://agent-cookbook")
        def agent_cookbook() -> str:
            """Agent recipes including Cantai vocal copies, plus the run_qml reference."""
            return assets.read_doc("AGENT-COOKBOOK.md")

        @self.mcp.resource("docs://actions")
        def actions_reference() -> str:
            """Full plugin action reference (ACTIONS.md)."""
            return assets.read_doc("ACTIONS.md")

        @self.mcp.resource("docs://install-prompt")
        def install_prompt() -> str:
            """Agent self-install instructions (INSTALL-PROMPT.md)."""
            return assets.read_doc("INSTALL-PROMPT.md")

    def run(self) -> None:
        """Run the MCP server (stdio transport)."""
        sys.stderr.write(f"MuseScore MCP Server {__version__} starting up...\n")
        sys.stderr.flush()
        logger.info("MuseScore MCP Server is running")
        self.mcp.run()


def main() -> None:
    """Entry point: create the bridge and serve stdio until disconnect."""
    MuseScoreMCP("MuseScore Assistant").run()


if __name__ == "__main__":
    main()
