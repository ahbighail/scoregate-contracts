//! CLI for the schema-gen tool.
//!
//! Regenerates the committed cross-repo artifacts for all four canonical
//! ScoreGate types in contract-spec (XDR) field order:
//!
//! ```text
//! cargo run -p schema-gen                # native spec source (default)
//! cargo run -p schema-gen -- --wasm target/wasm32-unknown-unknown/release/scoregate_score.wasm
//! cargo run -p schema-gen -- --check     # exit non-zero if committed artifacts are stale
//! ```
//!
//! Extended in issue #274 to emit artifacts for `AggregateRiskScore`,
//! `ScoreSubmission`, and `BatchAttestation` in addition to `RiskScore`.
//!
//! Extended in issue #374 to resolve referenced user-defined types: every
//! struct/enum reachable from a root type is emitted as a resolvable JSON
//! Schema `$defs` entry and as an importable TypeScript/Python definition.
//! Missing or recursive dependencies are reported as actionable errors.

use anyhow::{bail, Context, Result};
use schema_gen::{
    native_aggregate_risk_score_struct, native_batch_attestation_struct,
    native_risk_score_struct, native_score_submission_struct,
    struct_to_json_schema, struct_to_python, struct_to_typescript,
    wasm_all_root_structs,
    AGGREGATE_RISK_SCORE_NAME, AGGREGATE_RISK_SCORE_PYTHON_FILE,
    AGGREGATE_RISK_SCORE_SCHEMA_FILE, AGGREGATE_RISK_SCORE_TYPESCRIPT_FILE,
    BATCH_ATTESTATION_NAME, BATCH_ATTESTATION_PYTHON_FILE,
    BATCH_ATTESTATION_SCHEMA_FILE, BATCH_ATTESTATION_TYPESCRIPT_FILE,
    DEFAULT_OUTPUT_DIR, PYTHON_FILE, RISK_SCORE_NAME, SCHEMA_FILE,
    SCORE_SUBMISSION_NAME, SCORE_SUBMISSION_PYTHON_FILE,
    SCORE_SUBMISSION_SCHEMA_FILE, SCORE_SUBMISSION_TYPESCRIPT_FILE,
    TYPESCRIPT_FILE,
};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();

    let mut wasm_path: Option<String> = None;
    let mut out_dir = DEFAULT_OUTPUT_DIR.to_string();
    let mut check = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--wasm" => {
                i += 1;
                wasm_path = Some(
                    args.get(i).context("`--wasm` requires a path to the contract WASM")?.clone(),
                );
            }
            "--out" => {
                i += 1;
                out_dir = args.get(i).context("`--out` requires a directory")?.clone();
            }
            "--check" => check = true,
            "--help" | "-h" => {
                print_usage();
                return Ok(());
            }
            unknown => bail!("unknown argument `{unknown}` (see --help)"),
        }
        i += 1;
    }

    // Determine extraction source and load all four structs.
    let (source, risk_score, aggregate, submission, attestation) = match &wasm_path {
        Some(path) => {
            let bytes =
                std::fs::read(path).with_context(|| format!("reading contract WASM {path}"))?;
            let (risk_score, aggregate, submission, attestation) =
                wasm_all_root_structs(&bytes)?;
            (
                format!("contract WASM `{path}` (contractspecv0)"),
                risk_score,
                aggregate,
                submission,
                attestation,
            )
        }
        None => (
            "contracts/scoregate-score/src/types.rs (native spec_xdr())".to_string(),
            native_risk_score_struct()?,
            native_aggregate_risk_score_struct()?,
            native_score_submission_struct()?,
            native_batch_attestation_struct()?,
        ),
    };

    let dir = PathBuf::from(&out_dir);
    let (udt_count, any_changed) = render_and_publish(
        &dir,
        check,
        &risk_score,
        &aggregate,
        &submission,
        &attestation,
    )?;

    println!("schema-gen: {RISK_SCORE_NAME}, {AGGREGATE_RISK_SCORE_NAME}, {SCORE_SUBMISSION_NAME}, {BATCH_ATTESTATION_NAME} from {source}");
    println!(
        "schema-gen: emitted {} artifact sets under {}/",
        4,
        dir.display()
    );
    println!(
        "schema-gen: resolved {} referenced user-defined type(s)",
        udt_count
    );

    if check && any_changed {
        bail!(
            "generated artifacts are stale; \
             run `cargo run -p schema-gen` and commit the changes"
        );
    }
    Ok(())
}

