use anyhow::{anyhow, bail, Result};
use scoregate_score::CONFIG_DRIFT_MANIFEST_FIELDS;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeSet;
use std::fs;
use std::io::Write;
use std::path::Path;

// The analysis modules are part of the library, so `cargo build` and `cargo test -p replay --lib`
// compile them and run their tests. A syntax error in either file now fails the ordinary build.
pub mod determinism;
pub mod wasm_analysis;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DriftDiffEntry {
    pub field: String,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub observed: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DriftReport {
    pub status: String,
    pub diffs: Vec<DriftDiffEntry>,
}

/// Report status when every mandatory field is present, valid and equal in both manifests.
pub const STATUS_OK: &str = "ok";
/// Report status when the manifests are complete but some values differ.
pub const STATUS_DRIFTED: &str = "drifted";
/// Report status when a manifest is missing a mandatory field or holds a null or wrongly typed value.
/// Nothing was verified, so it must not be read as "no drift".
pub const STATUS_INCOMPLETE: &str = "incomplete";

/// Exit status of `config-drift` when the manifests match completely.
pub const EXIT_NO_DRIFT: i32 = 0;
/// Exit status when drift, or an incomplete manifest, needs operator review.
pub const EXIT_DRIFT: i32 = 1;
/// Exit status for usage errors, unreadable files and malformed JSON.
pub const EXIT_USAGE: i32 = 2;

/// Entry statuses that mean a manifest could not be checked, as opposed to a value that differs.
const INCOMPLETE_STATUSES: &[&str] = &[
    "missing_in_both_manifests",
    "null_approved_value",
    "null_observed_value",
    "invalid_approved_value",
    "invalid_observed_value",
];

fn known_fields() -> BTreeSet<&'static str> {
    CONFIG_DRIFT_MANIFEST_FIELDS.iter().copied().collect()
}

/// Whether `value` can be an observation of `field`: a boolean for `paused`, and for every other
/// field an unsigned integer, written as a JSON number or a string of digits for values too large
/// for a JSON number.
fn is_valid_field_value(field: &str, value: &Value) -> bool {
    if field == "paused" {
        return value.is_boolean();
    }
    match value {
        Value::Number(number) => number.is_u64(),
        Value::String(text) => !text.is_empty() && text.chars().all(|c| c.is_ascii_digit()),
        _ => false,
    }
}

/// An entry for `value` when it is null (the template placeholder) or the wrong type for `field`.
fn value_problem(field: &str, value: Option<&Value>, side: &str) -> Option<DriftDiffEntry> {
    let value = value?;
    let status = if value.is_null() {
        format!("null_{side}_value")
    } else if !is_valid_field_value(field, value) {
        format!("invalid_{side}_value")
    } else {
        return None;
    };
    Some(DriftDiffEntry {
        field: field.into(),
        status,
        expected: if side == "approved" { Some(value.clone()) } else { None },
        observed: if side == "observed" { Some(value.clone()) } else { None },
    })
}

/// Extract `value` as the unsigned integer it represents, whether written as a JSON number or a
/// string of ASCII digits, without going through a lossy floating-point conversion. Returns `None`
/// for anything else (including `paused`'s boolean), so callers fall back to direct equality there.
fn as_canonical_u64(value: &Value) -> Option<u64> {
    match value {
        Value::Number(number) => number.as_u64(),
        Value::String(text) => text.parse::<u64>().ok(),
        _ => None,
    }
}

/// Whether `left` and `right` represent the same manifest value, treating an unsigned integer
/// written as a JSON number and the same value written as a digit string as identical (#503).
fn values_match(left: &Value, right: &Value) -> bool {
    if left == right {
        return true;
    }
    match (as_canonical_u64(left), as_canonical_u64(right)) {
        (Some(left), Some(right)) => left == right,
        _ => false,
    }
}

