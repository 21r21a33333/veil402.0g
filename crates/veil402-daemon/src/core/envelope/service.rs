use std::{
    sync::Arc,
    time::{Duration, Instant},
};

use alloy::primitives::Address;
use thiserror::Error;
use futures_util::{StreamExt, stream::BoxStream};
use tokio::{
    sync::{Mutex, RwLock},
    time::sleep,
};
use veil402_sdk::{
    Field, Secret,
    evm::{PoolClient, Session},
    session::{Handover, Recipient},
    wire::Offer,
};

use super::{
    Agreement, Answered, Broadcaster, ChainError, Enclave, EnclaveError, Envelope, EnvelopeStore, Landed,
    Open, Piece, ProveError, Prover,
};
use crate::core::{
    StoreError,
    index::{IndexError, IndexService},
    wallet::{Held, Recovered, WalletError, WalletService},
};

/// How long before a deadline an envelope must stop serving and settle.
///
/// Covers proving, inclusion and reorg margin. The pool allows `SETTLE_GRACE`
/// beyond the deadline, which is the tail rather than the budget.
///
/// Must stay larger than the seller's own buffer, or its sweep fires first
/// and the buyer never settles its own envelope.
const BUFFER: u64 = 120;

/// Mirrors `Pool.SETTLE_GRACE`. An escrow stops reserving its note once the
/// deadline and this have both gone by, so up to here it is still open and
/// a settlement landing late still counts.
const GRACE: u64 = 60;

/// How long a submission may take to land, and its change to be placed,
/// before the attempt is abandoned.
const PATIENCE: Duration = Duration::from_mins(2);

/// Gap between asking whether something has landed. Waiting is the normal
/// case, and asking as fast as the loop will go only loads the endpoint that
/// has to answer.
const POLL: Duration = Duration::from_millis(250);

/// How many notes a single open may burn through before giving up. Stale
/// notes come in runs, but a caller is waiting on every retry.
const ATTEMPTS: u32 = 3;