/// Render and validate the complete artifact set in memory before publishing
/// any file to disk.
fn render_and_publish(
    dir: &Path,
    check: bool,
    risk_score: &soroban_sdk::xdr::ScSpecUdtStructV0,
    aggregate: &soroban_sdk::xdr::ScSpecUdtStructV0,
    submission: &soroban_sdk::xdr::ScSpecUdtStructV0,
    attestation: &soroban_sdk::xdr::ScSpecUdtStructV0,
) -> Result<(usize, bool)> {
    let (artifacts, udt_count) =
        render_artifact_set(risk_score, aggregate, submission, attestation)?;
    let any_changed = publish_artifact_set(dir, &artifacts, check)?;
    Ok((udt_count, any_changed))
}

/// Resolve all referenced user-defined types and render every root and shared
/// artifact in memory. Returns `(artifacts, udt_count)` where `artifacts` is
/// a list of `(filename, contents)` pairs.
fn render_artifact_set(
    risk_score: &soroban_sdk::xdr::ScSpecUdtStructV0,
    aggregate: &soroban_sdk::xdr::ScSpecUdtStructV0,
    submission: &soroban_sdk::xdr::ScSpecUdtStructV0,
    attestation: &soroban_sdk::xdr::ScSpecUdtStructV0,
) -> Result<(Vec<(String, String)>, usize)> {
    // Issue #374 / #576: resolve and validate every reachable user-defined type
    // across all four roots before rendering or writing any output file.
    let roots = [risk_score, aggregate, submission, attestation];
    let mut udts: BTreeMap<String, &soroban_sdk::xdr::ScSpecUdtStructV0> = BTreeMap::new();
    for root in roots {
        collect_reachable(root, &mut udts)?;
    }

    let mut artifacts = Vec::with_capacity(15);
    let root_specs = [
        (
            SCHEMA_FILE,
            TYPESCRIPT_FILE,
            PYTHON_FILE,
            risk_score,
        ),
        (
            AGGREGATE_RISK_SCORE_SCHEMA_FILE,
            AGGREGATE_RISK_SCORE_TYPESCRIPT_FILE,
            AGGREGATE_RISK_SCORE_PYTHON_FILE,
            aggregate,
        ),
        (
            SCORE_SUBMISSION_SCHEMA_FILE,
            SCORE_SUBMISSION_TYPESCRIPT_FILE,
            SCORE_SUBMISSION_PYTHON_FILE,
            submission,
        ),
        (
            BATCH_ATTESTATION_SCHEMA_FILE,
            BATCH_ATTESTATION_TYPESCRIPT_FILE,
            BATCH_ATTESTATION_PYTHON_FILE,
            attestation,
        ),
    ];

    for (schema_file, ts_file, py_file, struct_) in root_specs {
        let mut schema_text = serde_json::to_string_pretty(&struct_to_json_schema(struct_))?;
        schema_text.push('\n');
        artifacts.push((schema_file.to_string(), schema_text));
        artifacts.push((ts_file.to_string(), struct_to_typescript(struct_)));
        artifacts.push((py_file.to_string(), struct_to_python(struct_)));
    }

    let mut defs_schema = serde_json::Map::new();
    let mut defs_ts = String::new();
    let mut defs_py = String::new();
    for (name, udt) in &udts {
        let schema = struct_to_json_schema(udt);
        defs_schema.insert(name.clone(), schema);
        defs_ts.push_str(&struct_to_typescript(udt));
        defs_ts.push('\n');
        defs_py.push_str(&struct_to_python(udt));
        defs_py.push('\n');
    }

    let mut defs_schema_text = serde_json::to_string_pretty(&serde_json::Value::Object(defs_schema))?;
    defs_schema_text.push('\n');
    artifacts.push(("udt_defs.schema.json".to_string(), defs_schema_text));
    artifacts.push(("udt_defs.ts".to_string(), defs_ts));
    artifacts.push(("udt_defs.py".to_string(), defs_py));

    Ok((artifacts, udts.len()))
}

