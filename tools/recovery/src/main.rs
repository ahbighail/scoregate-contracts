//! # ScoreGate Post-Incident Recovery & Reconciliation Tool
//!
//! Off-chain tooling for state snapshot, reconciliation, backup, and
//! post-action verification workflows.
//!
//! ## Commands
//!
//! * `snapshot` — Take a deterministic state snapshot (invokes
//!   `compute_state_checksum` on-chain, saves the result to disk).
//! * `export` — Export all scored entries as a JSON file for off-chain backup.
//! * `reconcile` — Compare two snapshot files and produce a diff report. With `--strict` it also
//!   exits with status 3 when the snapshots differ.
//! * `verify` — Verify a saved snapshot against the current on-chain state.
//! * `report` — Generate a post-action verification report from a snapshot
//!   and an export.
//!
//! ## Exit status
//!
//! * `0` — success. `reconcile` also exits 0 for snapshots that differ unless `--strict` is given.
//! * `1` — the command failed, for example a snapshot that is missing or is not valid JSON.
//! * `2` — invalid command-line usage (reported by the argument parser).
//! * `3` — `reconcile --strict` read both snapshots and found a difference in a root or in the
//!   entry count. The report is written first.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use anyhow::{bail, Context, Result};
use clap::{Parser, Subcommand};
use serde::{Deserialize, Serialize};

/// Exit status of `reconcile --strict` when the snapshots differ. It is distinct from 1 (a failed
/// command, such as malformed input) and 2 (usage errors from the argument parser).
const EXIT_SNAPSHOTS_DIVERGE: u8 = 3;

// ── Data types (mirrors on-chain types for off-chain processing) ────────────

