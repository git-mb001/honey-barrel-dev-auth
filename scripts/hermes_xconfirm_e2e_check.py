"""End-to-end check: Hermes' own transport sends X-Confirm to alpaca-mcp.

Drives the REAL production code path: _connect_inputs() + the
_streamable_http_transport() method from tools/mcp_tool_transport.py, then
calls order_place_market with an intentionally oversized order.
Expected: 403 max_notional_per_order_exceeded (guardrail) — NOT 403
confirmation_required. No real order can be placed because the notional
exceeds the per-order cap.
"""
import asyncio
import sys

sys.path.insert(0, "/opt/hermes")

import yaml
from mcp import ClientSession
from mcp.shared.exceptions import MCPError

from tools.mcp_tool_common import _core
from tools.mcp_tool_transport import MCPServerTransportMixin, _connect_inputs

STUB_NAME = "alpaca"


class _StubTask:
    """Minimal self for MCPServerTransportMixin._streamable_http_transport."""

    name = STUB_NAME
    _http_rejection: dict = {}


def _build_transport_cm(url, headers):
    """Drive the REAL Hermes transport method (same code production uses)."""
    _core._ensure_mcp_sdk()
    stub = _StubTask()
    return MCPServerTransportMixin._streamable_http_transport(
        stub,
        url,
        headers,
        30.0,   # connect_timeout
        True,   # ssl_verify
        None,   # client_cert
        None,   # oauth_auth
        False,  # strict_redirect_headers
        set(),  # configured_header_names
    )


async def main() -> int:
    cfg = yaml.safe_load(open("/opt/data/config.yaml"))
    inputs, _names = _connect_inputs(STUB_NAME, dict(cfg["mcp_servers"]["alpaca"]))
    url, headers = inputs
    print("url    =", url)
    print("headers=", headers)
    assert headers.get("X-Confirm") == "true", "X-Confirm header missing from config resolution"

    async with _build_transport_cm(url, headers) as streams:
        read, write = streams[0], streams[1]
        async with ClientSession(read, write) as session:
            await session.initialize()
            # The MCP SDK surfaces alpaca-mcp's JSON-RPC error as MCPError
            # (message = detail.message); a non-error result would carry text.
            try:
                result = await session.call_tool(
                    "order_place_market",
                    {"symbol": "ZZZZTEST", "qty": 999999, "side": "buy"},
                )
                payload = result.content[0].text if result.content else ""
            except MCPError as exc:
                payload = f"{exc.message} {exc.data}"
            print("result =", payload[:400])
            if "confirmation_required" in payload:
                print("FAIL: header not sent by Hermes transport")
                return 1
            if "max_notional_per_order_exceeded" in payload:
                print("PASS: X-Confirm accepted; guardrail is the active gate")
                return 0
            print("UNEXPECTED outcome")
            return 2


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
