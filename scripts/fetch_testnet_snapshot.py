#!/usr/bin/env python3
"""
Proof-of-Concept: Soroban RPC Event Exporter for Replay & Forensics

Fetches contract events/transactions directly from a Soroban RPC endpoint
(e.g., testnet) and outputs them as a frozen NDJSON snapshot for tools/replay.

Output formats (--format):
  raw     -- Raw RPC event records (event_id, ledger, contract_id, topic, value, …)
  replay  -- Replay-compatible SnapshotEntry records (wallet, asset_pair, trades)
             that can be ingested directly by tools/replay without JSON
             deserialization errors. This is the default format.

The --format replay adapter resolves the incompatibility described in issue #275:
fetch_testnet_snapshot.py previously emitted raw RPC records, but tools/replay
expects SnapshotEntry { wallet, asset_pair, trades }. The adapter parses Soroban
event topics to extract those fields from every score-submission event.

Bounded exports (issue #350):
  Every RPC request has a configurable deadline (--request-timeout) so a stalled
  endpoint terminates with an actionable error instead of hanging forever.
  Pagination is bounded by configurable page, record, and byte ceilings
  (--max-pages, --max-records, --max-bytes). When any ceiling is hit the export
  is reported as TRUNCATED (non-zero exit) so partial data is never presented as
  a complete, successful export.

Atomic export (issue #351):
  Records are written to a temporary sibling file and the final output path is
  only replaced (via os.replace) after conversion and close succeed. A failed
  conversion or write leaves any previously valid export untouched and cleans
  up the temporary file.
"""

import argparse
import json
import os
import sys
import tempfile
import time
import urllib.error
import urllib.request

DEFAULT_RPC_URL = "https://soroban-testnet.stellar.org/"

# Default ceilings keep a runaway ledger range from exhausting local memory.
DEFAULT_REQUEST_TIMEOUT = 30.0
DEFAULT_MAX_PAGES = 1000
DEFAULT_MAX_RECORDS = 100000
DEFAULT_MAX_BYTES = 256 * 1024 * 1024

# Score-event adapter identifiers (issue #608).
# ScoreGate score-submission events (`score_submitted` in
# contracts/scoregate-score/src/events.rs) carry the event name 'score' as
# topic[0], a u32 schema version as topic[1], the wallet address as topic[2],
# and the asset pair symbol as topic[3].
SCORE_EVENT_NAME = "score"
SUPPORTED_SCORE_EVENT_VERSIONS = frozenset({1})
SCORE_EVENT_TOPIC_COUNT = 4

# Documented skip reasons returned by decode_score_event when an event is not
# a supported score-submission event.
SKIP_NOT_SCORE_EVENT = "not a score event"
SKIP_UNSUPPORTED_VERSION = "unsupported score event version"
SKIP_MALFORMED = "malformed score event"


class ExportTruncated(Exception):
    """Raised when a configured page/record/byte ceiling is reached."""

    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