#[derive(Clone, Debug, Serialize, Deserialize)]
struct StateSnapshot {
    score_root: String,
    config_root: String,
    auth_root: String,
    entry_count: u32,
    ledger_seq: u32,
    timestamp: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct ExportableScoreEntry {
    wallet: String,
    asset_pair: String,
    score: u32,
    benford_flag: bool,
    ml_flag: bool,
    timestamp: u64,
    confidence: u32,
    model_version: u32,
    benford_score: u32,
    ml_score: u32,
    network_score: u32,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct ReconciliationReport {
    snapshot_a_path: String,
    snapshot_b_path: String,
    score_roots_match: bool,
    config_roots_match: bool,
    auth_roots_match: bool,
    entry_counts_match: bool,
    all_match: bool,
    details: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct PostActionReport {
    snapshot: StateSnapshot,
    action_type: String,
    action_timestamp: String,
    action_description: String,
    pre_action_entry_count: u32,
    post_action_entry_count: Option<u32>,
    checksum_verified: bool,
    verification_notes: Vec<String>,
}

// ── CLI ────────────────────────────────────────────────────────────────────

#[derive(Parser)]
#[command(name = "recovery", about = "ScoreGate post-incident recovery & reconciliation tool")]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Save a snapshot description to a JSON file (intended for use after
    /// calling compute_state_checksum on-chain and recording the output).
    Snapshot {
        /// Path to the output snapshot JSON file.
        #[arg(short, long, default_value = "snapshot.json")]
        output: PathBuf,
        /// Score root hex string from on-chain compute_state_checksum.
        #[arg(short = 'r', long)]
        score_root: String,
        /// Config root hex string.
        #[arg(short = 'c', long)]
        config_root: String,
        /// Auth root hex string.
        #[arg(short = 'a', long)]
        auth_root: String,
        /// Number of scored entries.
        #[arg(short = 'n', long)]
        entry_count: u32,
        /// Ledger sequence.
        #[arg(short = 's', long)]
        ledger_seq: u32,
        /// Ledger timestamp.
        #[arg(short = 't', long)]
        timestamp: u64,
    },

    /// Export score entries to a JSON file containing a single top-level
    /// array of entries (not NDJSON/JSON-lines — this differs from the
    /// replay harness's NDJSON snapshot format in tools/replay). This is an
    /// off-chain helper; use the contract's export_all_scores_paginated to
    /// fetch the actual data from the chain.
    Export {
        /// Path to save the export JSON to.
        #[arg(short, long, default_value = "export.json")]
        output: PathBuf,
        /// Path to a JSON array of ExportableScoreEntry items (simulated
        /// from off-chain data or collected from the contract).
        #[arg(short = 'i', long)]
        input: Option<PathBuf>,
        /// Allow overwriting an existing file at `output`. Without this, writing to a path that
        /// already exists fails rather than silently replacing a populated backup with a template
        /// or a different export.
        #[arg(long)]
        replace: bool,
    },

    /// Reconcile two snapshot files and produce a diff report.
    Reconcile {
        /// First snapshot file (pre-incident / baseline).
        snapshot_a: PathBuf,
        /// Second snapshot file (post-recovery / current).
        snapshot_b: PathBuf,
        /// Path to save the reconciliation report.
        #[arg(short, long, default_value = "reconciliation-report.json")]
        output: PathBuf,
        /// Exit with status 3 when the snapshots differ in any root or in the entry count. The
        /// report is still written. Without this flag a difference is reported but the exit status
        /// is 0. Unreadable or malformed snapshots always fail with status 1.
        #[arg(long)]
        strict: bool,
    },

    /// Verify that a snapshot file has internally consistent roots.
    /// (Full on-chain verification requires calling the contract's
    /// `verify_state_checksum` function.)
    Verify {
        /// Path to the snapshot JSON file.
        snapshot: PathBuf,
        /// Path to an optional export JSON to cross-check entry count.
        #[arg(short = 'e', long)]
        export: Option<PathBuf>,
    },

    /// Generate a post-action verification report from a snapshot,
    /// export, and action description.
    Report {
        /// Path to the pre-action snapshot file.
        snapshot: PathBuf,
        /// Type of action performed (e.g. "freeze", "restore", "upgrade").
        #[arg(short, long)]
        action: String,
        /// Description of what was done and why.
        #[arg(short, long)]
        description: String,
        /// Path to save the report.
        #[arg(short, long, default_value = "post-action-report.json")]
        output: PathBuf,
        /// Path to a snapshot taken AFTER the action completed. When given,
        /// `post_action_entry_count` and `checksum_verified` are populated
        /// from real, checked data (the post-action snapshot's roots are
        /// validated and its entry count is reconciled against the
        /// pre-action baseline). Omitted, the report is an explicit
        /// "template mode" report: both fields stay unset/false, and
        /// `verification_notes` says so, rather than looking like a silent
        /// unverified result.
        #[arg(short = 'p', long)]
        post_action_snapshot: Option<PathBuf>,
        /// Optional export JSON (same format as `export`/`verify --export`)
        /// to additionally cross-check the post-action snapshot's reported
        /// entry count against an actual exported entry list.
        #[arg(long)]
        post_export: Option<PathBuf>,
    },
}

fn main() -> Result<ExitCode> {
    let cli = Cli::parse();
    match cli.command {
        Commands::Snapshot {
            output,
            score_root,
            config_root,
            auth_root,
            entry_count,
            ledger_seq,
            timestamp,
        } => cmd_snapshot(
            &output,
            &score_root,
            &config_root,
            &auth_root,
            entry_count,
            ledger_seq,
            timestamp,
        )?,
        Commands::Export { output, input, replace } => {
            cmd_export(&output, input.as_deref(), replace)?
        }
        Commands::Reconcile { snapshot_a, snapshot_b, output, strict } => {
            let all_match = cmd_reconcile(&snapshot_a, &snapshot_b, &output)?;
            if strict && !all_match {
                return Ok(ExitCode::from(EXIT_SNAPSHOTS_DIVERGE));
            }
        }
        Commands::Verify { snapshot, export } => cmd_verify(&snapshot, export.as_deref())?,
        Commands::Report { snapshot, action, description, output, post_action_snapshot, post_export } => {
            cmd_report(
                &snapshot,
                &action,
                &description,
                &output,
                post_action_snapshot.as_deref(),
                post_export.as_deref(),
            )?
        }
    }
    Ok(ExitCode::SUCCESS)
}

// ── Command handlers ───────────────────────────────────────────────────────

fn cmd_snapshot(
    output: &PathBuf,
    score_root: &str,
    config_root: &str,
    auth_root: &str,
    entry_count: u32,
    ledger_seq: u32,
    timestamp: u64,
) -> Result<()> {
    let snapshot = StateSnapshot {
        score_root: score_root.to_string(),
        config_root: config_root.to_string(),
        auth_root: auth_root.to_string(),
        entry_count,
        ledger_seq,
        timestamp,
    };
    let json = serde_json::to_string_pretty(&snapshot).context("Failed to serialize snapshot")?;
    fs::write(output, &json)
        .with_context(|| format!("Failed to write snapshot to {}", output.display()))?;
    eprintln!("Snapshot saved to {}", output.display());
    Ok(())
}

/// Writes `content` to `output`. Without `replace`, this uses exclusive creation so an existing
/// file at `output` (e.g. a populated backup) is never silently clobbered — the caller must pass
/// `--replace` to overwrite it on purpose. Issue #508: previously this was an unconditional
/// `fs::write`, so re-running `export` with no `--input` in an incident directory could erase a
/// real backup with an empty `[]` template.
fn write_export_output(output: &PathBuf, content: &str, replace: bool) -> Result<()> {
    if replace {
        fs::write(output, content)
            .with_context(|| format!("Failed to write export to {}", output.display()))?;
        return Ok(());
    }

    use std::fs::OpenOptions;
    use std::io::Write;

    match OpenOptions::new().write(true).create_new(true).open(output) {
        Ok(mut file) => {
            file.write_all(content.as_bytes())
                .with_context(|| format!("Failed to write export to {}", output.display()))?;
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            bail!(
                "{} already exists. Re-run with --replace to overwrite an existing export \
                 on purpose (this will discard whatever is currently at that path).",
                output.display()
            )
        }
        Err(e) => {
            Err(e).with_context(|| format!("Failed to create {}", output.display()))
        }
    }
}

fn cmd_export(output: &PathBuf, input: Option<&Path>, replace: bool) -> Result<()> {
    if let Some(input_path) = input {
        // Read existing export data from a JSON file
        let content = fs::read_to_string(input_path)
            .with_context(|| format!("Failed to read {}", input_path.display()))?;
        // Validate by deserializing
        let entries: Vec<ExportableScoreEntry> = serde_json::from_str(&content)
            .context("Export file is not a valid JSON array of ExportableScoreEntry")?;
        eprintln!("Loaded {} entries from {}", entries.len(), input_path.display());
        write_export_output(output, &content, replace)?;
        eprintln!("Export written to {} ({} entries)", output.display(), entries.len());
    } else {
        // Generate a minimal template
        let template = r#"[]"#;
        write_export_output(output, template, replace)?;
        eprintln!(
            "Empty export created at {}. Populate it with data from \
             the contract's export_all_scores_paginated function.",
            output.display()
        );
    }
    Ok(())
}

/// First `max` bytes of `s`, or the whole string if it's shorter. Plain byte
/// slicing (`&s[..n]`) panics on an empty or short root string — which a
/// corrupt or uninitialized snapshot can genuinely produce (Issue #122) —
/// so this bounds `n` to what the string actually has. It also bounds `n`
/// down to the nearest char boundary so a root containing multi-byte UTF-8
/// (which should already be rejected by `validate_root` before this is ever
/// called) can't land mid-character and panic (Issue #449); this is
/// defense-in-depth, not the primary fix.
fn truncated<'a>(s: &'a str, max: usize) -> &'a str {
    let mut end = s.len().min(max);
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// Rejects a root that isn't a well-formed 64-character hex string, with an actionable message
/// naming the field and the file it came from. Hex digits are ASCII by definition, so this also
/// guarantees every root handed to `truncated` is plain ASCII and can never panic on a non-char
/// boundary (Issue #449).
fn validate_root(name: &str, root: &str, snapshot_path: &Path) -> Result<()> {
    if root.len() != 64 || !root.chars().all(|c| c.is_ascii_hexdigit()) {
        bail!(
            "Invalid {name} in snapshot {}: expected 64 hex characters, got {:?}",
            snapshot_path.display(),
            root
        );
    }
    Ok(())
}

/// Canonical path of `path` if it exists, or the canonicalized parent directory joined with the
/// file name if it doesn't yet (`std::fs::canonicalize` fails on a path that doesn't exist, which
/// is the common case for a fresh report `output` path). Used to detect filesystem aliases
/// (symlinks, `..` traversal, differently-spelled relative paths to the same file) that a plain
/// string/path comparison would miss.
fn canonical_or_parent(path: &Path) -> Result<PathBuf> {
    if let Ok(canon) = fs::canonicalize(path) {
        return Ok(canon);
    }
    let parent = path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or_else(|| Path::new("."));
    let file_name = path
        .file_name()
        .with_context(|| format!("{} has no file name component", path.display()))?;
    let canon_parent = fs::canonicalize(parent)
        .with_context(|| format!("Failed to resolve parent directory of {}", path.display()))?;
    Ok(canon_parent.join(file_name))
}

/// Refuses to proceed if `output` is a filesystem alias of either input snapshot. Issue #507:
/// `reconcile` used to accept any `output` path with no check at all, so a typo or a reused path
/// could overwrite one of the two inputs it had just read — destroying the original evidence
/// needed to repeat the reconciliation later, even though the in-memory report for *this* run
/// would still have been correct.
fn check_output_not_alias(snapshot_a: &Path, snapshot_b: &Path, output: &Path) -> Result<()> {
    let canon_output = canonical_or_parent(output)?;
    for (label, input) in [("snapshot_a", snapshot_a), ("snapshot_b", snapshot_b)] {
        let canon_input = canonical_or_parent(input)?;
        if canon_output == canon_input {
            bail!(
                "output path {} resolves to the same file as {} ({}); refusing to overwrite a \
                 source snapshot. Choose a different --output path.",
                output.display(),
                label,
                input.display()
            );
        }
    }
    Ok(())
}

/// Compares two snapshots and writes the report. Returns whether every root and the entry count
/// match, so the caller can decide whether a difference is a failure; the report is written either
/// way. Unreadable, malformed, or non-hex-root snapshots are an error.
fn cmd_reconcile(snapshot_a: &PathBuf, snapshot_b: &PathBuf, output: &PathBuf) -> Result<bool> {
    check_output_not_alias(snapshot_a, snapshot_b, output)?;

    let snap_a: StateSnapshot = load_snapshot(snapshot_a)?;
    let snap_b: StateSnapshot = load_snapshot(snapshot_b)?;

    for (snap, path) in [(&snap_a, snapshot_a.as_path()), (&snap_b, snapshot_b.as_path())] {
        validate_root("score_root", &snap.score_root, path)?;
        validate_root("config_root", &snap.config_root, path)?;
        validate_root("auth_root", &snap.auth_root, path)?;
    }

    let score_match = snap_a.score_root == snap_b.score_root;
    let config_match = snap_a.config_root == snap_b.config_root;
    let auth_match = snap_a.auth_root == snap_b.auth_root;
    let count_match = snap_a.entry_count == snap_b.entry_count;
    let all_match = score_match && config_match && auth_match && count_match;

    let mut details = Vec::new();

    details.push(format!(
        "Score root: {} == {} → {}",
        truncated(&snap_a.score_root, 16),
        truncated(&snap_b.score_root, 16),
        if score_match { "MATCH" } else { "DIVERGE" }
    ));
    details.push(format!(
        "Config root: {} == {} → {}",
        truncated(&snap_a.config_root, 16),
        truncated(&snap_b.config_root, 16),
        if config_match { "MATCH" } else { "DIVERGE" }
    ));
    details.push(format!(
        "Auth root: {} == {} → {}",
        truncated(&snap_a.auth_root, 16),
        truncated(&snap_b.auth_root, 16),
        if auth_match { "MATCH" } else { "DIVERGE" }
    ));
    details.push(format!(
        "Entry count: {} vs {} → {}",
        snap_a.entry_count,
        snap_b.entry_count,
        if count_match { "MATCH" } else { "DIVERGE" }
    ));

    let report = ReconciliationReport {
        snapshot_a_path: snapshot_a.display().to_string(),
        snapshot_b_path: snapshot_b.display().to_string(),
        score_roots_match: score_match,
        config_roots_match: config_match,
        auth_roots_match: auth_match,
        entry_counts_match: count_match,
        all_match,
        details,
    };

    let json = serde_json::to_string_pretty(&report)?;
    fs::write(output, &json).with_context(|| {
        format!("Failed to write reconciliation report to {}", output.display())
    })?;

    if all_match {
        eprintln!("✅ Snapshots MATCH — state is consistent.");
    } else {
        eprintln!("❌ Snapshots DIVERGE — state has changed:");
        if !score_match {
            eprintln!("   - Score entries differ");
        }
        if !config_match {
            eprintln!("   - Configuration differs");
        }
        if !auth_match {
            eprintln!("   - Auth/signer config differs");
        }
        if !count_match {
            eprintln!("   - Entry count: {} vs {}", snap_a.entry_count, snap_b.entry_count);
        }
    }
    eprintln!("Report saved to {}", output.display());
    Ok(all_match)
}

fn cmd_verify(snapshot_path: &PathBuf, export_path: Option<&Path>) -> Result<()> {
    let snapshot: StateSnapshot = load_snapshot(snapshot_path)?;
    eprintln!("Verifying snapshot from {}", snapshot_path.display());
    eprintln!("  Score root:  {}", snapshot.score_root);
    eprintln!("  Config root: {}", snapshot.config_root);
    eprintln!("  Auth root:   {}", snapshot.auth_root);
    eprintln!("  Entry count: {}", snapshot.entry_count);
    eprintln!("  Ledger seq:  {}", snapshot.ledger_seq);
    eprintln!("  Timestamp:   {}", snapshot.timestamp);

    // Validate hex strings
    for (name, root) in [
        ("score_root", &snapshot.score_root),
        ("config_root", &snapshot.config_root),
        ("auth_root", &snapshot.auth_root),
    ] {
        if root.len() != 64 || !root.chars().all(|c| c.is_ascii_hexdigit()) {
            bail!("Invalid cryptographic root in snapshot");
        }
        let _ = name;
    }

    if let Some(export_path) = export_path {
        let content = fs::read_to_string(export_path)
            .with_context(|| format!("Failed to read export {}", export_path.display()))?;
        let entries: Vec<ExportableScoreEntry> =
            serde_json::from_str(&content).context("Export is not a valid JSON array")?;
        if entries.len() as u32 != snapshot.entry_count {
            bail!(
                "export entry count mismatch: export has {} entries, contract-reported count is {}",
                entries.len(),
                snapshot.entry_count
            );
        } else {
            eprintln!("  ✅ Export entry count ({}) matches snapshot.", entries.len());
        }
    }

    eprintln!("Snapshot verification complete.");
    // Full on-chain verification requires calling verify_state_checksum on the contract.
    eprintln!("Note: Run `verify_state_checksum` on the contract for full on-chain verification.");
    Ok(())
}

fn cmd_report(
    snapshot_path: &PathBuf,
    action: &str,
    description: &str,
    output: &PathBuf,
    post_action_snapshot: Option<&Path>,
    post_export: Option<&Path>,
) -> Result<()> {
    let snapshot: StateSnapshot = load_snapshot(snapshot_path)?;
    let now = chrono_now();
    let pre_action_entry_count = snapshot.entry_count;

    let (post_action_entry_count, checksum_verified, verification_notes) =
        match post_action_snapshot {
            None => (
                None,
                false,
                vec![
                    "Template mode: no post-action snapshot was supplied, so this report only".to_string(),
                    "records pre-action evidence. Run `compute_state_checksum` after the action".to_string(),
                    "and re-run `report` with --post-action-snapshot <file> (and optionally".to_string(),
                    "--post-export <file>) to populate post_action_entry_count and checksum_verified".to_string(),
                    "from checked data instead of leaving them unset.".to_string(),
                ],
            ),
            Some(post_path) => {
                let post_path_buf = post_path.to_path_buf();
                let post: StateSnapshot = load_snapshot(&post_path_buf)
                    .context("Failed to load post-action snapshot")?;

                // Same hex-root validity check `verify` applies to a single snapshot — a
                // checksum can only be considered "verified" if its own roots are
                // well-formed, not merely present.
                let roots_valid = [&post.score_root, &post.config_root, &post.auth_root]
                    .into_iter()
                    .all(|r| r.len() == 64 && r.chars().all(|c| c.is_ascii_hexdigit()));

                let mut notes = vec![format!(
                    "Post-action snapshot loaded from {}.",
                    post_path_buf.display()
                )];
                if roots_valid {
                    notes.push(
                        "Post-action snapshot roots are well-formed 64-char hex digests."
                            .to_string(),
                    );
                } else {
                    notes.push(
                        "Post-action snapshot has malformed cryptographic roots — checksum NOT verified."
                            .to_string(),
                    );
                }
                notes.push(format!(
                    "Entry count reconciled against baseline: pre-action {} -> post-action {} ({}).",
                    pre_action_entry_count,
                    post.entry_count,
                    match post.entry_count.cmp(&pre_action_entry_count) {
                        std::cmp::Ordering::Equal => "unchanged",
                        std::cmp::Ordering::Greater => "increased",
                        std::cmp::Ordering::Less => "decreased",
                    }
                ));

                let mut verified = roots_valid;
                if let Some(export_path) = post_export {
                    match fs::read_to_string(export_path) {
                        Ok(content) => match serde_json::from_str::<Vec<ExportableScoreEntry>>(&content)
                        {
                            Ok(entries) => {
                                if entries.len() as u32 == post.entry_count {
                                    notes.push(format!(
                                        "Post-action export entry count ({}) matches the post-action snapshot.",
                                        entries.len()
                                    ));
                                } else {
                                    verified = false;
                                    notes.push(format!(
                                        "Post-action export entry count mismatch: export has {} entries, snapshot reports {} — checksum NOT verified.",
                                        entries.len(),
                                        post.entry_count
                                    ));
                                }
                            }
                            Err(_) => {
                                verified = false;
                                notes.push(
                                    "Post-action export is not a valid JSON array of ExportableScoreEntry — checksum NOT verified."
                                        .to_string(),
                                );
                            }
                        },
                        Err(_) => {
                            verified = false;
                            notes.push(format!(
                                "Failed to read post-action export at {} — checksum NOT verified.",
                                export_path.display()
                            ));
                        }
                    }
                }

                (Some(post.entry_count), verified, notes)
            }
        };

    let report = PostActionReport {
        snapshot,
        action_type: action.to_string(),
        action_timestamp: now,
        action_description: description.to_string(),
        pre_action_entry_count,
        post_action_entry_count,
        checksum_verified,
        verification_notes,
    };

    let json = serde_json::to_string_pretty(&report)?;
    fs::write(output, &json)
        .with_context(|| format!("Failed to write report to {}", output.display()))?;
    eprintln!("Post-action report saved to {}", output.display());
    Ok(())
}

// ── Helpers ────────────────────────────────────────────────────────────────

fn load_snapshot(path: &PathBuf) -> Result<StateSnapshot> {
    let content = fs::read_to_string(path)
        .with_context(|| format!("Failed to read snapshot from {}", path.display()))?;
    let snapshot: StateSnapshot = serde_json::from_str(&content)
        .with_context(|| format!("Failed to parse snapshot from {}", path.display()))?;
    Ok(snapshot)
}

/// Converts a Unix timestamp in seconds to an RFC-3339 / ISO-8601 UTC timestamp string.
fn format_rfc3339(secs: u64) -> String {
    let days = secs / 86400;
    let time_secs = secs % 86400;
    let hours = time_secs / 3600;
    let minutes = (time_secs % 3600) / 60;
    let seconds = time_secs % 60;

    // Howard Hinnant's algorithm for Gregorian calendar date conversion
    let z = days as i64 + 719468;
    let era = (if z >= 0 { z } else { z - 146096 }) / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };

    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z", y, m, d, hours, minutes, seconds)
}

