#!/usr/bin/env python3
"""Replay the committed fixtures and compare the results with the reviewed baseline.

    scripts/check_replay_baselines.py            # compare; exit 1 on any difference
    scripts/check_replay_baselines.py --update   # rewrite tools/replay/baselines/expected.json

For each replay fixture the baseline pins the processed-entry count and the evidence hashes; for the
failure-injection run it pins every per-entry accepted/rejected tally. A fixture whose processed
count differs from its number of entries, or a failure scenario that reports an error, fails
regardless of the baseline. Baselines change only through a reviewed commit that runs --update.
"""
import json
import os
import re
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
REPLAY_DIR = os.path.join(ROOT, "tools", "replay")
BASELINE = os.path.join(REPLAY_DIR, "baselines", "expected.json")
REPLAY_FIXTURES = ["testdata/reference.ndjson", "testdata/versioned_v1.ndjson"]
HASH_FIELDS = ["transactions_hash", "events_hash", "config_hash", "bundle_hash"]
FAILURE_INJECTION_SCENARIOS = [
    "corrupt_transaction",
    "corrupt_event",
    "corrupt_config",
    "corrupt_bundle",
    "missing_transaction",
    "missing_event",
    "missing_config",
]


def run_replay(*args):
    cmd = ["cargo", "run", "-q", "--manifest-path", os.path.join(REPLAY_DIR, "Cargo.toml"), "--"] + list(args)
    done = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if done.returncode != 0:
        sys.exit("replay %s failed (exit %d):\n%s" % (" ".join(args), done.returncode, done.stderr))
    return done.stdout


def is_header_line(line):
    # Mirrors tools/replay/src/main.rs's process_snapshot: a line is a schema
    # header only when it is the first non-blank line and parses as JSON with
    # a mandatory integer "schema_version" field (see ReplayFileHeader in
    # tools/replay/src/schema.rs). Any SnapshotEntry line lacks that field and
    # is always counted.
    try:
        parsed = json.loads(line)
    except ValueError:
        return False
    return isinstance(parsed, dict) and isinstance(parsed.get("schema_version"), int) and not isinstance(parsed.get("schema_version"), bool)


def entry_count(relative):
    with open(os.path.join(REPLAY_DIR, relative), encoding="utf-8") as handle:
        count = 0
        first = True
        for line in handle:
            stripped = line.strip()
            if not stripped:
                continue
            if first:
                first = False
                if is_header_line(stripped):
                    continue
            count += 1
        return count


def is_sha256_hex(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]+", value):
        return False
    try:
        return len(bytes.fromhex(value)) == 32
    except ValueError:
        return False


def collect(problems):
    result = {"replay": {}, "failure_injection": {}}
    for fixture in REPLAY_FIXTURES:
        out = run_replay("replay", os.path.join(REPLAY_DIR, fixture))
        processed = re.search(r"^processed (\d+) entries$", out, re.M)
        facts = {"processed": int(processed.group(1)) if processed else None}
        try:
            bundle = json.loads(out)
        except ValueError:
            bundle = None
            problems.append("%s: replay output is not valid JSON" % fixture)
        for field in HASH_FIELDS:
            value = bundle.get(field) if isinstance(bundle, dict) else None
            facts[field] = value if isinstance(value, str) else None
        if facts["processed"] != entry_count(fixture):
            problems.append("%s: processed %s entries but the fixture has %d" % (fixture, facts["processed"], entry_count(fixture)))
        for field, value in facts.items():
            if value is None:
                problems.append("%s: no %s in the replay output" % (fixture, field))
            elif field in HASH_FIELDS and not is_sha256_hex(value):
                problems.append("%s: %s is not a 32-byte SHA-256 digest: %r" % (fixture, field, value))
        result["replay"][fixture] = facts

    out = run_replay("failure-inject")
    for line in out.splitlines():
        if re.search(r"Scenario '.*' error:", line):
            problems.append("failure injection reported: " + line.strip())
    entries = [l.strip() for l in out.splitlines() if l.startswith("scenario=")]
    processed = [l.strip() for l in out.splitlines() if re.match(r"\s*Scenario '.*' processed \d+ entries", l)]
    result["failure_injection"] = {
        "entries": entries,
        "processed": processed,
    }
    if not entries:
        problems.append("failure injection produced no per-entry results")
    reported_scenarios = set()
    for line in entries:
        match = re.match(r"scenario=([^\s]+)", line)
        if match:
            reported_scenarios.add(match.group(1))
    expected_scenarios = set(FAILURE_INJECTION_SCENARIOS)
    missing = sorted(expected_scenarios - reported_scenarios)
    unexpected = sorted(reported_scenarios - expected_scenarios)
    if missing:
        problems.append("failure injection missing expected scenarios: " + ", ".join(missing))
    if unexpected:
        problems.append("failure injection reported unexpected scenarios: " + ", ".join(unexpected))
    for scenario in FAILURE_INJECTION_SCENARIOS:
        count = sum(1 for line in entries if re.match(r"scenario=%s(?:\s|$)" % re.escape(scenario), line))
        if count == 0:
            problems.append("failure injection scenario %s produced no per-entry results" % scenario)
    return result


def diff_section(expected, actual):
    """Return a structured diff keyed by fixture and field or scenario entry."""
    diff = {}
    for section in sorted(set(expected) | set(actual)):
        exp_section = expected.get(section)
        act_section = actual.get(section)
        if exp_section == act_section:
            continue
        if isinstance(exp_section, dict) and isinstance(act_section, dict):
            section_diff = {}
            for key in sorted(set(exp_section) | set(act_section)):
                exp_value = exp_section.get(key)
                act_value = act_section.get(key)
                if exp_value == act_value:
                    continue
                if isinstance(exp_value, dict) and isinstance(act_value, dict):
                    field_diff = {}
                    for field in sorted(set(exp_value) | set(act_value)):
                        if exp_value.get(field) != act_value.get(field):
                            field_diff[field] = {"expected": exp_value.get(field), "actual": act_value.get(field)}
                    if field_diff:
                        section_diff[key] = field_diff
                else:
                    section_diff[key] = {"expected": exp_value, "actual": act_value}
            if section_diff:
                diff[section] = section_diff
        else:
            diff[section] = {"expected": exp_section, "actual": act_section}
    return diff


def main():
    problems = []
    actual = collect(problems)
    if "--update" in sys.argv:
        if problems:
            sys.exit("not updating the baseline:\n  " + "\n  ".join(problems))
        os.makedirs(os.path.dirname(BASELINE), exist_ok=True)
        with open(BASELINE, "w", encoding="utf-8", newline="\n") as handle:
            json.dump(actual, handle, indent=2, sort_keys=True)
            handle.write("\n")
        print("wrote", os.path.relpath(BASELINE, ROOT))
        return 0
    if not os.path.isfile(BASELINE):
        problems.append("no baseline at %s; generate it with --update and have it reviewed" % os.path.relpath(BASELINE, ROOT))
    else:
        with open(BASELINE, encoding="utf-8") as handle:
            expected = json.load(handle)
        if expected != actual:
            diff = diff_section(expected, actual)
            problems.append("baseline differs:\n" + json.dumps(diff, indent=2, sort_keys=True))
    if problems:
        print("Replay regression FAILED:\n  " + "\n  ".join(problems), file=sys.stderr)
        return 1
    print("Replay regression passed: %d replay fixtures and %d failure-injection entries match the baseline"
          % (len(actual["replay"]), len(actual["failure_injection"]["entries"])))
    return 0


if __name__ == "__main__":
    sys.exit(main())