def fetch_events(rpc_url, contract_id, start_ledger, limit=100,
                 request_timeout=DEFAULT_REQUEST_TIMEOUT,
                 max_pages=DEFAULT_MAX_PAGES,
                 max_records=DEFAULT_MAX_RECORDS,
                 max_bytes=DEFAULT_MAX_BYTES):
    """Fetch events with bounded request deadlines and collection ceilings.

    Returns (events, truncated_reason). ``truncated_reason`` is None for a
    complete export, or a human-readable string when a ceiling was hit.
    """
    events = []
    cursor = None
    pages = 0
    total_bytes = 0

    headers = {
        "Content-Type": "application/json",
        "User-Agent": "ScoreGate-Replay-PoC/1.0"
    }

    while True:
        if pages >= max_pages:
            return events, f"page ceiling reached (--max-pages={max_pages})"

        params = {
            "filters": [{"type": "contract"}]
        }
        if contract_id:
            params["filters"][0]["contractIds"] = [contract_id]

        if cursor:
            params["pagination"] = {"cursor": cursor, "limit": limit}
        else:
            params["startLedger"] = start_ledger
            params["pagination"] = {"limit": limit}

        payload = {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "getEvents",
            "params": params
        }

        data = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(rpc_url, data=data, headers=headers)

        try:
            with urllib.request.urlopen(req, timeout=request_timeout) as response:
                body = response.read()
        except urllib.error.URLError as e:
            print(
                f"RPC Error: {e} (request timed out after {request_timeout}s; "
                f"raise --request-timeout or check the endpoint)",
                file=sys.stderr,
            )
            sys.exit(1)
        except TimeoutError:
            print(
                f"RPC Error: request timed out after {request_timeout}s; "
                f"raise --request-timeout or check the endpoint",
                file=sys.stderr,
            )
            sys.exit(1)

        total_bytes += len(body)
        if total_bytes > max_bytes:
            return events, f"byte ceiling reached (--max-bytes={max_bytes})"

        try:
            res = json.loads(body.decode("utf-8"))
        except (ValueError, UnicodeDecodeError) as e:
            print(f"RPC Error: malformed response: {e}", file=sys.stderr)
            sys.exit(1)

        if "error" in res:
            print(f"RPC Response Error: {res['error']}", file=sys.stderr)
            sys.exit(1)

        if "result" not in res:
            print(
                f"RPC Error: malformed response: missing 'result' field: {res}",
                file=sys.stderr,
            )
            sys.exit(1)

        result = res["result"]
        if "events" not in result:
            print(
                f"RPC Error: malformed response: missing 'events' field in result: {result}",
                file=sys.stderr,
            )
            sys.exit(1)

        page_events = result["events"]
        if not page_events:
            break

        pages += 1
        events.extend(page_events)

        if len(events) > max_records:
            return events, f"record ceiling reached (--max-records={max_records})"

        # Check cursor for pagination
        latest_cursor = result.get("cursor")
        if not latest_cursor or latest_cursor == cursor or len(page_events) < limit:
            break
        cursor = latest_cursor
        time.sleep(0.1)  # Small delay to respect rate limits

    return events, None


def extract_string(topic_val):
    """Return the string value of a topic element regardless of encoding."""
    if isinstance(topic_val, str):
        return topic_val
    if isinstance(topic_val, dict):
        # Soroban RPC may wrap values as {"type": "...", "value": "..."}
        return topic_val.get("value") or topic_val.get("str") or ""
    return ""


def extract_version(topic_val):
    """Return the event schema version in a topic element as an int, or None.

    The version is a u32, which the RPC JSON carries as a number, a decimal
    string, or a dict such as {"u32": 1} or {"type": "u32", "value": 1}.
    """
    if isinstance(topic_val, dict):
        topic_val = topic_val.get("u32", topic_val.get("value"))
    if isinstance(topic_val, bool):
        return None
    if isinstance(topic_val, int):
        return topic_val
    if isinstance(topic_val, str) and topic_val.isdigit():
        return int(topic_val)
    return None


def decode_score_event(event):
    """Decode a raw Soroban RPC event into (SnapshotEntry dict, None) or (None, reason).

    ScoreGate score-submission events (`score_submitted` in
    contracts/scoregate-score/src/events.rs) have four topics:
      topic[0]: event name symbol, 'score'
      topic[1]: schema version (EVENT_VERSION, a u32)
      topic[2]: wallet address (Stellar G.../C... address string)
      topic[3]: asset pair symbol (e.g. 'XLM_USDC')

    The name and version are checked before the wallet and asset pair are read,
    so an unrelated event with the same number of topics, or a version whose
    layout this adapter does not know, yields a skip reason instead of a record.

    In the Soroban RPC JSON response, topics are represented as XDR-value
    JSON objects.  Each topic element may be either a plain string (for Symbol
    and Address types the Stellar SDK serialises as strings) or a dict with a
    type key.  This adapter handles both representations so it works across
    different RPC serialisation versions.
    """
    topics = event.get("topic") or []
    if not topics or extract_string(topics[0]) != SCORE_EVENT_NAME:
        return None, SKIP_NOT_SCORE_EVENT

    if len(topics) < 2 or extract_version(topics[1]) not in SUPPORTED_SCORE_EVENT_VERSIONS:
        return None, SKIP_UNSUPPORTED_VERSION

    if len(topics) != SCORE_EVENT_TOPIC_COUNT:
        return None, SKIP_MALFORMED

    wallet = extract_string(topics[2])
    asset_pair = extract_string(topics[3])
    if not wallet or not asset_pair:
        return None, SKIP_MALFORMED

    # tr