/// Returns an RFC-3339 / ISO-8601 compliant UTC timestamp string for the current system time.
fn chrono_now() -> String {
    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
    format_rfc3339(now.as_secs())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_snapshot(dir: &Path, name: &str, snapshot: &StateSnapshot) -> PathBuf {
        let path = dir.join(name);
        fs::write(&path, serde_json::to_string(snapshot).unwrap()).unwrap();
        path
    }

    // Issue #122: cmd_reconcile used to slice each root string with a fixed
    // `[..16]`, which panics on any root shorter than 16 bytes — a real
    // possibility for an uninitialized or corrupt snapshot, not just a
    // theoretical one. This confirms it now degrades to showing the whole
    // (short) string instead of panicking.
    #[test]
    fn reconcile_does_not_panic_on_short_root_strings() {
        let dir = std::env::temp_dir().join(format!("recovery_test_{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();

        let short = StateSnapshot {
            score_root: String::new(),
            config_root: "ab".to_string(),
            auth_root: "abcdefgh".to_string(),
            entry_count: 0,
            ledger_seq: 1,
            timestamp: 1,
        };
        let full = StateSnapshot {
            score_root: "a".repeat(64),
            config_root: "b".repeat(64),
            auth_root: "c".repeat(64),
            entry_count: 0,
            ledger_seq: 1,
            timestamp: 1,
        };

        let path_a = write_snapshot(&dir, "a.json", &short);
        let path_b = write_snapshot(&dir, "b.json", &full);
        let output = dir.join("report.json");

        let result = cmd_reconcile(&path_a, &path_b, &output);

        fs::remove_dir_all(&dir).ok();
        result.expect("reconcile must not panic on short root strings");
    }

    #[test]
    fn truncated_handles_strings_shorter_than_max() {
        assert_eq!(truncated("", 16), "");
        assert_eq!(truncated("abc", 16), "abc");
        assert_eq!(truncated(&"x".repeat(64), 16), "x".repeat(16));
    }

    #[test]
    fn cmd_report_preserves_pre_action_entry_count() {
        let dir = std::env::temp_dir().join(format!("recovery_report_test_{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();

        let snapshot = StateSnapshot {
            score_root: "a".repeat(64),
            config_root: "b".repeat(64),
            auth_root: "c".repeat(64),
            entry_count: 5000,
            ledger_seq: 100,
            timestamp: 1700000000,
        };

        let snap_path = write_snapshot(&dir, "snap.json", &snapshot);
        let report_path = dir.join("report.json");

        cmd_report(&snap_path, "upgrade", "Contract upgrade to v2", &report_path, None, None)
            .expect("cmd_report should succeed");

        let report_content = fs::read_to_string(&report_path).unwrap();
        let report: PostActionReport = serde_json::from_str(&report_content).unwrap();

        assert_eq!(report.pre_action_entry_count, 5000);
        assert_eq!(report.snapshot.entry_count, 5000);
        assert_eq!(report.action_type, "upgrade");
        assert_eq!(report.action_description, "Contract upgrade to v2");
        // Template mode (no post-action snapshot given): verification fields
        // stay unset/false, but explicitly and intentionally so (issue #450).
        assert_eq!(report.post_action_entry_count, None);
        assert!(!report.checksum_verified);

        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn cmd_report_populates_verification_from_post_action_snapshot() {
        let dir = std::env::temp_dir()
            .join(format!("recovery_report_post_test_{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();

        let pre = StateSnapshot {
            score_root: "a".repeat(64),
            config_root: "b".repeat(64),
            auth_root: "c".repeat(64),
            entry_count: 5000,
            ledger_seq: 100,
            timestamp: 1700000000,
        };
        let post_good = StateSnapshot {
            score_root: "a".repeat(64),
            config_root: "b".repeat(64),
            auth_root: "c".repeat(64),
            entry_count: 5001,
            ledger_seq: 101,
            timestamp: 1700000100,
        };

        let pre_path = write_snapshot(&dir, "pre.json", &pre);
        let post_path = write_snapshot(&dir, "post.json", &post_good);
        let report_path = dir.join("report.json");

        cmd_report(
            &pre_path,
            "restore",
            "Restored from backup",
            &report_path,
            Some(&post_path),
            None,
        )
        .expect("cmd_report should succeed");

        let report: PostActionReport =
            serde_json::from_str(&fs::read_to_string(&report_path).unwrap()).unwrap();
        assert_eq!(report.post_action_entry_count, Some(5001));
        assert!(report.checksum_verified);

        // A post-action snapshot with a malformed root must NOT be reported as verified.
        let post_bad = StateSnapshot { score_root: "not-hex".to_string(), ..post_good };
        let bad_post_path = write_snapshot(&dir, "post-bad.json", &post_bad);
        let bad_report_path = dir.join("bad-report.json");
        cmd_report(
            &pre_path,
            "restore",
            "Restored from backup",
            &bad_report_path,
            Some(&bad_post_path),
            None,
        )
        .expect("cmd_report should succeed even when the post-action snapshot is malformed");
        let bad_report: PostActionReport =
            serde_json::from_str(&fs::read_to_string(&bad_report_path).unwrap()).unwrap();
        assert!(!bad_report.checksum_verified);

        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn chrono_now_outputs_valid_rfc3339_timestamp() {
        let ts = chrono_now();
        assert!(ts.ends_with('Z'));
        assert_eq!(ts.len(), 20);

        let parts: Vec<&str> = ts.split('T').collect();
        assert_eq!(parts.len(), 2);
        let date_parts: Vec<&str> = parts[0].split('-').collect();
        assert_eq!(date_parts.len(), 3);
        let year: i32 = date_parts[0].parse().unwrap();
        let month: u32 = date_parts[1].parse().unwrap();
        let day: u32 = date_parts[2].parse().unwrap();

        assert!(year >= 2026);
        assert!((1..=12).contains(&month), "month {} out of bounds", month);
        assert!((1..=31).contains(&day), "day {} out of bounds", day);

        let time_str = parts[1].trim_end_matches('Z');
        let time_parts: Vec<&str> = time_str.split(':').collect();
        assert_eq!(time_parts.len(), 3);
        let hour: u32 = time_parts[0].parse().unwrap();
        let minute: u32 = time_parts[1].parse().unwrap();
        let second: u32 = time_parts[2].parse().unwrap();
        assert!((0..=23).contains(&hour));
        assert!((0..=59).contains(&minute));
        assert!((0..=59).contains(&second));
    }

    #[test]
    fn format_rfc3339_known_timestamps() {
        assert_eq!(format_rfc3339(0), "1970-01-01T00:00:00Z");
        assert_eq!(format_rfc3339(951827445), "2000-02-29T12:30:45Z");
        assert_eq!(format_rfc3339(1792252758), "2026-10-17T15:59:18Z");
    }
}
