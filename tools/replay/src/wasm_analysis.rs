//! WASM size attribution by module and feature.
//! Breaks down WebAssembly binary growth by contract module or feature area
//! to identify and review performance regressions during releases.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;

/// WASM analysis result type
pub type WasmAnalysisResult<T> = Result<T, WasmAnalysisError>;

/// WASM analysis errors
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum WasmAnalysisError {
    /// Invalid binary format
    InvalidBinary { reason: String },
    /// Module not found
    ModuleNotFound { name: String },
    /// Duplicate module name in inventory
    DuplicateModule { side: String, name: String },
    /// Size calculation failed
    SizeCalculationFailed { reason: String },
}

impl std::fmt::Display for WasmAnalysisError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            WasmAnalysisError::InvalidBinary { reason } => {
                write!(f, "Invalid WASM binary: {}", reason)
            }
            WasmAnalysisError::ModuleNotFound { name } => {
                write!(f, "Module not found: {}", name)
            }
            WasmAnalysisError::DuplicateModule { side, name } => {
                write!(f, "Duplicate module name '{}' in {} inventory", name, side)
            }
            WasmAnalysisError::SizeCalculationFailed { reason } => {
                write!(f, "Size calculation failed: {}", reason)
            }
        }
    }
}

impl std::error::Error for WasmAnalysisError {}

/// Size breakdown for a single module or feature
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModuleSize {
    /// Module or feature name
    pub name: String,
    /// Size in bytes
    pub bytes: u64,
    /// Percentage of total
    pub percentage: f64,
    /// Size category
    pub category: SizeCategory,
}

/// Size category for classification
#[derive(Debug, Clone, Serialize, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum SizeCategory {
    /// Critical functionality
    Critical,
    /// Core business logic
    Core,
    /// Supporting features
    Feature,
    /// Testing and debugging
    Test,
    /// Other
    Other,
}

/// Complete WASM binary analysis
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WasmBinaryAnalysis {
    /// Total binary size in bytes
    pub total_size: u64,
    /// Breakdown by module
    pub modules: Vec<ModuleSize>,
    /// Feature-based breakdown
    pub features: Vec<ModuleSize>,
    /// Code section size
    pub code_section_bytes: Option<u64>,
    /// Data section size
    pub data_section_bytes: Option<u64>,
    /// Custom sections size
    pub custom_sections_bytes: Option<u64>,
    /// Estimated compressibility (gzip compression ratio)
    pub estimated_compression_ratio: Option<f64>,
    /// Analysis timestamp
    pub timestamp: u64,
}

/// Regression detection result
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SizeRegression {
    /// Module or feature that regressed
    pub name: String,
    /// Previous size in bytes
    pub previous_size: u64,
    /// Current size in bytes
    pub current_size: u64,
    /// Size increase in bytes
    pub increase_bytes: i64,
    /// Percentage increase
    pub increase_percent: f64,
    /// Severity level
    pub severity: RegressionSeverity,
}

/// Size saving result for a module that shrank or was removed
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SizeSaving {
    /// Module or feature that shrank or was removed
    pub name: String,
    /// Previous size in bytes
    pub previous_size: u64,
    /// Current size in bytes (0 if removed)
    pub current_size: u64,
    /// Size decrease in bytes
    pub saved_bytes: u64,
    /// Percentage decrease
    pub saved_percent: f64,
    /// Whether the module was completely removed from the current binary
    pub removed: bool,
}

/// Regression severity classification, ordered from least to most severe
#[derive(Debug, Clone, Serialize, Deserialize, Eq, PartialEq, Ord, PartialOrd)]
#[serde(rename_all = "snake_case")]
pub enum RegressionSeverity {
    /// Increase < 1% (negligible)
    Negligible,
    /// Increase 1-5% (minor)
    Minor,
    /// Increase 5-10% (moderate)
    Moderate,
    /// Increase > 10% (severe)
    Severe,
}

impl RegressionSeverity {
    /// Classify severity based on percentage increase
    pub fn from_percentage(percent: f64) -> Self {
        match percent {
            p if p < 1.0 => RegressionSeverity::Negligible,
            p if p < 5.0 => RegressionSeverity::Minor,
            p if p < 10.0 => RegressionSeverity::Moderate,
            _ => RegressionSeverity::Severe,
        }
    }
}