pub fn compare_config_manifests(approved: &Value, observed: &Value) -> Result<DriftReport> {
    let approved =
        approved.as_object().ok_or_else(|| anyhow!("approved manifest must be a JSON object"))?;
    let observed =
        observed.as_object().ok_or_else(|| anyhow!("observed manifest must be a JSON object"))?;

    let known = known_fields();
    let mut diffs = Vec::new();

    for field in approved.keys() {
        if !known.contains(field.as_str()) {
            diffs.push(DriftDiffEntry {
                field: field.clone(),
                status: "unknown_approved_field".into(),
                expected: approved.get(field).cloned(),
                observed: observed.get(field).cloned(),
            });
        }
    }

    for field in observed.keys() {
        if !known.contains(field.as_str()) {
            diffs.push(DriftDiffEntry {
                field: field.clone(),
                status: "unknown_observed_field".into(),
                expected: approved.get(field).cloned(),
                observed: observed.get(field).cloned(),
            });
        }
    }

    for field in CONFIG_DRIFT_MANIFEST_FIELDS {
        let expected = approved.get(*field);
        let actual = observed.get(*field);

        diffs.extend(value_problem(field, expected, "approved"));
        diffs.extend(value_problem(field, actual, "observed"));

        match (expected, actual) {
            (Some(left), Some(right)) if !values_match(left, right) => diffs.push(DriftDiffEntry {
                field: (*field).into(),
                status: "drift".into(),
                expected: Some(left.clone()),
                observed: Some(right.clone()),
            }),
            (Some(left), None) => diffs.push(DriftDiffEntry {
                field: (*field).into(),
                status: "missing_observed_field".into(),
                expected: Some(left.clone()),
                observed: None,
            }),
            (None, Some(right)) => diffs.push(DriftDiffEntry {
                field: (*field).into(),
                status: "unexpected_observed_field".into(),
                expected: None,
                observed: Some(right.clone()),
            }),
            // A field in neither manifest was not checked at all, so it cannot count as a match.
            (None, None) => diffs.push(DriftDiffEntry {
                field: (*field).into(),
                status: "missing_in_both_manifests".into(),
                expected: None,
                observed: None,
            }),
            _ => {}
        }
    }

    diffs.sort_by(|left, right| left.field.cmp(&right.field).then(left.status.cmp(&right.status)));

    let status = if diffs.is_empty() {
        STATUS_OK
    } else if diffs.iter().any(|entry| INCOMPLETE_STATUSES.contains(&entry.status.as_str())) {
        STATUS_INCOMPLETE
    } else {
        STATUS_DRIFTED
    };

    Ok(DriftReport { status: status.into(), diffs })
}

/// Scans the raw JSON text for a key that appears more than once at the top
/// level of the manifest object. `serde_json::Value` cannot represent this:
/// its object map holds one value per key, so a naive parse silently keeps
/// whichever occurrence came last while an operator reading the file could
/// easily believe the first (or any) occurrence is the one in effect. Only
/// the top level is checked because every `CONFIG_DRIFT_MANIFEST_FIELDS`
/// entry is a flat scalar field; manifests have no nested objects.
fn find_duplicate_top_level_key(raw: &str) -> Option<String> {
    let mut depth: i32 = 0;
    let mut seen: BTreeSet<String> = BTreeSet::new();
    let mut chars = raw.char_indices().peekable();

    while let Some((i, c)) = chars.next() {
        match c {
            '"' => {
                let start = i + 1;
                let mut end = start;
                let mut escaped = false;
                while let Some(&(j, cc)) = chars.peek() {
                    if escaped {
                        escaped = false;
                        chars.next();
                        end = j + cc.len_utf8();
                        continue;
                    }
                    if cc == '\\' {
                        escaped = true;
                        chars.next();
                        end = j + cc.len_utf8();
                        continue;
                    }
                    if cc == '"' {
                        chars.next();
                        break;
                    }
                    chars.next();
                    end = j + cc.len_utf8();
                }

                if depth == 1 {
                    let mut lookahead = chars.clone();
                    let mut is_key = false;
                    while let Some(&(_, nc)) = lookahead.peek() {
                        if nc.is_whitespace() {
                            lookahead.next();
                            continue;
                        }
                        is_key = nc == ':';
                        break;
                    }
                    if is_key {
                        let key = raw[start..end].replace("\\\"", "\"").replace("\\\\", "\\");
                        if !seen.insert(key.clone()) {
                            return Some(key);
                        }
                    }
                }
            }
            '{' | '[' => depth += 1,
            '}' | ']' => depth -= 1,
            _ => {}
        }
    }

    None
}

pub fn parse_manifest_json(raw: &str) -> Result<Value> {
    if let Some(key) = find_duplicate_top_level_key(raw) {
        bail!("manifest contains duplicate configuration key '{key}'");
    }
    let value: Value = serde_json::from_str(raw)?;
    if !value.is_object() {
        bail!("manifest must be a JSON object");
    }
    Ok(value)
}

