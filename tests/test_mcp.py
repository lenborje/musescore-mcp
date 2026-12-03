"""Real MCP stdio -> production bridge -> WebSocket -> actual plugin JS.

Only the native MuseScore score API is modelled by the Node fixture. These
tests do not claim native layout/GUI coverage; see dev/mcp-live-test.py.
"""
import asyncio
from contextlib import AsyncExitStack
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import unittest

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
import websockets


ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(shutil.which("node"), "Node is required to execute the plugin functions")
class MCPBridgeTests(unittest.IsolatedAsyncioTestCase):
    allow_eval = False

    async def asyncSetUp(self):
        args = ["node", str(ROOT / "dev/plugin-test-server.js")]
        if self.allow_eval:
            args.append("--allow-eval")
        self.plugin = await asyncio.create_subprocess_exec(
            *args, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
        self.plugin_lock = asyncio.Lock()

        async def handler(ws):
            try:
                async for command in ws:
                    async with self.plugin_lock:
                        self.plugin.stdin.write((command + "\n").encode())
                        await self.plugin.stdin.drain()
                        reply = await asyncio.wait_for(self.plugin.stdout.readline(), 5)
                        if not reply:
                            raise RuntimeError("Plugin test process stopped")
                        await ws.send(reply.decode().rstrip())
            except websockets.ConnectionClosed:
                pass

        self.ws_server = await websockets.serve(handler, "127.0.0.1", 0)
        port = self.ws_server.sockets[0].getsockname()[1]
        params = StdioServerParameters(command=sys.executable,
            args=["-m", "musescore_mcp"], cwd=str(ROOT),
            env={**os.environ, "PYTHONPATH": str(ROOT / "src"),
                 "MUSESCORE_MCP_HOST": "127.0.0.1", "MUSESCORE_MCP_PORT": str(port)})
        self.session_done = asyncio.Event()
        ready = asyncio.get_running_loop().create_future()

        async def run_session():
            # anyio scopes must enter/exit in the same task. unittest executes
            # asyncSetUp, the test and asyncTearDown in distinct tasks.
            try:
                async with AsyncExitStack() as stack:
                    read, write = await stack.enter_async_context(stdio_client(params))
                    session = await stack.enter_async_context(ClientSession(read, write))
                    await session.initialize()
                    ready.set_result(session)
                    await self.session_done.wait()
            except BaseException as error:
                if not ready.done():
                    ready.set_exception(error)
                raise

        self.session_task = asyncio.create_task(run_session())
        self.session = await ready

    async def asyncTearDown(self):
        self.session_done.set()
        await self.session_task
        self.ws_server.close()
        await self.ws_server.wait_closed()
        self.plugin.stdin.close()
        await self.plugin.wait()

    async def call(self, name, arguments=None, expect_error=False):
        result = await self.session.call_tool(name, arguments or {})
        self.assertEqual(bool(result.isError), expect_error, result)
        return json.loads(result.content[0].text)

    async def sequence(self, *actions, expect_error=False, include_score=False):
        return await self.call("processSequence", {"sequence": [
            {"action": action, "params": params} for action, params in actions],
            "includeScore": include_score}, expect_error=expect_error)

    async def test_schema_matches_plugin_and_documents_are_readable(self):
        tools = (await self.session.list_tools()).tools
        self.assertEqual(len(tools), 25)
        schema = next(t.inputSchema for t in tools if t.name == "processSequence")
        names = set(schema["$defs"]["SequenceStep"]["properties"]["action"]["enum"])
        self.assertLess(len(json.dumps(schema)), 2000)
        source = (ROOT / "musescore-mcp-plugin.qml").read_text()
        array = re.search(r"var validCommands = (\[.*?\]);", source, re.S).group(1)
        self.assertEqual(names, set(json.loads(array)))
        detail = await self.call("get_action_schema", {"action": "swapVoices"})
        self.assertEqual(set(detail["inputSchema"]["$defs"]["swapVoicesParams"]["required"]), {"voice1", "voice2"})
        resources = (await self.session.list_resources()).resources
        self.assertEqual(len(resources), 3)
        for resource in resources:
            doc = await self.session.read_resource(resource.uri)
            self.assertTrue(doc.contents[0].text)

    async def test_edit_and_undo_through_mcp_with_eval_disabled(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        reply = await self.sequence(("swapVoices", {"voice1": 0, "voice2": 1,
                                                   "measure": 2, "startStaff": 0, "endStaff": 2}))
        self.assertTrue(reply["result"]["results"][0]["success"], reply)
        await self.sequence(("undo", {}))
        after = (await self.call("get_score"))["result"]["analysis"]
        self.assertEqual(after, before)
        disabled = await self.call("run_qml", {"code": "return 1;"}, expect_error=True)
        self.assertIn("disabled", disabled["result"]["error"])

    async def test_filters_and_nested_sequence_survive_schema_validation(self):
        reply = await self.sequence(
            ("getVoices", {"staff": 1, "startTick": 480, "endTick": 2400, "perMeasure": True}),
            ("processSequence", {"sequence": [{"action": "ping", "params": {}}]}))
        result = reply["result"]["results"]
        self.assertEqual(result[0]["staves"][0]["staff"], 1)
        self.assertEqual(result[0]["staves"][0]["voices"][0]["elementCount"], 1)
        self.assertEqual(result[1]["results"], ["pong"])

    async def test_voice_overview_exposes_divisi_and_lyric_counts_without_sampling(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        result = await self.call("get_voices", {"staff": 0, "per_measure": True})
        voices = result["result"]["results"][0]["staves"][0]["voices"]
        self.assertEqual(voices[1]["maxChordNotes"], 2)
        self.assertEqual(voices[1]["divisiMeasures"], [2])
        self.assertEqual(voices[1]["divisiEventCount"], 1)
        self.assertEqual(voices[1]["noteCount"], 4)
        self.assertEqual(voices[1]["pitchedEventCount"], 3)
        self.assertEqual(voices[1]["restCount"], 1)
        self.assertEqual(voices[0]["lyricCount"], 1)
        self.assertEqual(voices[1]["measures"][1]["noteCount"], 2)
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], before)

    async def test_copy_verifier_fails_on_lost_divisi_and_accepts_repaired_split(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        for staff in [2, 3]:
            await self.call("insert_staff", {"instrument_id": "alto"})
            self.assertEqual((await self.call("get_score_metadata"))["result"]["metadata"]["numStaves"], staff + 1)
            await self.call("copy_range", {"src_staff": 0, "dst_staff": staff, "start_tick": 0, "end_tick": 5760})
            await self.call("swap_voices", {"staff": staff, "voice1": 0, "voice2": 1,
                                           "start_tick": 0, "end_tick": 5760})
            await self.call("extract_voice", {"staff": staff, "chord_note": 1})
        args = {"mappings": [{"src_staff": 0, "src_voice": 1, "dst_staves": [2, 3]}]}
        failed = (await self.call("verify_vocal_copies", args, expect_error=True))["result"]["results"][0]
        self.assertEqual(failed["missingNoteCount"], 1)
        self.assertEqual(failed["issues"][0]["kind"], "missingSourceNote")
        self.assertEqual(failed["issues"][0]["note"]["pitch"], 64)
        # Repair one target to carry the lower chord tone instead of a duplicate upper tone.
        await self.call("copy_range", {"src_staff": 0, "dst_staff": 3, "start_tick": 0, "end_tick": 5760})
        await self.call("swap_voices", {"staff": 3, "voice1": 0, "voice2": 1,
                                       "start_tick": 0, "end_tick": 5760})
        await self.call("extract_voice", {"staff": 3, "chord_note": 0})
        after = (await self.call("get_score"))["result"]["analysis"]
        passed = (await self.call("verify_vocal_copies", args))["result"]["results"][0]
        self.assertTrue(passed["success"])
        self.assertEqual(passed["mappings"][0]["sourceNoteCount"], 4)
        self.assertEqual(passed["mappings"][0]["targetNoteCount"], 6)
        self.assertEqual(passed["missingNoteCount"], 0)
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], after)
        for old, new in zip(before["measures"], after["measures"]):
            for staff in [0, 1]:
                self.assertEqual(old["elements"][f"staff{staff}"], new["elements"][f"staff{staff}"])

    async def test_documentation_oversized_page_can_be_retried_at_published_limit(self):
        tools = (await self.session.list_tools()).tools
        schema = next(t.inputSchema for t in tools if t.name == "read_documentation")
        self.assertEqual(schema["properties"]["limit"]["maximum"], 200)
        self.assertIn("retry with 200", schema["properties"]["limit"]["description"])
        rejected = await self.session.call_tool("read_documentation", {"topic": "cantai", "limit": 250})
        self.assertTrue(rejected.isError)
        retry = await self.call("read_documentation", {"topic": "cantai", "limit": 200})
        self.assertTrue(retry["text"])
        if retry["next_offset"] is not None:
            following = await self.call("read_documentation", {
                "topic": "cantai", "offset": retry["next_offset"], "limit": 200})
            self.assertTrue(following["text"])

    async def test_voice_navigation_and_chord_write_via_mcp(self):
        reply = await self.sequence(
            ("selectCustomRange", {"startTick": 480, "endTick": 2400, "startStaff": 1, "endStaff": 2}),
            ("goToMeasure", {"measure": 2, "voice": 1}),
            ("addNote", {"pitch": 72, "duration": {"numerator": 1, "denominator": 4},
                         "advanceCursorAfterAction": False}), include_score=True)
        inner = reply["result"]
        self.assertTrue(all(r.get("success") for r in inner["results"]), reply)
        elements = inner["currentScore"]["measures"][1]["elements"]["staff1"]
        self.assertTrue(any(e["voice"] == 1 and any(n["pitchMidi"] == 72 for n in e.get("notes", []))
                            for e in elements))

    async def test_concurrent_tools_have_matching_replies_and_version_handshake(self):
        replies = await asyncio.gather(*(
            self.call("ping_musescore") if i % 2 else self.call("get_score_metadata")
            for i in range(12)))
        for i, reply in enumerate(replies):
            if i % 2:
                self.assertEqual(reply["result"], "pong")
                self.assertTrue(reply["versionsMatch"])
            else:
                self.assertEqual(reply["result"]["metadata"]["title"], "Regression score")

    async def test_plugin_errors_set_mcp_error_and_preserve_receipts(self):
        reply = await self.sequence(("setVoiceVisibility", {"staff": 0, "voice": 1, "visible": False}), expect_error=True)
        self.assertEqual(reply["status"], "error")
        self.assertIn("linked part", reply["result"]["results"][0]["error"])
        malformed = await self.session.call_tool("processSequence", {"sequence": [{"action": "missing", "params": {}}]})
        self.assertTrue(malformed.isError)

    async def test_failed_batch_stops_preserves_prior_edit_and_reports_progress(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        reply = await self.sequence(
            ("appendMeasure", {"count": 1}),
            ("goToMeasure", {"measure": 999}),
            ("appendMeasure", {"count": 3}), expect_error=True)
        receipt = reply["result"]
        self.assertFalse(receipt["success"])
        self.assertEqual(receipt["completedCount"], 1)
        self.assertEqual(receipt["failedIndex"], 1)
        self.assertEqual(receipt["failedAction"], "goToMeasure")
        self.assertEqual(receipt["skippedCount"], 1)
        self.assertFalse(receipt["sequenceRolledBack"])
        self.assertEqual(len(receipt["results"]), 2)
        self.assertEqual((await self.call("get_score_metadata"))["result"]["metadata"]["numMeasures"],
                         before["numMeasures"] + 1)
        await self.sequence(("undo", {}))
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], before)

    async def test_nested_failure_stops_outer_batch(self):
        reply = await self.sequence(
            ("processSequence", {"sequence": [
                {"action": "goToMeasure", "params": {"measure": 999}},
                {"action": "appendMeasure", "params": {"count": 1}}]}),
            ("appendMeasure", {"count": 1}), expect_error=True)
        self.assertEqual(reply["result"]["completedCount"], 0)
        self.assertEqual(reply["result"]["skippedCount"], 1)
        self.assertEqual(reply["result"]["results"][0]["failedAction"], "goToMeasure")
        self.assertEqual((await self.call("get_score_metadata"))["result"]["metadata"]["numMeasures"], 4)

    async def test_validation_of_later_and_nested_steps_precedes_any_edit(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        reply = await self.sequence(
            ("appendMeasure", {"count": 1}),
            ("processSequence", {"sequence": [{"action": "copyRange", "params": {"srcStaff": 0}}]}),
            expect_error=True)
        self.assertFalse(reply["dispatched"])
        self.assertEqual(reply["completedCount"], 0)
        self.assertIn("dstStaff", reply["error"])
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], before)

    async def test_compact_batch_and_explicit_full_readback(self):
        compact = await self.sequence(("goToMeasure", {"measure": 2}), ("ping", {}))
        receipt = compact["result"]
        self.assertNotIn("currentScore", receipt)
        self.assertIsNone(receipt["results"][0]["currentScore"])
        self.assertNotIn("elements", receipt["currentSelection"])
        full = await self.sequence(("ping", {}), include_score=True)
        self.assertEqual(full["result"]["currentScore"],
                         (await self.call("get_score"))["result"]["analysis"])
        self.assertLess(len(json.dumps(compact)), len(json.dumps(full)) / 2)

    async def test_score_range_matches_full_score_with_absolute_positions(self):
        await self.sequence(("setHarmony", {"staff": 1, "startTick": 480, "text": "Dm7"}),
                            ("setHarmony", {"staff": 0, "startTick": 480, "text": "C"}))
        full = (await self.call("get_score"))["result"]["analysis"]
        selected = (await self.call("get_score_range", {
            "staff": 1, "start_measure": 2, "end_measure": 3}))["result"]["analysis"]
        self.assertEqual(selected["numMeasures"], 4)
        self.assertEqual(selected["numStaves"], 2)
        self.assertEqual(selected["staves"], full["staves"][1:2])
        self.assertEqual(selected["scope"]["startTick"], 480)
        self.assertEqual(selected["scope"]["endTick"], 3840)
        self.assertEqual([m["measure"] for m in selected["measures"]], [2, 3])
        for actual, expected in zip(selected["measures"], full["measures"][1:3]):
            self.assertEqual(actual["elements"], {"staff1": expected["elements"]["staff1"]})
            self.assertEqual(actual["numElements"], len(actual["elements"]["staff1"]))
            self.assertEqual(actual["harmonies"], [h for h in expected["harmonies"] if h["staffIdx"] == 1])
        await self.call("get_score_range", {"staff": 1, "start_measure": 3, "end_measure": 2}, expect_error=True)
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], full)

    async def test_documentation_tool_pages_complete_cantai_recipe(self):
        pages = []
        offset = 0
        while offset is not None:
            page = await self.call("read_documentation", {"topic": "cantai", "offset": offset, "limit": 60})
            pages.append(page["text"])
            offset = page["next_offset"]
        text = "\n".join(pages)
        self.assertGreater(len(pages), 1)
        self.assertTrue(text.startswith("## Recipe:"))
        for term in ["run_qml", "copy_key_signatures", "clear_voice", "name-choir-parts", "set-mixer-sound"]:
            self.assertIn(term, text)
        self.assertIn("not required for this workflow", text)

    async def test_all_served_documentation_excludes_score_specific_regression_answers(self):
        texts = []
        for topic in ["overview", "cantai", "actions", "run_qml"]:
            offset = 0
            while offset is not None:
                page = await self.call("read_documentation", {"topic": topic, "offset": offset, "limit": 200})
                texts.append(page["text"])
                offset = page["next_offset"]
        for resource in (await self.session.list_resources()).resources:
            doc = await self.session.read_resource(resource.uri)
            texts.extend(c.text for c in doc.contents)
        for text in texts:
            self.assertNotRegex(text, r"(?i)\badvent\b|Otto Olsson|195840|146/146|161/161|31[-–]36")
        overview = await self.call("read_documentation", {"topic": "overview"})
        self.assertIn("installed MCP", overview["text"])
        recipe = await self.call("read_documentation", {"topic": "cantai", "limit": 200})
        self.assertIn("currently open score", recipe["text"])
        self.assertIn("Do not call `writeScore", recipe["text"])

    async def test_named_tools_complete_vocal_copy_workflow_without_eval(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        await self.call("insert_staff", {"instrument_id": "alto", "position": 0})
        meta = (await self.call("get_score_metadata"))["result"]["metadata"]
        self.assertEqual(meta["numStaves"], 3)
        await self.call("copy_range", {"src_staff": 1, "dst_staff": 0, "start_tick": 0, "end_tick": 5760})
        await self.call("copy_key_signatures", {"src_staff": 1, "dst_staff": 0})
        await self.call("swap_voices", {"staff": 0, "voice1": 0, "voice2": 1,
                                       "start_tick": 0, "end_tick": 5760})
        await self.call("extract_voice", {"staff": 0, "chord_note": 1})
        for voice in (1, 2, 3):
            await self.call("clear_voice", {"staff": 0, "voice": voice})
        await self.call("copy_lyrics", {"src_staff": 1, "dst_staff": 0})
        await self.call("transform_lyrics", {"staff": 0, "rules": [["a", "b"]]})
        copy_lyrics = (await self.call("get_lyrics", {"staff": 0}))["result"]["results"][0]["lyrics"]
        original_lyrics = (await self.call("get_lyrics", {"staff": 1}))["result"]["results"][0]["lyrics"]
        self.assertEqual(copy_lyrics[0]["text"], "b\u030a")
        self.assertEqual(original_lyrics[0]["text"], "a\u030a")
        await self.call("set_staff_visible", {"staff": 0, "visible": False})
        await self.call("set_staff_mute", {"staff": 0, "mute": False})
        census = (await self.call("get_voices", {"staff": 0}))["result"]["results"][0]
        self.assertTrue(all(v["elementCount"] == 0 for v in census["staves"][0]["voices"][1:]))
        after = (await self.call("get_score"))["result"]["analysis"]
        self.assertFalse(after["staves"][0]["visible"])
        for old, new in zip(before["measures"], after["measures"]):
            for staff in range(2):
                # Insertion shifts staff indices; source musical data is preserved.
                original = [{**e, "staffIdx": staff + 1} for e in old["elements"][f"staff{staff}"]]
                self.assertEqual(new["elements"][f"staff{staff + 1}"], original)

    async def test_named_tool_rejects_invalid_voice_before_edit(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        for name, args in [("extract_voice", {"staff": -1}), ("clear_voice", {"staff": 0, "voice": 4})]:
            result = await self.session.call_tool(name, args)
            self.assertTrue(result.isError)
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], before)

    async def test_copy_key_signatures_without_eval_and_undo(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        reply = await self.sequence(("copyKeySignatures", {"srcStaff": 0, "dstStaff": 1}))
        copied = reply["result"]["results"][0]
        self.assertTrue(copied.get("success"), reply)
        self.assertEqual(copied["keySignatures"], [{"tick": 0, "key": -1}, {"tick": 2400, "key": 2}])
        await self.sequence(("undo", {}))
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], before)

    async def test_cantai_native_copy_extraction_and_shared_lyrics_without_eval(self):
        before = (await self.call("get_score"))["result"]["analysis"]
        reply = await self.sequence(
            ("insertStaff", {"instrumentId": "alto", "position": 0}),
            ("copyRange", {"srcStaff": 1, "dstStaff": 0, "startTick": 0, "endTick": 5760}),
            ("swapVoices", {"voice1": 0, "voice2": 1, "startStaff": 0,
                            "endStaff": 1, "startTick": 0, "endTick": 5760}),
            ("extractVoice", {"staff": 0, "chordNote": 1}),
            ("copyLyrics", {"srcStaff": 1, "dstStaff": 0}),
            ("setStaffVisible", {"staff": 0, "visible": False}))
        results = reply["result"]["results"]
        self.assertTrue(all(r.get("success") for r in results), reply)
        after = (await self.call("get_score"))["result"]["analysis"]
        notes = after["measures"][1]["elements"]["staff0"]
        self.assertTrue(any(e.get("notes") == [{"pitchMidi": 67, "pitchName": "G"}]
                            for e in notes))
        self.assertFalse(after["staves"][0]["visible"])
        for _ in range(6):
            await self.sequence(("undo", {}))
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], before)

    async def test_staff_duplicate_lyrics_and_visibility_workflow_without_eval(self):
        # The "hidden anglified copy staves" workflow, now via plain actions.
        reply = await self.sequence(
            ("insertStaff", {"instrumentId": "grand-piano", "position": 0}),
            ("setStaffVisible", {"staff": 0, "visible": False}),
            ("copyRange", {"srcStaff": 1, "dstStaff": 0, "startTick": 0, "endTick": 5760}),
            ("transformLyrics", {"staff": 0, "rules": [["a", "b"]]}),
            ("getLyrics", {"staff": 0}),
            ("getLyrics", {"staff": 1}),
            ("getScoreMetadata", {}))
        results = reply["result"]["results"]
        self.assertTrue(all(r.get("success") for r in results), reply)
        copied = next(r for r in results if "lyrics" in r and r["lyrics"] and r["lyrics"][0]["staff"] == 0)
        original = next(r for r in results if "lyrics" in r and r["lyrics"] and r["lyrics"][0]["staff"] == 1)
        self.assertEqual(copied["lyrics"][0]["text"], "b\u030a")  # transformed copy
        self.assertEqual(original["lyrics"][0]["text"], "a\u030a")  # original untouched
        meta = results[-1]["metadata"]
        self.assertEqual(meta["numStaves"], 3)
        self.assertFalse(meta["staves"][0]["visible"])
        self.assertTrue(meta["staves"][1]["visible"])
        # one undo reverts the whole copy+transform run? no - each action is
        # its own step; undo once removes the transform only
        await self.sequence(("undo", {}))
        again = await self.sequence(("getLyrics", {"staff": 0}))
        self.assertEqual(again["result"]["results"][0]["lyrics"][0]["text"], "a\u030a")

    async def test_every_advertised_action_reaches_its_implementation(self):
        # This checks routing/validation, not native correctness of each API.
        duration = {"numerator": 1, "denominator": 4}
        cases = {
            "getScore": {}, "getScoreSnapshot": {}, "getScoreMetadata": {}, "getCursorInfo": {},
            "getScoreRange": {"staff": 0, "startMeasure": 1, "endMeasure": 2},
            "getVoices": {"staff": 1}, "getHarmonies": {}, "getMixerInfo": {},
            "verifyVocalCopies": {"mappings": [{"srcStaff": 0, "srcVoice": 0, "dstStaves": [1]}]},
            "ping": {}, "syncStateToSelection": {},
            "goToBeginningOfScore": {}, "goToMeasure": {"measure": 2, "voice": 1},
            "selectCurrentMeasure": {}, "nextElement": {}, "prevElement": {},
            "nextStaff": {}, "prevStaff": {}, "goToFinalMeasure": {},
            "selectCustomRange": {"startTick": 0, "endTick": 480, "startStaff": 0, "endStaff": 1},
            "addNote": {"pitch": 72, "duration": duration, "advanceCursorAfterAction": False},
            "addRest": {"duration": duration, "advanceCursorAfterAction": False},
            "addTuplet": {"duration": duration, "ratio": {"numerator": 3, "denominator": 2}, "advanceCursorAfterAction": False},
            "appendMeasure": {"count": 1}, "undo": {}, "insertMeasure": {},
            "setTimeSignature": {"numerator": 3, "denominator": 4},
            "setTempo": {"bpm": 90},
            "setHarmony": {"staff": 0, "startTick": 480, "text": "C7/E"},
            "swapVoices": {"voice1": 0, "voice2": 1, "measure": 2},
            "setVoiceVisibility": {"staff": 0, "voice": 1, "visible": False},
            "setStaffMute": {"staff": 1, "mute": True},
            "setChannelProperties": {"staff": 1, "volume": 80},
            "setVoicePlayback": {"staff": 1, "voice": 1, "play": True},
            "setInstrumentSound": {"staff": 1, "instrumentId": "grand-piano"},
            "deleteSelection": {"measure": 1},
            "processSequence": {"sequence": [{"action": "ping", "params": {}}]},
            "addInstrument": {"instrumentId": "flute"},
            "insertStaff": {"instrumentId": "flute", "position": 0},
            "moveStaves": {"from": [2], "toStaff": 0, "insertMode": 0},
            "setStaffVisible": {"staff": 0, "visible": False},
            "copyRange": {"srcStaff": 1, "dstStaff": 0, "startTick": 0, "endTick": 5760},
            "getLyrics": {"staff": 0},
            "setLyric": {"staff": 0, "tick": 0, "text": "b"},
            "transformLyrics": {"rules": [["b", "c"]], "staff": 0},
            "getLayoutBreaks": {},
            "setLayoutBreak": {"measure": 2, "type": "page"},
            "getInstrumentChanges": {},
            "setInstrumentChange": {"staff": 0, "tick": 0, "instrumentId": "grand-piano"},
            "clearVoice": {"staff": 0, "voice": 3},
            "extractVoice": {"staff": 0, "chordNote": 0},
            "copyLyrics": {"srcStaff": 1, "dstStaff": 0},
            "copyKeySignatures": {"srcStaff": 1, "dstStaff": 0},
        }
        source = (ROOT / "musescore-mcp-plugin.qml").read_text()
        names = set(json.loads(re.search(r"var validCommands = (\[.*?\]);", source, re.S).group(1)))
        self.assertEqual(set(cases), names)
        for action, params in cases.items():
            with self.subTest(action=action):
                raw = await self.session.call_tool("processSequence", {"sequence": [{"action": action, "params": params}]})
                text = " ".join(c.text for c in raw.content)
                for invalid in ["Unknown command", "Invalid command", "ReferenceError", "TypeError"]:
                    self.assertNotIn(invalid, text)


    async def test_snapshot_artifact_uses_python_file_write_without_changing_score(self):
        from musescore_mcp.score_snapshot import load_snapshot

        before = (await self.call("get_score"))["result"]["analysis"]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "snapshot.json"
            receipt = await self.call("export_score_snapshot", {"path": str(path)})
            snapshot = load_snapshot(path.read_bytes())
            self.assertEqual(snapshot.snapshot_id, receipt["snapshot_id"])
            self.assertEqual(receipt["event_count"], 15)
            self.assertNotIn("events", receipt)
            self.assertEqual(snapshot.pitch_basis, "sounding")
            self.assertEqual(snapshot.source.exporter_version, "1.3.0")
            original = path.read_bytes()
            await self.call("export_score_snapshot", {"path": str(path)}, expect_error=True)
            self.assertEqual(path.read_bytes(), original)
        self.assertEqual((await self.call("get_score"))["result"]["analysis"], before)



class MCPEvalTests(MCPBridgeTests):
    allow_eval = True

    async def test_edit_and_undo_through_mcp_with_eval_disabled(self):
        # The gate-off case belongs to the separate non-eval session above.
        result = await self.call("run_qml", {"code": "return 42;"})
        self.assertEqual(result["result"]["result"], 42)

    async def test_nested_mutation_and_bad_return_roll_back_via_real_mcp(self):
        for ending in ['throw new Error("rollback");', 'var x={};x.x=x;return x;']:
            before = (await self.call("get_score"))["result"]["analysis"]
            result = await self.call("run_qml", {"code":
                'ctx.processCommand({action:"appendMeasure",params:{count:1}});ctx.getScoreSummary();' + ending}, expect_error=True)
            self.assertEqual(result["result"]["status"], "error")
            self.assertEqual((await self.call("get_score"))["result"]["analysis"], before)