/// Compute total static memory required by data segments, accounting for base offsets.
/// Returns max(offset + length) across all active segments (0 if none).
pub fn compute_static_memory(segments: &[(u64, u64)]) -> u64 {
    segments
        .iter()
        .map(|(offset, length)| offset.saturating_add(*length))
        .max()
        .unwrap_or(0)
}

/// Convert static memory bytes to WASM pages (64 KiB each), rounding up.
///
/// Divides and takes the remainder instead of adding `page_size - 1` before dividing, so a byte
/// count near `u64::MAX` (which `compute_static_memory` can return via `saturating_add`) does not
/// overflow the addition and panic under the workspace's release-mode overflow checks (#504).
pub fn static_memory_pages(bytes: u64) -> u64 {
    const PAGE_SIZE: u64 = 65536;
    let quotient = bytes / PAGE_SIZE;
    let remainder = bytes % PAGE_SIZE;
    if remainder > 0 {
        quotient.saturating_add(1)
    } else {
        quotient
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WasmBinaryComparison {
    /// Previous binary analysis
    pub previous: WasmBinaryAnalysis,
    /// Current binary analysis
    pub current: WasmBinaryAnalysis,
    /// Total size difference in bytes
    pub total_difference_bytes: i64,
    /// Total percentage change
    pub total_percentage_change: f64,
    /// Detected regressions
    pub regressions: Vec<SizeRegression>,
    /// Detected size savings (smaller or removed modules)
    pub savings: Vec<SizeSaving>,
    /// Major changes requiring review
    pub requires_review: bool,
}

/// WASM size tracking record
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WasmSizeRecord {
    /// Contract name
    pub contract_name: String,
    /// Release or version identifier
    pub version: String,
    /// Analysis data
    pub analysis: WasmBinaryAnalysis,
}

impl WasmBinaryAnalysis {
    /// Create a new WASM binary analysis
    pub fn new(total_size: u64) -> Self {
        WasmBinaryAnalysis {
            total_size,
            modules: Vec::new(),
            features: Vec::new(),
            code_section_bytes: None,
            data_section_bytes: None,
            custom_sections_bytes: None,
            estimated_compression_ratio: None,
            timestamp: std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0),
        }
    }

    /// Add module size information
    pub fn add_module(&mut self, name: &str, bytes: u64, category: SizeCategory) {
        let percentage = if self.total_size > 0 {
            (bytes as f64 / self.total_size as f64) * 100.0
        } else {
            0.0
        };
        self.modules.push(ModuleSize { name: name.to_string(), bytes, percentage, category });
    }

    /// Add feature size information
    pub fn add_feature(&mut self, name: &str, bytes: u64, category: SizeCategory) {
        let percentage = if self.total_size > 0 {
            (bytes as f64 / self.total_size as f64) * 100.0
        } else {
            0.0
        };
        self.features.push(ModuleSize { name: name.to_string(), bytes, percentage, category });
    }

    /// Get modules sorted by size (largest first)
    pub fn modules_by_size(&self) -> Vec<&ModuleSize> {
        let mut sorted = self.modules.iter().collect::<Vec<_>>();
        sorted.sort_by(|a, b| b.bytes.cmp(&a.bytes));
        sorted
    }

    /// Get features sorted by size (largest first)
    pub fn features_by_size(&self) -> Vec<&ModuleSize> {
        let mut sorted = self.features.iter().collect::<Vec<_>>();
        sorted.sort_by(|a, b| b.bytes.cmp(&a.bytes));
        sorted
    }
}

/// Narrow a wide (i128) size delta into the report's i64 field, rejecting
/// values that cannot be represented without wraparound.
fn narrow_delta(delta: i128, context: &str) -> WasmAnalysisResult<i64> {
    i64::try_from(delta).map_err(|_| WasmAnalysisError::SizeCalculationFailed {
        reason: format!(
            "{} delta {} bytes is outside the supported i64 report range",
            context, delta
        ),
    })
}

/// Compare two WASM binaries for regressions
pub fn compare_binaries(
    previous: WasmBinaryAnalysis,
    current: WasmBinaryAnalysis,
) -> WasmAnalysisResult<WasmBinaryComparison> {
    let total_delta_wide = current.total_size as i128 - previous.total_size as i128;
    let total_difference_bytes = narrow_delta(total_delta_wide, "total size")?;
    let total_percentage_change = if previous.total_size > 0 {
        (total_delta_wide as f64 / previous.total_size as f64) * 100.0
    } else {
        0.0
    };

    let mut regressions = Vec::new();

    // Compare modules and features in separate namespaces so a module and a
    // feature sharing a name remain independently attributable, and feature
    // bytes are never counted twice alongside module bytes.
    let namespaces: [(&str, &[ModuleSize], &[ModuleSize]); 2] = [
        ("module", &previous.modules, &current.modules),
        ("feature", &previous.features, &current.features),
    ];

    // Check current modules for regressions and size reductions
    for module in &current.modules {
        if let Some(prev_size) = prev_map.get(&module.name) {
            if module.bytes > *prev_size {
                let increase_wide = module.bytes as i128 - *prev_size as i128;
                let increase_bytes = narrow_delta(increase_wide, &module.name)?;
                let increase_percent = if *prev_size > 0 {
                    (increase_wide as f64 / *prev_size as f64) * 100.0
                } else {
                    0.0
                };
                let severity = RegressionSeverity::from_percentage(increase_percent);
                regressions.push(SizeRegression {
                    name: module.name.clone(),
                    previous_size: *prev_size,
                    current_size: module.bytes,
                    increase_bytes,
                    increase_percent,
                    severity,
                });
            } else if module.bytes < *prev_size {
                let saved_bytes = *prev_size - module.bytes;
                let saved_percent = if *prev_size > 0 {
                    (saved_bytes as f64 / *prev_size as f64) * 100.0
                } else {
                    0.0
                };

                savings.push(SizeSaving {
                    name: module.name.clone(),
                    previous_size: *prev_size,
                    current_size: module.bytes,
                    saved_bytes,
                    saved_percent,
                    removed: false,
                });
            }
        }
    }

    // Sort regressions by severity (most severe first), then byte increase (largest first),
    // then module name for deterministic ordering of equally ranked regressions.
    regressions.sort_by(|a, b| {
        b.severity
            .cmp(&a.severity)
            .then_with(|| b.increase_bytes.cmp(&a.increase_bytes))
            .then_with(|| a.name.cmp(&b.name))
    });

    let requires_review = regressions
        .iter()
        .any(|r| r.severity >= RegressionSeverity::Moderate);

    Ok(WasmBinaryComparison {
        previous,
        current,
        total_difference_bytes,
        total_percentage_change,
        regressions,
        savings,
        requires_review,
    })
}
#[cfg(test)]
mod tests {
    use super::*;

    fn analysis_with_modules(modules: &[(&str, u64)]) -> WasmBinaryAnalysis {
        let total: u64 = modules.iter().map(|(_, b)| *b).sum();
        let mut analysis = WasmBinaryAnalysis::new(total);
        for (name, bytes) in modules {
            analysis.add_module(name, *bytes, SizeCategory::Core);
        }
        analysis
    }

    #[test]
    fn equally_ranked_regressions_are_ordered_by_name() {
        let previous = analysis_with_modules(&[("alpha", 100), ("beta", 100)]);
        let current = analysis_with_modules(&[("alpha", 150), ("beta", 150)]);
        let comparison = compare_binaries(previous, current);
        let names: Vec<&str> = comparison.regressions.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, vec!["alpha", "beta"]);
    }

    #[test]
    fn reversing_equally_ranked_modules_yields_same_order() {
        let previous_a = analysis_with_modules(&[("alpha", 100), ("beta", 100)]);
        let current_a = analysis_with_modules(&[("alpha", 150), ("beta", 150)]);
        let comparison_a = compare_binaries(previous_a, current_a);

        let previous_b = analysis_with_modules(&[("beta", 100), ("alpha", 100)]);
        let current_b = analysis_with_modules(&[("beta", 150), ("alpha", 150)]);
        let comparison_b = compare_binaries(previous_b, current_b);

        let names_a: Vec<&str> = comparison_a.regressions.iter().map(|r| r.name.as_str()).collect();
        let names_b: Vec<&str> = comparison_b.regressions.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names_a, names_b);
        assert_eq!(names_a, vec!["alpha", "beta"]);
    }

    #[test]
    fn compare_binaries_handles_values_around_i64_max() {
        let previous = WasmBinaryAnalysis::new(i64::MAX as u64);
        let current = WasmBinaryAnalysis::new(i64::MAX as u64 + 1);
        let comparison = compare_binaries(previous, current).expect("delta of 1 fits in i64");
        assert_eq!(comparison.total_difference_bytes, 1);
    }

    #[test]
    fn compare_binaries_rejects_delta_above_i64_max() {
        let previous = WasmBinaryAnalysis::new(0);
        let current = WasmBinaryAnalysis::new(i64::MAX as u64 + 1);
        let err = compare_binaries(previous, current).expect_err("delta exceeds i64::MAX");
        assert!(matches!(err, WasmAnalysisError::SizeCalculationFailed { .. }));
    }

    #[test]
    fn compare_binaries_handles_large_decrease() {
        let previous = WasmBinaryAnalysis::new(i64::MAX as u64 + 1);
        let current = WasmBinaryAnalysis::new(0);
        let err = compare_binaries(previous, current).expect_err("decrease below i64::MIN");
        assert!(matches!(err, WasmAnalysisError::SizeCalculationFailed { .. }));
    }

    #[test]
    fn compare_binaries_reports_representable_decrease() {
        let previous = WasmBinaryAnalysis::new(1000);
        let current = WasmBinaryAnalysis::new(400);
        let comparison = compare_binaries(previous, current).expect("decrease fits in i64");
        assert_eq!(comparison.total_difference_bytes, -600);
    }

    #[test]
    fn test_compare_binaries_rejects_duplicate_previous_modules() {
        let mut prev_a = WasmBinaryAnalysis::new(300);
        prev_a.add_module("score", 100, SizeCategory::Core);
        prev_a.add_module("score", 200, SizeCategory::Core);

        let mut prev_b = WasmBinaryAnalysis::new(300);
        prev_b.add_module("score", 200, SizeCategory::Core);
        prev_b.add_module("score", 100, SizeCategory::Core);

        let mut curr = WasmBinaryAnalysis::new(300);
        curr.add_module("score", 300, SizeCategory::Core);

        let err_a = compare_binaries(prev_a, curr.clone()).unwrap_err();
        let err_b = compare_binaries(prev_b, curr).unwrap_err();
        assert_eq!(err_a, err_b);
        assert_eq!(
            err_a,
            WasmAnalysisError::DuplicateModule {
                side: "previous".to_string(),
                name: "score".to_string(),
            }
        );
    }

    #[test]
    fn test_compare_binaries_rejects_duplicate_current_modules() {
        let mut prev = WasmBinaryAnalysis::new(300);
        prev.add_module("score", 300, SizeCategory::Core);

        let mut curr_a = WasmBinaryAnalysis::new(350);
        curr_a.add_module("score", 150, SizeCategory::Core);
        curr_a.add_module("score", 200, SizeCategory::Core);

        let mut curr_b = WasmBinaryAnalysis::new(350);
        curr_b.add_module("score", 200, SizeCategory::Core);
        curr_b.add_module("score", 150, SizeCategory::Core);

        let err_a = compare_binaries(prev.clone(), curr_a).unwrap_err();
        let err_b = compare_binaries(prev, curr_b).unwrap_err();
        assert_eq!(err_a, err_b);
        assert_eq!(
            err_a,
            WasmAnalysisError::DuplicateModule {
                side: "current".to_string(),
                name: "score".to_string(),
            }
        );
    }

    #[test]
    fn test_compare_binaries_unambiguous_preserves_totals() {
        let mut prev = WasmBinaryAnalysis::new(800);
        prev.add_module("score", 500, SizeCategory::Core);
        prev.add_module("validator", 300, SizeCategory::Feature);

        let mut curr = WasmBinaryAnalysis::new(850);
        curr.add_module("score", 550, SizeCategory::Core);
        curr.add_module("validator", 300, SizeCategory::Feature);

        let comparison = compare_binaries(prev, curr).unwrap();
        assert_eq!(comparison.previous.total_size, 800);
        assert_eq!(comparison.current.total_size, 850);
        assert_eq!(comparison.total_difference_bytes, 50);
        assert_eq!(comparison.regressions.len(), 1);
        assert_eq!(comparison.regressions[0].name, "score");
    }
}