pub fn recommended_manifest_template() -> Value {
    let mut map = Map::new();
    for field in CONFIG_DRIFT_MANIFEST_FIELDS {
        map.insert((*field).into(), Value::Null);
    }
    Value::Object(map)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn build_manifest(entries: &[(&str, Value)]) -> Value {
        let mut map = Map::new();
        for (key, value) in entries {
            map.insert((*key).into(), value.clone());
        }
        Value::Object(map)
    }

    #[test]
    fn equivalent_maps_in_different_orders_produce_identical_reports() {
        let approved_a = build_manifest(&[
            ("alpha", json!(1)),
            ("beta", json!(2)),
            ("gamma", json!(3)),
            ("delta", json!(4)),
        ]);
        let approved_b = build_manifest(&[
            ("delta", json!(4)),
            ("gamma", json!(3)),
            ("beta", json!(2)),
            ("alpha", json!(1)),
        ]);

        let observed_a = build_manifest(&[
            ("alpha", json!(10)),
            ("beta", json!(20)),
            ("gamma", json!(30)),
            ("delta", json!(40)),
        ]);
        let observed_b = build_manifest(&[
            ("gamma", json!(30)),
            ("alpha", json!(10)),
            ("delta", json!(40)),
            ("beta", json!(20)),
        ]);

        let report_a = compare_config_manifests(&approved_a, &observed_a).unwrap();
        let report_b = compare_config_manifests(&approved_b, &observed_b).unwrap();

        let serialized_a = serde_json::to_string(&report_a).unwrap();
        let serialized_b = serde_json::to_string(&report_b).unwrap();

        assert_eq!(serialized_a, serialized_b);
        assert_eq!(report_a, report_b);
    }

    #[test]
    fn differing_states_still_report_expected_differences() {
        let approved = build_manifest(&[("alpha", json!(1)), ("beta", json!(2))]);
        let observed = build_manifest(&[("alpha", json!(1)), ("beta", json!(99))]);

        let report = compare_config_manifests(&approved, &observed).unwrap();

        assert_eq!(report.status, "drifted");
        assert_eq!(report.diffs.len(), 1);
        assert_eq!(report.diffs[0].field, "beta");
        assert_eq!(report.diffs[0].status, "drift");
        assert_eq!(report.diffs[0].expected, Some(json!(2)));
        assert_eq!(report.diffs[0].observed, Some(json!(99)));
    }

    #[test]
    fn parse_manifest_json_rejects_duplicate_top_level_key() {
        let raw = r#"{"alpha": 1, "beta": 2, "alpha": 3}"#;
        let err = parse_manifest_json(raw).unwrap_err();
        assert!(err.to_string().contains("alpha"));
    }

    #[test]
    fn parse_manifest_json_accepts_unique_keys() {
        let raw = r#"{"alpha": 1, "beta": 2}"#;
        let value = parse_manifest_json(raw).unwrap();
        assert_eq!(value["alpha"], json!(1));
        assert_eq!(value["beta"], json!(2));
    }

    #[test]
    fn parse_manifest_json_ignores_nested_key_repetition() {
        // A key name repeated inside a nested object/array is not a
        // top-level ambiguity and must not be rejected.
        let raw = r#"{"alpha": {"alpha": 1}, "beta": [{"alpha": 2}]}"#;
        assert!(parse_manifest_json(raw).is_ok());
    }

    #[test]
    fn digit_string_and_equal_json_number_do_not_drift() {
        let approved = build_manifest(&[("alpha", json!("42")), ("beta", json!(2))]);
        let observed = build_manifest(&[("alpha", json!(42)), ("beta", json!("2"))]);

        let report = compare_config_manifests(&approved, &observed).unwrap();

        assert_eq!(report.status, "ok");
        assert!(report.diffs.is_empty());
    }

    #[test]
    fn digit_string_and_different_json_number_still_drift() {
        let approved = build_manifest(&[("alpha", json!("42"))]);
        let observed = build_manifest(&[("alpha", json!(43))]);

        let report = compare_config_manifests(&approved, &observed).unwrap();

        assert_eq!(report.status, "drifted");
        assert_eq!(report.diffs.len(), 1);
        assert_eq!(report.diffs[0].status, "drift");
    }
}
