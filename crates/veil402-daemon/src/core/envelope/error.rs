use alloy::sol_types::SolError;
use thiserror::Error;
use veil402_sdk::evm::Pool;

use crate::core::StoreError;

/// Why a transaction could not be submitted or tracked.
#[derive(Clone, Debug, Error, Eq, PartialEq)]
pub enum ChainError {
    #[error("the chain is unreachable")]
    Unavailable,
    /// The note backing this call is already spent on chain. Singled out from
    /// [`Self::Refused`] because it is the one refusal the wallet can act on:
    /// the note is gone, but another one would do.
    #[error("the note is already spent")]
    Spent,
    /// The pool refused the call. Sending it again changes nothing: a deadline
    /// has passed or a signature does not recover.
    #[error("the pool refused the call: {0}")]
    Refused(String),
    #[error(transparent)]
    Store(#[from] StoreError),
}

impl ChainError {
    /// Whether a refusal names the nullifier the pool has already recorded.
    ///
    /// The reason arrives as prose wrapping the revert data, so the selector
    /// is looked for rather than parsed at a fixed offset. Taken from the
    /// binding, so it cannot drift from the contract.
    #[must_use]
    pub fn spent(reason: &str) -> bool {
        reason.contains(&alloy::hex::encode(Pool::NullifierAlreadySpent::SELECTOR))
            || reason.contains("NullifierAlreadySpent")
    }

    /// Reads a refusal the pool gave back, naming the one cause the wallet
    /// can act on.
    #[must_use]
    pub fn refusal(reason: String) -> Self {
        if Self::spent(&reason) {
            return Self::Spent;
        }
        Self::Refused(reason)
    }

    /// Whether trying again could plausibly succeed.
    #[must_use]
    pub const fn recoverable(&self) -> bool {
        matches!(self, Self::Unavailable | Self::Store(StoreError::Unavailable))
    }
}

/// Why a proof could not be produced.
#[derive(Clone, Debug, Error, Eq, PartialEq)]
pub enum ProveError {
    /// The transaction breaks a protocol invariant, so no proof exists.
    #[error("the transaction cannot be proved: {0}")]
    Invalid(&'static str),
    #[error("the prover failed")]
    Failed,
}

impl ProveError {
    #[must_use]
    pub const fn recoverable(&self) -> bool {
        matches!(self, Self::Failed)
    }
}