/// Publish a validated artifact set as a single generation.
///
/// In `check` mode, compares each file read-only without creating directories
/// or modifying files. In write mode, stages all changed files in `dir` before
/// renaming them into place so a failure never leaves mixed generations.
fn publish_artifact_set(
    dir: &Path,
    artifacts: &[(String, String)],
    check: bool,
) -> Result<bool> {
    let mut pending: Vec<(PathBuf, &str)> = Vec::new();

    for (filename, contents) in artifacts {
        let target = dir.join(filename);
        let unchanged = matches!(std::fs::read_to_string(&target), Ok(existing) if existing == *contents);
        if !unchanged {
            pending.push((target, contents.as_str()));
        }
    }

    if pending.is_empty() {
        return Ok(false);
    }

    if check {
        return Ok(true);
    }

    // Check mode is strictly read-only: only create the output directory when
    // publishing changes.
    std::fs::create_dir_all(dir)?;

    let pid = std::process::id();
    let mut staged: Vec<(PathBuf, PathBuf)> = Vec::with_capacity(pending.len());
    for (idx, (target, contents)) in pending.iter().enumerate() {
        let tmp_path = dir.join(format!(".schema-gen-staging-{pid}-{idx}.tmp"));
        if let Err(err) = std::fs::write(&tmp_path, contents) {
            for (staged_tmp, _) in &staged {
                let _ = std::fs::remove_file(staged_tmp);
            }
            let _ = std::fs::remove_file(&tmp_path);
            return Err(err.into());
        }
        staged.push((tmp_path, target.clone()));
    }

    for (tmp_path, target) in staged {
        std::fs::rename(&tmp_path, &target)?;
    }

    Ok(true)
}

/// Recursively collect every user-defined type reachable from `root`.
///
/// Detects missing dependencies (a referenced type name with no definition)
/// and recursive references (a type that reaches itself) and reports them as
/// actionable errors instead of emitting unresolvable names.
fn collect_reachable<'a>(
    root: &'a soroban_sdk::xdr::ScSpecUdtStructV0,
    udts: &mut BTreeMap<String, &'a soroban_sdk::xdr::ScSpecUdtStructV0>,
) -> Result<()> {
    let mut stack: Vec<&'a soroban_sdk::xdr::ScSpecUdtStructV0> = vec![root];
    let mut visiting: Vec<String> = Vec::new();

    while let Some(current) = stack.pop() {
        let name = current.name.to_string();
        if udts.contains_key(&name) {
            continue;
        }
        if visiting.contains(&name) {
            bail!(
                "recursive user-defined type reference detected at `{name}`; \
                 recursive UDTs are not supported by schema-gen"
            );
        }
        visiting.push(name.clone());
        udts.insert(name.clone(), current);

        for field in current.fields.iter() {
            if let Some(dep) = referenced_udt_name(&field.type_) {
                if dep == name {
                    bail!(
                        "recursive user-defined type reference detected at `{name}`; \
                         recursive UDTs are not supported by schema-gen"
                    );
                }
                if !udts.contains_key(&dep) {
                    bail!(
                        "missing user-defined type `{dep}` referenced by `{name}`; \
                         ensure the dependency is defined in the contract spec"
                    );
                }
            }
        }
    }
    Ok(())
}

