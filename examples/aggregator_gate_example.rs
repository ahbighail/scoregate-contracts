//! Reference integration: gating a swap on `scoregate-aggregator`, with an
//! explicit, documented fallback policy for when the aggregator can't
//! meaningfully answer at all — as opposed to answering "reject".
//!
//! ## The problem this solves
//!
//! `ScoreGateAggregator::query_risk_gate` is infallible: every failure case
//! (no shards registered, a shard's cross-contract call trapping, a shard
//! being globally paused) collapses to the same `false` a genuinely
//! high-risk wallet would produce (see `contracts/scoregate-aggregator/src/lib.rs`
//! and `tests/composability/tests/aggregator_shard_pause.rs`, issue #411). An
//! integrator that only inspects that one boolean cannot tell "this wallet
//! is risky" apart from "the risk oracle is currently unavailable" — two
//! situations that usually call for different handling.
//!
//! ## Known limitation: no post-call signal exists (issue #455)
//!
//! An earlier version of this example tried to distinguish the two cases by
//! snapshotting `get_last_shard_failure()` before and after calling
//! `query_risk_gate`, on the theory that a shard-transport failure would
//! change that marker. That no longer works: per `#60` in
//! `scoregate-aggregator`, a *read* query must not write storage, so every
//! shard-transport failure inside `query_risk_gate` (and its siblings) is now
//! reported only as a diagnostic `sh_fail` *event*, never as a
//! `LastShardFailure` storage write. `get_last_shard_failure()` is therefore
//! always `None` after any `query_risk_gate` call, the before/after
//! comparison can never observe a change, and the dead branch it fed never
//! actually triggers. Events aren't readable by a calling contract within the
//! same invocation, so there is currently **no signal `query_risk_gate`'s
//! caller can query** that distinguishes "a healthy shard voted no" from "a
//! shard was unreachable."
//!
//! The one case this example *can* still detect reliably is `get_shards()`
//! returning empty — nothing is registered to consult at all, which is a
//! real, directly-observable precondition rather than an inference from a
//! stale marker. Beyond that, this example honestly collapses every
//! post-call `false` to `UserHighRisk`, per the pattern below, rather than
//! presenting a fake `AggregatorUnavailable` branch that can never fire.
//! Integrators who need to distinguish transport failure from a genuine
//! verdict should watch the aggregator's `sh_fail` events out-of-band (e.g.
//! via an indexer) rather than relying on `query_risk_gate`'s return value.
//!
//! ## The pattern
//!
//! 1. `get_shards()` empty => nothing is configured to consult at all, so
//!    treat this as **unavailable**, not as a rejection.
//! 2. Otherwise, call `query_risk_gate`. A `false` result is treated as a
//!    risk-based rejection — see the limitation above for why it cannot
//!    currently be split further.
//!
//! ## Recommended fallback policy: fail closed
//!
//! This example — and the recommendation for integrators generally — is to
//! **fail closed** when the aggregator is unavailable: refuse the swap
//! rather than proceeding on missing information. A protocol that would
//! rather fail open (accept the risk of a temporarily-unavailable oracle
//! over blocking legitimate users) can substitute its own policy at the
//! single `AggregatorUnavailable` branch in `swap` below. The point of this
//! example is making that a **deliberate, visible choice** rather than an
//! accident of "well, `false` came back, so we rejected it."
//!
//! Build it as part of the workspace:
//!
//! ```text
//! cargo build --example aggregator_gate_example -p scoregate-aggregator
//! ```

#![no_std]

use scoregate_aggregator::ScoreGateAggregatorClient;
use soroban_sdk::{contract, contracterror, contractimpl, Address, Env, Symbol};

/// Errors surfaced by the gated AMM. `AggregatorUnavailable` is the
/// fallback-policy branch (the aggregator could not meaningfully answer at
/// all); `UserHighRisk` is a genuine, risk-based rejection.
#[contracterror]
#[derive(Copy, Clone, Debug, Eq, PartialEq, PartialOrd, Ord)]
#[repr(u32)]
pub enum AmmError {
    /// The aggregator has no shards registered at all. Fallback policy
    /// applied here: fail closed. (See the module docs, issue #455: this is
    /// currently the *only* unavailability condition this example can
    /// reliably detect — a shard-transport failure during `query_risk_gate`
    /// itself is indistinguishable from a genuine risk rejection.)
    AggregatorUnavailable = 1,
    /// The aggregator's healthy shards agree this wallet does not clear
    /// `gate_threshold` — or `query_risk_gate` could not get a healthy
    /// shard to vouch for the wallet (shard transport failure, global
    /// pause). These two cases cannot currently be told apart from the
    /// caller's side; see the module docs for why.
    UserHighRisk = 2,
}

#[contract]
pub struct AggregatorGatedAmm;