#[derive(Debug, Error)]
pub enum EnvelopeError {
    #[error(transparent)]
    Chain(#[from] ChainError),
    #[error(transparent)]
    Prove(#[from] ProveError),
    #[error(transparent)]
    Wallet(#[from] WalletError),
    #[error(transparent)]
    Index(#[from] IndexError),
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    Enclave(#[from] EnclaveError),
    /// The window asked for is longer than the pool will hold a reservation.
    #[error("a lock cannot run for {0} seconds")]
    Window(u64),
    /// The daemon never recorded this envelope, so its change is underivable.
    #[error("no envelope is held for this nullifier")]
    Unknown,
    /// The lock never landed. The note's hold lapses on its own.
    #[error("the lock did not land")]
    Abandoned,
}

impl EnvelopeError {
    #[must_use]
    pub const fn recoverable(&self) -> bool {
        match self {
            Self::Chain(error) => error.recoverable(),
            Self::Prove(error) => error.recoverable(),
            Self::Wallet(error) => error.recoverable(),
            Self::Index(error) => error.recoverable(),
            Self::Store(error) => matches!(error, StoreError::Unavailable),
            Self::Enclave(error) => error.recoverable(),
            _ => false,
        }
    }
}

/// Opens envelopes, meters against them, and settles them.
pub struct EnvelopeService {
    wallet: Arc<WalletService>,
    index: Arc<IndexService>,
    enclave: Arc<dyn Enclave>,
    broadcast: Arc<dyn Broadcaster>,
    prover: Arc<dyn Prover>,
    envelopes: Arc<dyn EnvelopeStore>,
    terms: Terms,
    /// Held while an envelope is being replaced, so it happens once.
    rolling: Mutex<()>,
    /// What the seller sells, as of the first call that needed to know.
    catalogue: RwLock<Option<Vec<Offer>>>,
}

/// What shapes an envelope, beyond the ports it runs over.
#[derive(Clone, Copy, Debug)]
pub struct Terms {
    pub pool: PoolClient,
    /// Who this daemon buys from. The catalogue picks it; re-shopping is a
    /// different value here, not a different code path.
    pub seller: Address,
    /// What a session note wants to be worth.
    ///
    /// Two jobs, one number: the size worth reserving for a session, and the
    /// size a settlement tries to leave behind for the next one. They have
    /// to agree, so there is no sense in letting them disagree.
    pub session: u64,
    /// How long one envelope holds its reservation for.
    pub window: u64,
}

impl EnvelopeService {
    #[must_use]
    pub fn new(
        wallet: Arc<WalletService>,
        index: Arc<IndexService>,
        enclave: Arc<dyn Enclave>,
        broadcast: Arc<dyn Broadcaster>,
        prover: Arc<dyn Prover>,
        envelopes: Arc<dyn EnvelopeStore>,
        terms: Terms,
    ) -> Self {
        Self {
            wallet,
            index,
            enclave,
            broadcast,
            prover,
            envelopes,
            terms,
            rolling: Mutex::new(()),
            catalogue: RwLock::new(None),
        }
    }

    /// What this seller sells.
    ///
    /// Read once and kept: it is the same answer for every agent, and a
    /// model that goes away refuses at the upstream rather than here.
    ///
    /// # Errors
    ///
    /// Returns [`EnvelopeError`] when the seller cannot be reached.
    pub async fn offers(&self) -> Result<Vec<Offer>, EnvelopeError> {
        if let Some(offers) = self.catalogue.read().await.as_ref() {
            return Ok(offers.clone());
        }
        let offers = self.enclave.catalogue().await?;
        *self.catalogue.write().await = Some(offers.clone());
        Ok(offers)
    }

    /// The offer a model names, if this seller sells it.
    ///
    /// # Errors
    ///
    /// Returns [`EnvelopeError`] when the seller cannot be reached.
    pub async fn offer(&self, model: &str) -> Result<Option<Offer>, EnvelopeError> {
        Ok(self
            .offers()
            .await?
            .into_iter()
            .find(|offer| offer.model == model))
    }

    /// Reserves a note, locks it against `seller`, and hands the session to
    /// the enclave sealed.
    ///
    /// # Errors
    ///
    /// Returns [`EnvelopeError`] when the wallet holds nothing, the lock
    /// does not land, or the enclave refuses the delegation.
    pub async fn open(
        &self,
        seller: Address,
        wanted: u64,
        window: u64,
    ) -> Result<Envelope, EnvelopeError> {
        if window == 0 || window > MAX_LOCK {
            return Err(EnvelopeError::Window(window));
        }
        let mut left = ATTEMPTS;
        loop {
            left -= 1;
            match self.attempt(seller, wanted, window).await {
                // The note was spent behind our back, so it is retired rather
                // than released and the next one is tried. Bounded: every
                // attempt costs a proof and an enclave round trip, and a
                // caller is waiting on all of them.
                Err(EnvelopeError::Chain(ChainError::Spent)) if left > 0 => {}
                outcome => return outcome,
            }
        }
    }

    async fn attempt(
        &self,
        seller: Address,
        wanted: u64,
        window: u64,
    ) -> Result<Envelope, EnvelopeError> {
        let now = self.broadcast.timestamp().await?;
        let note = self.provision(wanted, now).await?;
        let envelope = Envelope {
            nullifier: note.nullifier,
            commitment: note.commitment,
            seller,
            deadline: now.saturating_add(window),
            ceiling: note.value,
        };
        let session = Session {
            nullifier: envelope.nullifier,
            seller,
            deadline: envelope.deadline,
        };

        let agreement = self.enclave.agree(&session).await?;
        let change_seed = Secret::random().map_err(|_| WalletError::Owner)?;
        // Before the lock, not after: a crash in between would leave a note
        // reserved whose change nothing could ever identify.
        self.envelopes
            .remember(envelope.nullifier, &change_seed)
            .await?;

        let lock = self
            .terms
            .pool
            .lock(&session, agreement.signer, &agreement.lock);
        let placed = match self.broadcast.submit(envelope.nullifier, lock).await {
            Ok(()) => self.landed(envelope.nullifier).await,
            Err(refused) => Err(refused.into()),
        };
        if let Err(refused) = placed {
            // A lock the chain rejected will never hold this note. One the
            // pool has already spent is retired, since offering it again only
            // earns the same refusal; anything else goes back now rather than
            // when the hold lapses.
            match &refused {
                EnvelopeError::Chain(ChainError::Spent) => {
                    self.wallet.retire(envelope.nullifier).await?;
                }
                EnvelopeError::Abandoned => {}
                _ => self.wallet.release(note.commitment).await?,
            }
            return Err(refused);
        }

        self.deliver(&note, &envelope, &agreement, &change_seed, session)
            .await?;
        Ok(envelope)
    }

    /// The envelope serving calls now, if one is open.
    ///
    /// # Errors
    ///
    /// Returns [`EnvelopeError`] when the store or the chain mirror cannot
    /// be read.
    pub async fn current(&self) -> Result<Option<Open>, EnvelopeError> {
        let Some(nullifier) = self.envelopes.newest().await? else {
            return Ok(None);
        };
        // Both from the chain's own record: an escrow the index has not
        // seen yet is one nothing here can date.
        let (Some(note), Some(deadline)) = (
            self.wallet.note(nullifier).await?,
            self.wallet.escrow(nullifier).await?,
        ) else {
            return Ok(None);
        };
        // An escrow the chain no longer treats as reserving its note is not
        // open, whatever the registry still remembers. `serve` has always
        // read it this way; without the same check here a dead envelope is
        // reported as the one taking calls.
        if self.broadcast.timestamp().await? > deadline.saturating_add(GRACE) {
            return Ok(None);
        }
        Ok(Some(Open {
            nullifier,
            seller: self.terms.seller,
            ceiling: note.value,
            deadline,
            opened: deadline.saturating_sub(self.terms.window),
        }))
    }

    /// Serves one request, opening or rolling an envelope if it has to.
    ///
    /// The envelope is the thing the agent never sees: a request that has
    /// nowhere to be billed opens one, a request that would overrun its
    /// ceiling or its deadline settles and opens the next, and either way the
    /// agent gets an answer rather than an error. Re-shopping is the same
    /// path — which seller the next envelope names comes from the catalogue,
    /// so a provider that got expensive or left is simply not chosen.
    ///
    /// # Errors
    ///
    /// Returns [`EnvelopeError`] when a second attempt fails too, which means
    /// the trouble was not the envelope.
    pub async fn dispatch(
        &self,
        body: &[u8],
        attempt: &str,
    ) -> Result<BoxStream<'static, Result<Piece, EnclaveError>>, EnvelopeError> {
        let nullifier = match self.live().await? {
            Some(nullifier) => nullifier,
            None => self.roll(self.envelopes.newest().await?).await?,
        };
        match self.enclave.chat(nullifier, body, attempt).await {
            Ok(pieces) => Ok(pieces),
            // The envelope is spent, expiring, or gone. Replace it and ask
            // once more; a second failure was never about the envelope.
            Err(refused) if replaceable(&refused) => {
                let nullifier = self.roll(Some(nullifier)).await?;
                Ok(self.enclave.chat(nullifier, body, attempt).await?)
            }
            Err(refused) => Err(refused.into()),
        }
    }

    /// The envelope still serving, if one is.
    ///
    /// Derived rather than remembered: the registry says which nullifier was
    /// opened last, and the chain says whether it is still worth anything.
    async fn live(&self) -> Result<Option<Field>, EnvelopeError> {
        let Some(nullifier) = self.envelopes.newest().await? else {
            return Ok(None);
        };
        if self.index.is_spent(nullifier).await? {
            return Ok(None);
        }
        let now = self.broadcast.timestamp().await?;
        match self.wallet.escrow(nullifier).await? {
            Some(deadline) if now.saturating_add(BUFFER) < deadline => Ok(Some(nullifier)),
            _ => Ok(None),
        }
    }

    /// Replaces the envelope the caller found wanting.
    ///
    /// One at a time. An envelope runs out for everybody at once, and
    /// without this every request in flight would settle it and open its own
    /// replacement — a proof, a lock and a note each.
    ///
    /// `known` is what the caller was going on, and the check is against the
    /// registry rather than the chain: `open` writes there before the lock
    /// is even sent, so it answers while the chain is still catching up. A
    /// caller that queued behind someone else finds the registry has moved
    /// on, and takes what they made.
    async fn roll(&self, known: Option<Field>) -> Result<Field, EnvelopeError> {
        let _rolling = self.rolling.lock().await;
        if let Some(newest) = self.envelopes.newest().await?
            && Some(newest) != known
        {
            return Ok(newest);
        }
        if let Some(nullifier) = known {
            // Only an envelope the pool still holds an open reservation for
            // can be settled. One whose lock never landed, whose deadline
            // went by while nobody asked for anything, or that the seller
            // has already closed itself has nothing left to pay out, and the
            // pool refuses a settlement against any of them. The registry
            // keeps its change seed regardless, since a lock whose fate is
            // unknown may yet have landed.
            let now = self.broadcast.timestamp().await?;
            let open = !self.index.is_spent(nullifier).await?
                && self
                    .wallet
                    .escrow(nullifier)
                    .await?
                    .is_some_and(|deadline| deadline > now);
            // The guard narrows the race rather than closing it: the index
            // lags the chain, and the seller may sweep between the check and
            // the settlement. Losing it costs the meter and not the money —
            // the change is sealed on chain for the scan to find — so a
            // rollover says so and carries on rather than failing the call
            // that asked for it.
            if open && let Err(refused) = self.settle(nullifier, false).await {
                tracing::warn!(%refused, "an envelope was replaced without settling");
            }
        }
        Ok(self
            .open(self.terms.seller, self.terms.session, self.terms.window)
            .await?
            .nullifier)
    }

    /// Settles an envelope and writes down the change it leaves.
    ///
    /// An envelope that served nothing still settles, for a unit: the pool
    /// cannot cancel a reservation, so the alternative is the buyer's capital
    /// sitting idle until the deadline.
    ///
    /// # Errors
    ///
    /// Returns [`EnvelopeError`] when the proof, the submission, or the
    /// recovery fails.
    pub async fn settle(&self, nullifier: Field, dust: bool) -> Result<(), EnvelopeError> {
        let Some(change_seed) = self.envelopes.change_seed(nullifier).await? else {
            return Err(EnvelopeError::Unknown);
        };
        let settlement = self.enclave.settle(nullifier, dust).await?;
        self.broadcast
            .submit(settlement.key, settlement.calldata)
            .await?;
        self.returned(nullifier, &change_seed, settlement.key).await
    }

    /// Waits for a settlement's change to come back spendable.
    ///
    /// Asking for a settlement is asking for its change: the next envelope
    /// opens on it, and nothing can be reserved before the index has placed
    /// it. A caller that returned earlier would only be handing its own
    /// race to whoever called it.
    ///
    /// Polled against the store rather than the endpoint. The sync loop is
    /// what reads blocks; a second poller beside it would ask the same
    /// question more often and learn nothing sooner.
    async fn returned(
        &self,
        nullifier: Field,
        change_seed: &Secret,
        key: Field,
    ) -> Result<(), EnvelopeError> {
        let now = self.broadcast.timestamp().await?;
        let since = Instant::now();
        let mut change = None;
        loop {
            match self.broadcast.landed(key).await? {
                Some(Landed::Failed(reason)) => return Err(ChainError::refusal(reason).into()),
                Some(Landed::Dropped) => return Err(EnvelopeError::Abandoned),
                _ => {}
            }
            if change.is_none() {
                match self.wallet.recover(nullifier, change_seed, now).await? {
                    Recovered::Pending => {}
                    Recovered::Nothing => return Ok(()),
                    Recovered::Change(commitment) => change = Some(commitment),
                }
            }
            if let Some(commitment) = change {
                self.wallet.reconcile(now).await?;
                if self.wallet.by_commitment(commitment).await?.is_some() {
                    return Ok(());
                }
            }
            if since.elapsed() > PATIENCE {
                return Err(EnvelopeError::Abandoned);
            }
            sleep(POLL).await;
        }
    }

    /// Writes down the change of a settlement we did not make.
    ///
    /// The seller closes a session itself when its deadline nears, so an
    /// envelope can be spent without this daemon having asked. The change
    /// is ours either way, and nothing else goes looking for it.
    ///
    /// # Errors
    ///
    /// Returns [`EnvelopeError`] when the chain or the store cannot be read.
    pub async fn recovered(&self) -> Result<(), EnvelopeError> {
        let Some(nullifier) = self.envelopes.newest().await? else {
            return Ok(());
        };
        if !self.index.is_spent(nullifier).await? {
            return Ok(());
        }
        let Some(change_seed) = self.envelopes.change_seed(nullifier).await? else {
            return Ok(());
        };
        let now = self.broadcast.timestamp().await?;
        self.wallet.recover(nullifier, &change_seed, now).await?;
        Ok(())
    }

    /// A note this envelope may delegate.
    ///
    /// A shielded note belongs to the wallet's own key, and handing that over
    /// would hand over every note it holds — so one that has no identity of
    /// its own is reseeded before it can be locked. A settlement mints its
    /// successor already seeded, so that cost falls on the first envelope
    /// rather than on each one.
    async fn provision(&self, wanted: u64, now: u64) -> Result<Held, EnvelopeError> {
        let note = self
            .wallet
            .reserve(self.terms.pool.asset(), wanted, now)
            .await?;
        // A nullifier the pool has escrowed once can never be escrowed
        // again, whatever became of that envelope. So a note whose session
        // ended without settling has to become a different note before it
        // can open another, seed or no seed.
        if note.seed.is_some() && self.wallet.escrow(note.nullifier).await?.is_none() {
            return Ok(note);
        }
        let witness = self.index.witness(&[note.leaf]).await?;
        let path = witness
            .paths
            .into_iter()
            .next()
            .ok_or(EnvelopeError::Unknown)?;
        let reseeded = self.wallet.reseed(&note, path, now).await?;
        let prepared = self.prover.transfer(reseeded.transaction).await?;
        tracing::debug!(root = ?prepared.proof.public.root, "reseed proved");
        let minted = match self.broadcast.submit(reseeded.session, prepared.calldata).await {
            Ok(()) => self.landed(reseeded.session).await,
            Err(refused) => Err(refused.into()),
        };
        if let Err(refused) = minted {
            // The reseed is what spends the wallet note, so this is where the
            // pool first says it is gone. Retiring it here is what stops the
            // next attempt reaching for the same one.
            if matches!(refused, EnvelopeError::Chain(ChainError::Spent)) {
                self.wallet.retire(note.nullifier).await?;
            }
            return Err(refused);
        }
        self.placed(reseeded.session).await
    }

    /// Waits for the index to place a note the chain has already accepted.
    ///
    /// Landing and being indexed are different moments: the sync loop reads a
    /// block after it is mined, and no path can be built before it has.
    async fn placed(&self, commitment: Field) -> Result<Held, EnvelopeError> {
        // One reading, held for the wait: a timeout is a stopwatch, and the
        // chain's clock is only load-bearing where a deadline is.
        let now = self.broadcast.timestamp().await?;
        let since = Instant::now();
        loop {
            self.wallet.reconcile(now).await?;
            if let Some(note) = self.wallet.by_commitment(commitment).await? {
                return Ok(note);
            }
            if since.elapsed() > PATIENCE {
                return Err(EnvelopeError::Abandoned);
            }
            sleep(POLL).await;
        }
    }

    /// Waits for a submitted call to reach the chain.
    ///
    /// The lifecycle is advanced by the sync loop, so this only reads; a call
    /// that is replaced or dropped never landed, and whatever assumed it did
    /// has to be abandoned rather than retried onto a different note.
    async fn landed(&self, key: Field) -> Result<(), EnvelopeError> {
        let since = Instant::now();
        loop {
            match self.broadcast.landed(key).await? {
                Some(Landed::Confirmed { .. }) => return Ok(()),
                Some(Landed::Failed(reason)) => {
                    return Err(ChainError::refusal(reason).into());
                }
                Some(Landed::Dropped) => return Err(EnvelopeError::Abandoned),
                None if since.elapsed() > PATIENCE => return Err(EnvelopeError::Abandoned),
                None => sleep(POLL).await,
            }
        }
    }

    /// Seals the delegation and hands it over.
    ///
    /// The path travels with it: the pool keeps every root it has reached, so
    /// one taken now never expires, and the enclave needs no chain access of
    /// its own.
    async fn deliver(
        &self,
        note: &Held,
        envelope: &Envelope,
        agreement: &Agreement,
        change_seed: &Secret,
        session: Session,
    ) -> Result<(), EnvelopeError> {
        let witness = self.index.witness(&[note.leaf]).await?;
        let path = witness.paths.first().ok_or(EnvelopeError::Unknown)?;
        let handover = Handover {
            seed: seed_of(note)?,
            value: note.value,
            asset: note.asset,
            leaf: note.leaf,
            siblings: path.siblings,
            root: witness.root,
            change_seed: Secret::from_bytes(change_seed.to_bytes())
                .map_err(|_| WalletError::Owner)?,
            view: self.wallet.view(),
            seller: envelope.seller,
            deadline: envelope.deadline,
            pool: self.terms.pool.address(),
            chain_id: self.terms.pool.chain_id(),
            node: Address::ZERO,
            tee_signer: Address::ZERO,
        };
        let sealed = Recipient::accept(
            agreement.handover_key,
            &self.terms.pool,
            agreement.signer,
            &agreement.announcement,
        )
        .map_err(|_| EnclaveError::Refused("the enclave's key is not vouched for".into()))?
        .seal(&handover.to_bytes().map_err(|_| WalletError::Owner)?)
        .map_err(|_| EnclaveError::Refused("the delegation does not seal".into()))?;
        Ok(self.enclave.accept(sealed, session).await?)
    }
}

/// The seed a session note is delegated by. A note without one belongs to
/// the wallet's own key and must be split before it can be handed over.
fn seed_of(note: &Held) -> Result<Secret, EnvelopeError> {
    note.seed
        .as_ref()
        .map(|seed| Secret::from_bytes(seed.to_bytes()))
        .transpose()
        .map_err(|_| WalletError::Owner)?
        .ok_or(EnvelopeError::Unknown)
}

/// Whether a refusal is one a fresh envelope would fix.
const fn replaceable(refused: &EnclaveError) -> bool {
    matches!(
        refused,
        EnclaveError::CeilingReached | EnclaveError::Unknown
    )
}

/// Reads a whole answer out of the pieces it arrives in.
///
/// For callers that wanted one rather than a stream: a request that asked
/// for no streaming, and anything measuring what a session cost.
///
/// # Errors
///
/// Returns [`EnclaveError`] when a piece refuses, or the stream ends without
/// saying what the call cost.
pub async fn collected(
    mut pieces: BoxStream<'static, Result<Piece, EnclaveError>>,
) -> Result<Answered, EnclaveError> {
    let mut completion = Vec::new();
    let mut metered = None;
    while let Some(piece) = pieces.next().await {
        match piece? {
            Piece::Body(bytes) => completion.extend_from_slice(&bytes),
            Piece::Billed(bill) => metered = Some(bill),
        }
    }
    Ok(Answered {
        completion,
        metered: metered
            .ok_or_else(|| EnclaveError::Refused("an answer with no bill".into()))?,
    })
}

/// Mirrors `Pool.MAX_LOCK`: the pool refuses a longer reservation, and a
/// rejected lock costs the gas to find that out.
const MAX_LOCK: u64 = 3_600;