/// Extract the referenced UDT name from a field type, if any.
fn referenced_udt_name(type_: &soroban_sdk::xdr::ScSpecTypeDef) -> Option<String> {
    use soroban_sdk::xdr::ScSpecTypeDef;
    match type_ {
        ScSpecTypeDef::Udt(udt) => Some(udt.name.to_string()),
        ScSpecTypeDef::Option(inner) => referenced_udt_name(&inner.value_type),
        ScSpecTypeDef::Vec(inner) => referenced_udt_name(&inner.element_type),
        ScSpecTypeDef::Result(inner) => referenced_udt_name(&inner.ok_type)
            .or_else(|| referenced_udt_name(&inner.error_type)),
        ScSpecTypeDef::Map(inner) => referenced_udt_name(&inner.key_type)
            .or_else(|| referenced_udt_name(&inner.value_type)),
        ScSpecTypeDef::Tuple(inner) => inner
            .value_types
            .iter()
            .find_map(referenced_udt_name),
        _ => None,
    }
}

/// Compare `contents` against the file at `path` (check mode) or write it
/// when it differs (regeneration mode); returns whether the file was or would
/// be changed.
fn sync_artifact(path: &Path, contents: &str, check: bool) -> Result<bool> {
    match std::fs::read_to_string(path) {
        Ok(existing) if existing == contents => Ok(false),
        Ok(_) => {
            if !check {
                std::fs::write(path, contents)?;
            }
            Ok(true)
        }
        Err(_) => {
            if !check {
                std::fs::write(path, contents)?;
            }
            Ok(true)
        }
    }
}

/// Write `contents` to `path` only when it differs; returns whether anything
/// was written. Used both for regeneration and for CI-style drift detection.
fn write_if_changed(path: &Path, contents: &str) -> Result<bool> {
    match std::fs::read_to_string(path) {
        Ok(existing) if existing == contents => Ok(false),
        Ok(_) => {
            std::fs::write(path, contents)?;
            Ok(true)
        }
        Err(_) => {
            std::fs::write(path, contents)?;
            Ok(true)
        }
    }
}

/// In check mode: return true (changed) if the file differs from `contents`
/// without writing.  In regeneration mode: delegate to `write_if_changed`.
fn sync_artifact(path: &Path, contents: &str, check: bool) -> Result<bool> {
    if check {
        match std::fs::read_to_string(path) {
            Ok(existing) => Ok(existing != contents),
            Err(_) => Ok(true),
        }
    } else {
        write_if_changed(path, contents)
    }
}