#[contractimpl]
impl AggregatorGatedAmm {
    /// Execute a swap gated on `scoregate-aggregator`, distinguishing a
    /// genuine risk-based rejection from the aggregator being unavailable.
    pub fn swap(
        env: Env,
        user: Address,
        asset_pair: Symbol,
        amount_in: u64,
        aggregator_id: Address,
        gate_threshold: u32,
    ) -> Result<u64, AmmError> {
        let aggregator = ScoreGateAggregatorClient::new(&env, &aggregator_id);

        // 1. Nothing registered to consult at all: unavailable, not a verdict.
        if aggregator.get_shards().is_empty() {
            return Err(AmmError::AggregatorUnavailable);
        }

        // 2. `query_risk_gate` cannot be split any further from the caller's
        // side (issue #455): a shard-transport failure and a genuine
        // risk-based rejection both come back as `false`, with no queryable
        // signal to tell them apart (see the module docs for why a previous
        // `get_last_shard_failure()` before/after comparison stopped
        // working). Every post-call `false` is therefore treated as
        // `UserHighRisk` rather than presenting a distinction this example
        // cannot actually make.
        let passes_gate = aggregator.query_risk_gate(&user, &asset_pair, &gate_threshold);

        if !passes_gate {
            return Err(AmmError::UserHighRisk);
        }

        // 3. User passed the gate; proceed with swap logic.
        // (In a real AMM, this would include pool checks, reserve calculations, etc.)
        let output_amount = Self::compute_swap_output(amount_in);
        Ok(output_amount)
    }

    /// Simplified swap output calculation (not production logic).
    fn compute_swap_output(amount_in: u64) -> u64 {
        (amount_in * 997) / 1000
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use scoregate_aggregator::{ScoreGateAggregator, ScoreGateAggregatorClient};
    use scoregate_score::{ScoreGateScoreContract, ScoreGateScoreContractClient};
    use soroban_sdk::{
        symbol_short,
        testutils::{Address as _, Ledger as _},
        Vec,
    };

    const GATE_THRESHOLD: u32 = 75;

    struct Fixture<'a> {
        env: Env,
        aggregator_id: Address,
        amm: AggregatorGatedAmmClient<'a>,
    }

    fn setup<'a>() -> Fixture<'a> {
        let env = Env::default();
        env.mock_all_auths();
        env.ledger().with_mut(|l| l.timestamp = 100_000);

        let aggregator_id = env.register_contract(None, ScoreGateAggregator);
        let aggregator = ScoreGateAggregatorClient::new(&env, &aggregator_id);
        aggregator.initialize(&Address::generate(&env));

        let amm_id = env.register_contract(None, AggregatorGatedAmm);
        let amm = AggregatorGatedAmmClient::new(&env, &amm_id);

        Fixture { env, aggregator_id, amm }
    }

    fn add_shard<'a>(fixture: &'a Fixture<'_>) -> ScoreGateScoreContractClient<'a> {
        let aggregator = ScoreGateAggregatorClient::new(&fixture.env, &fixture.aggregator_id);
        let shard_id = fixture.env.register_contract(None, ScoreGateScoreContract);
        let shard = ScoreGateScoreContractClient::new(&fixture.env, &shard_id);
        shard.initialize(&Address::generate(&fixture.env), &Address::generate(&fixture.env));
        aggregator.add_shard(&shard_id);
        shard
    }

    #[test]
    fn test_swap_with_passing_gate() {
        let fixture = setup();
        let shard = add_shard(&fixture);
        let user = Address::generate(&fixture.env);
        let pair = symbol_short!("XLM_USDC");
        shard.submit_score(
            &Vec::new(&fixture.env),
            &user,
            &pair,
            &10, // well under GATE_THRESHOLD
            &false,
            &false,
            &fixture.env.ledger().timestamp(),
            &90,
            &1,
            &None,
        );

        let result =
            fixture.amm.try_swap(&user, &pair, &1_000_000, &fixture.aggregator_id, &GATE_THRESHOLD);
        assert_eq!(result, Ok(Ok(997_000)));
    }

    #[test]
    fn test_swap_rejected_for_high_risk_wallet() {
        let fixture = setup();
        let shard = add_shard(&fixture);
        let user = Address::generate(&fixture.env);
        let pair = symbol_short!("XLM_USDC");
        shard.submit_score(
            &Vec::new(&fixture.env),
            &user,
            &pair,
            &90, // at/above GATE_THRESHOLD
            &false,
            &false,
            &fixture.env.ledger().timestamp(),
            &90,
            &1,
            &None,
        );

        let result =
            fixture.amm.try_swap(&user, &pair, &1_000_000, &fixture.aggregator_id, &GATE_THRESHOLD);
        assert_eq!(result, Err(Ok(AmmError::UserHighRisk)));
    }

    #[test]
    fn test_swap_reports_unavailable_when_no_shards_registered() {
        let fixture = setup(); // no add_shard() call
        let user = Address::generate(&fixture.env);
        let pair = symbol_short!("XLM_USDC");

        let result =
            fixture.amm.try_swap(&user, &pair, &1_000_000, &fixture.aggregator_id, &GATE_THRESHOLD);
        assert_eq!(result, Err(Ok(AmmError::AggregatorUnavailable)));
    }
}
