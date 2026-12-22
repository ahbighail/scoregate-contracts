import importlib.util
import json
from pathlib import Path

import pytest


SCRIPT_PATH = Path(__file__).resolve().parents[1] / "check_replay_baselines.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("check_replay_baselines", SCRIPT_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _write_fixture_output(path: Path, scenarios: dict) -> None:
    payload = {
        "failure_injection": {
            "scenarios": scenarios,
        }
    }
    path.write_text(json.dumps(payload), encoding="utf-8")


def _declared_inventory():
    return {
        "scenario-a": 1,
        "scenario-b": 1,
        "scenario-c": 1,
        "scenario-d": 1,
        "scenario-e": 1,
        "scenario-f": 1,
        "scenario-g": 1,
    }


def test_update_fails_when_entire_scenario_is_missing(tmp_path):
    module = _load_module()
    output = tmp_path / "fixture_output.json"
    scenarios = {
        name: [{"status": "ok"}] for name in _declared_inventory() if name != "scenario-g"
    }
    _write_fixture_output(output, scenarios)

    with pytest.raises(Exception):
        module.validate_failure_injection(output, _declared_inventory())


def test_update_passes_when_complete_campaign_has_multiple_entries(tmp_path):
    module = _load_module()
    output = tmp_path / "fixture_output.json"
    scenarios = {
        name: [{"status": "ok"}, {"status": "ok"}] for name in _declared_inventory()
    }
    _write_fixture_output(output, scenarios)

    module.validate_failure_injection(output, _declared_inventory())