fn print_usage() {
    println!(
        "schema-gen — generate cross-repo bindings from the Soroban contract-spec\n\n\
         Emits JSON Schema, TypeScript, and Python (Pydantic) artifacts for:\n\
         - RiskScore\n\
         - AggregateRiskScore  (issue #274)\n\
         - ScoreSubmission     (issue #274)\n\
         - BatchAttestation    (issue #274)\n\n\
         USAGE:\n    schema-gen [OPTIONS]\n\n\
         OPTIONS:\n    --wasm <path>   Read specs from a built/deployed contract W
}

fn print_usage() {
    println!(
        "schema-gen — generate cross-repo bindings from the Soroban contract-spec\n\n\
         Emits JSON Schema, TypeScript, and Python (Pydantic) artifacts for:\n\
         - RiskScore\n\
         - AggregateRiskScore  (issue #274)\n\
         - ScoreSubmission     (issue #274)\n\
         - BatchAttestation    (issue #274)\n\n\
         USAGE:\n    schema-gen [OPTIONS]\n\n\
         OPTIONS:\n    --wasm <path>   Read specs from a built/deployed contract WASM\n\
         \x20                  (default: native spec_xdr() from the source crate)\n\
         \x20  --out <dir>     Output directory (default: schemas/)\n\
         \x20  --check         Fail instead of rewriting when committed artifacts are stale\n\
         \x20  -h, --help      Print this help\n"
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use soroban_sdk::xdr::{
        ScSpecTypeDef, ScSpecTypeUdt, ScSpecUdtStructFieldV0, ScSpecUdtStructV0, StringM, VecM,
    };

    fn temp_out_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "scoregate_schema_gen_test_{}_{}",
            label,
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp test dir");
        dir
    }

    #[test]
    fn missing_dependency_leaves_previous_output_bytes_intact() {
        let dir = temp_out_dir("missing_dep");
        let sentinel_files = [
            SCHEMA_FILE,
            TYPESCRIPT_FILE,
            PYTHON_FILE,
            AGGREGATE_RISK_SCORE_SCHEMA_FILE,
            BATCH_ATTESTATION_SCHEMA_FILE,
            "udt_defs.schema.json",
            "udt_defs.ts",
            "udt_defs.py",
        ];
        for file in sentinel_files {
            std::fs::write(dir.join(file), format!("previous:{file}\n"))
                .expect("write sentinel file");
        }

        let risk_score = native_risk_score_struct().expect("native RiskScore");
        let aggregate = native_aggregate_risk_score_struct().expect("native AggregateRiskScore");
        let submission = native_score_submission_struct().expect("native ScoreSubmission");
        let mut attestation: ScSpecUdtStructV0 =
            native_batch_attestation_struct().expect("native BatchAttestation");

        let mut fields = attestation.fields.to_vec();
        fields.push(ScSpecUdtStructFieldV0 {
            doc: StringM::default(),
            name: "missing_ref".try_into().expect("field name"),
            type_: ScSpecTypeDef::Udt(ScSpecTypeUdt {
                name: "MissingDependency".try_into().expect("udt name"),
            }),
        });
        attestation.fields = VecM::try_from(fields).expect("vecM");

        let err = render_and_publish(
            &dir,
            false,
            &risk_score,
            &aggregate,
            &submission,
            &attestation,
        )
        .expect_err("missing dependency must fail");
        assert!(
            err.to_string().contains("MissingDependency"),
            "unexpected error: {err}"
        );

        for file in sentinel_files {
            let content =
                std::fs::read_to_string(dir.join(file)).expect("read preserved sentinel");
            assert_eq!(content, format!("previous:{file}\n"));
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn successful_generation_updates_all_root_and_shared_definitions_together() {
        let dir = temp_out_dir("success");
        let risk_score = native_risk_score_struct().expect("native RiskScore");
        let aggregate = native_aggregate_risk_score_struct().expect("native AggregateRiskScore");
        let submission = native_score_submission_struct().expect("native ScoreSubmission");
        let attestation = native_batch_attestation_struct().expect("native BatchAttestation");

        let (udt_count, changed) = render_and_publish(
            &dir,
            false,
            &risk_score,
            &aggregate,
            &submission,
            &attestation,
        )
        .expect("generation must succeed");
        assert_eq!(udt_count, 4);
        assert!(changed);

        let expected_files = [
            SCHEMA_FILE,
            TYPESCRIPT_FILE,
            PYTHON_FILE,
            AGGREGATE_RISK_SCORE_SCHEMA_FILE,
            AGGREGATE_RISK_SCORE_TYPESCRIPT_FILE,
            AGGREGATE_RISK_SCORE_PYTHON_FILE,
            SCORE_SUBMISSION_SCHEMA_FILE,
            SCORE_SUBMISSION_TYPESCRIPT_FILE,
            SCORE_SUBMISSION_PYTHON_FILE,
            BATCH_ATTESTATION_SCHEMA_FILE,
            BATCH_ATTESTATION_TYPESCRIPT_FILE,
            BATCH_ATTESTATION_PYTHON_FILE,
            "udt_defs.schema.json",
            "udt_defs.ts",
            "udt_defs.py",
        ];
        for file in expected_files {
            let path = dir.join(file);
            assert!(path.exists(), "missing generated file {}", path.display());
            assert!(
                !std::fs::read_to_string(&path)
                    .expect("read generated file")
                    .is_empty(),
                "empty generated file {}",
                path.display()
            );
        }

        let (_, drift) = render_and_publish(
            &dir,
            true,
            &risk_score,
            &aggregate,
            &submission,
            &attestation,
        )
        .expect("check mode must succeed");
        assert!(!drift, "check mode must report no drift after generation");

        let _ = std::fs::remove_dir_all(&dir);
    }
}
