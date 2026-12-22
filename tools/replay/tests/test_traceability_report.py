import hashlib
import json
import subprocess
import sys
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT = REPO_ROOT / "tools" / "replay" / "traceability_report.py"

EXIT_CHECKPOINT_ERROR = 4
CHECKPOINT_FORMAT_VERSION = 2


def _valid_input():
    return [
        {
            "issue_id": "ISSUE-1",
            "title": "Issue One",
            "invariants": [
                {
                    "invariant_id": "INV-1",
                    "description": "desc",
                    "test_ids": ["test_alpha"],
                },
            ],
        },
        {
            "issue_id": "ISSUE-2",
            "title": "Issue Two",
            "invariants": [],
        },
    ]


def _input_fingerprint(data):
    """Mirror traceability_report.compute_input_fingerprint exactly."""
    normalized = []
    for item in sorted(data, key=lambda x: x["issue_id"]):
        invariants = []
        for inv in sorted(item.get("invariants", []), key=lambda x: x["invariant_id"]):
            test_ids = sorted(str(t) for t in inv.get("test_ids", []))
            invariants.append({
                "invariant_id": inv["invariant_id"],
                "test_ids": test_ids,
            })
        normalized.append({
            "issue_id": item["issue_id"],
            "invariants": invariants,
        })
    payload = json.dumps(normalized, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def _valid_checkpoint(input_data=None):
    if input_data is None:
        input_data = _valid_input()
    return {
        "format_version": CHECKPOINT_FORMAT_VERSION,
        "input_fingerprint": _input_fingerprint(input_data),
        "last_index": 1,
        "processed_items": [
            {
                "issue_id": "ISSUE-1",
                "title": "Issue One",
                "invariants": [
                    {
                        "invariant_id": "INV-1",
                        "description": "desc",
                        "verified": True,
                        "test_ids": ["test_alpha"],
                    },
                ],
            },
        ],
    }


def _run_report(tmp_path, checkpoint, input_data=None):
    if input_data is None:
        input_data = _valid_input()
    input_path = tmp_path / "input.json"
    input_path.write_text(json.dumps(input_data), encoding="utf-8")
    checkpoint_path = tmp_path / "checkpoint.json"
    checkpoint_path.write_text(json.dumps(checkpoint), encoding="utf-8")
    output_path = tmp_path / "report.json"
    result = subprocess.run(
        [
            sys.executable,
            str(SCRIPT),
            "--input",
            str(input_path),
            "--resume-checkpoint",
            str(checkpoint_path),
            "--output",
            str(output_path),
        ],
        capture_output=True,
        text=True,
    )
    return result, output_path


def test_well_formed_checkpoint_succeeds(tmp_path):
    result, output_path = _run_report(tmp_path, _valid_checkpoint())
    assert result.returncode == 0, result.stderr
    assert output_path.exists()


def test_null_processed_item_rejected(tmp_path):
    checkpoint = _valid_checkpoint()
    checkpoint["processed_items"].append(None)
    result, output_path = _run_report(tmp_path, checkpoint)
    assert result.returncode == EXIT_CHECKPOINT_ERROR
    assert result.stderr.strip()
    assert not output_path.exists()


def test_list_processed_item_rejected(tmp_path):
    checkpoint = _valid_checkpoint()
    checkpoint["processed_items"].append(["not", "an", "object"])
    result, output_path = _run_report(tmp_path, checkpoint)
    assert result.returncode == EXIT_CHECKPOINT_ERROR
    assert result.stderr.strip()
    assert not output_path.exists()


def test_malformed_invariants_rejected(tmp_path):
    checkpoint = _valid_checkpoint()
    checkpoint["processed_items"][0]["invariants"] = ["not-an-object"]
    result, output_path = _run_report(tmp_path, checkpoint)
    assert result.returncode == EXIT_CHECKPOINT_ERROR
    assert result.stderr.strip()
    assert not output_path.exists()


def test_non_list_invariants_rejected(tmp_path):
    checkpoint = _valid_checkpoint()
    checkpoint["processed_items"][0]["invariants"] = {"name": "inv_a"}
    result, output_path = _run_report(tmp_path, checkpoint)
    assert result.returncode == EXIT_CHECKPOINT_ERROR
    assert result.stderr.strip()
    assert not output_path.exists()


def test_object_test_id_rejected(tmp_path):
    checkpoint = _valid_checkpoint()
    checkpoint["processed_items"][0]["invariants"][0]["test_ids"] = [{"unhashable": True}]
    result, output_path = _run_report(tmp_path, checkpoint)
    assert result.returncode == EXIT_CHECKPOINT_ERROR
    assert result.stderr.strip()
    assert not output_path.exists()


def test_negative_index_rejected(tmp_path):
    checkpoint = _valid_checkpoint()
    checkpoint["last_index"] = -1
    result, output_path = _run_report(tmp_path, checkpoint)
    assert result.returncode == EXIT_CHECKPOINT_ERROR
    assert result.stderr.strip()
    assert not output_path.exists()


def test_boolean_index_rejected(tmp_path):
    checkpoint = _valid_checkpoint()
    checkpoint["last_index"] = True
    result, output_path = _run_report(tmp_path, checkpoint)
    assert result.returncode == EXIT_CHECKPOINT_ERROR
    assert result.stderr.strip()
    assert not output_path.exists()
