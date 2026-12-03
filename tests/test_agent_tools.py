"""Host-facing discovery and failure receipts without a live MuseScore."""

import json
import unittest
from unittest.mock import AsyncMock

from musescore_mcp.server import MuseScoreMCP
from musescore_mcp import assets


class AgentInterfaceTests(unittest.IsolatedAsyncioTestCase):
    async def test_regression_history_cannot_be_requested_as_bundled_documentation(self):
        for name in ["ADVENT-CANTAI.md", "../dev/regressions/ADVENT-CANTAI.md"]:
            with self.assertRaises(ValueError):
                assets.read_doc(name)
        server = MuseScoreMCP()
        self.assertIn("Do not inspect", server.mcp.instructions)
        self.assertIn("explicitly requested", server.mcp.instructions)

    async def test_documentation_and_action_discovery_need_no_plugin_connection(self):
        server = MuseScoreMCP()
        server.client.send_command = AsyncMock(side_effect=AssertionError("Must stay offline"))
        await server.mcp.call_tool("read_documentation", {"topic": "cantai"})
        await server.mcp.call_tool("get_action_schema", {"action": "copyRange"})
        server.client.send_command.assert_not_called()

    async def test_older_plugin_nested_error_sets_mcp_error_with_identical_json_content(self):
        server = MuseScoreMCP()
        server.client.send_command = AsyncMock(return_value={"status": "success", "result": {
            "success": True, "results": [{"error": "Invalid staff"}]}})
        result = await server.mcp.call_tool("processSequence", {
            "sequence": [{"action": "ping", "params": {}}]})
        self.assertTrue(result.isError)
        self.assertEqual(result.structuredContent, json.loads(result.content[0].text))
        self.assertEqual(result.structuredContent["status"], "error")
        self.assertIn("Invalid staff", result.content[0].text)

    async def test_unknown_transport_outcome_is_not_replayed(self):
        server = MuseScoreMCP()
        server.client.send_command = AsyncMock(return_value={
            "error": "Response timed out", "outcomeUnknown": True,
            "message": "Inspect before retrying"})
        result = await server.mcp.call_tool("insert_staff", {
            "instrument_id": "soprano", "position": 0})
        self.assertTrue(result.isError)
        self.assertTrue(result.structuredContent["outcomeUnknown"])
        server.client.send_command.assert_awaited_once()

    async def test_successful_qml_return_data_is_not_mistaken_for_an_execution_error(self):
        server = MuseScoreMCP()
        server.client.send_command = AsyncMock(return_value={"status": "success", "result": {
            "status": "success", "result": {"error": "a score data field", "success": False}}})
        result = await server.mcp.call_tool("run_qml", {"code": "return params;"})
        self.assertFalse(result.isError)
        self.assertEqual(result.structuredContent, json.loads(result.content[0].text))
