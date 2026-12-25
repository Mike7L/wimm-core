//! What a request may cost, before it is sent, and what one did cost, from the owner's own price list
//! (`config/model_prices.json`, dollars for a million tokens). An unknown price stays unknown and never counts
//! as nothing.
use std::collections::HashMap;
use std::path::Path;

use serde::Deserialize;

use super::Executor;
use crate::model::Usage;

/// Fewer than on real packets, 3.2, so an estimate errs on the high side.
const BYTES_PER_TOKEN: f64 = 2.5;
/// Of an answer with its reasoning. Real ones took 11 to 48 thousand.
pub(super) const ANSWER_TOKENS: u32 = 64_000;
/// Claude Code writes the whole request into the cache for five minutes (`FORCE_PROMPT_CACHING_5M`, set where
/// Swift starts it), which costs a quarter more. The list has no row for it.
const CACHE_WRITE: f64 = 1.25;

#[derive(Debug, Clone, Copy, Deserialize)]
struct Price {
    input: f64,
    output: f64,
    cached_input: Option<f64>,
}

#[derive(Clone, Default, Deserialize)]
pub(super) struct Prices {
    models: HashMap<String, Price>,
}

impl Prices {
    pub(super) fn read(file: &Path) -> Prices {
        std::fs::read(file).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default()
    }

    /// The row of a model or, for a program's short name such as `haiku`, the dearest of those that have it in
    /// theirs. A row of zeros is one that nobody has filled in yet.
    fn of(&self, model: &str) -> Option<Price> {
        let is_known = |price: &Price| price.input > 0.0 || price.output > 0.0;
        let name = model.to_lowercase();
        let of_family = || self.models.iter().filter(|(key, _)| name.starts_with(&key.to_lowercase())).max_by_key(|(key, _)| key.chars().count());
        if let Some(price) = self.models.get(model).or_else(|| of_family().map(|(_, price)| price)) {
            return Some(*price).filter(is_known);
        }
        let named = self.models.iter().filter(|(key, price)| !name.is_empty() && key.to_lowercase().contains(&name) && is_known(price));
        named.map(|(_, price)| *price).reduce(|one, other| Price {
            input: one.input.max(other.input), output: one.output.max(other.output), cached_input: None,
        })
    }

    /// `None`: nobody knows, or the executor is not paid by the token.
    pub(super) fn estimate(&self, bytes: usize, executor: Executor, model: Option<&str>) -> Option<Estimate> {
        let price = self.of(model.filter(|_| executor.is_metered())?)?;
        let tokens = (bytes as f64 / BYTES_PER_TOKEN).ceil();
        let writing = if executor == Executor::ClaudeCode { CACHE_WRITE } else { 1.0 };
        let usd = (tokens * price.input * writing + f64::from(ANSWER_TOKENS) * price.output) / 1e6;
        Some(Estimate { tokens: tokens as u64, usd })
    }

    /// Why a request must not be sent: it may cost more than what is left.
    pub(super) fn refusal(&self, bytes: usize, executor: Executor, model: Option<&str>, left: f64) -> Option<String> {
        let Estimate { tokens, usd } = self.estimate(bytes, executor, model).filter(|estimate| estimate.usd > left)?;
        Some(format!(
            "Packet request not sent: estimated up to ${usd:.2} ({tokens} input tokens at the cache-write rate + {ANSWER_TOKENS} output tokens) \
             exceeds the remaining budget of ${:.2}.", left.max(0.0),
        ))
    }

    pub(super) fn cost(&self, usage: &Usage, model: &str) -> Option<f64> {
        let (input, price) = (usage.input?, self.of(model)?);
        let cached = usage.cached.unwrap_or(0);
        let paid = (input - cached).max(0) as f64 * price.input + cached as f64 * price.cached_input.unwrap_or(price.input)
            + usage.output.unwrap_or(0) as f64 * price.output;
        Some(paid / 1e6)
    }
}

pub(super) struct Estimate {
    tokens: u64,
    pub(super) usd: f64,
}
