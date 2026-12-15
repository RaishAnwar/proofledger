# Security — ProofLedger

ProofLedger is a **proof layer, not a custodian**: it holds no coins,
moves no coins, and has no admin key, no upgrade path, and no external
package dependencies (Gno standard library only). The attack surface is
therefore narrow: can someone manufacture reputation they did not earn,
corrupt the record, or inject content into `Render()` output?

## Threat model

| Adversary | Goal | Mitigation |
|---|---|---|
| Worker alone | Self-approve fake work | `CreateReceipt` panics if `client == worker`; only the named client can approve/dispute/resolve |
| Worker + fake client addresses | Farm score by naming clients who never respond | Silence-finalized receipts score 60, carry no rating, and earn **no unique-client bonus**; every volume component is capped (table below) |
| Worker + one colluding client | Inflate score with repeated fake approvals | Unique-client weighting (15 each) means one address contributes at most 15 client points total; rating, rows, and reconciled components are capped; the collusion is permanently visible on the worker and client pages |
| Stranger | Approve/dispute/finalize someone else's receipt | Every mutating function checks caller identity against the receipt's worker/client before touching state |
| Client | Dispute after accepting, or dispute forever | Disputes only while pending and inside the 14-day window; approval is final; dispute history is never erased |
| Worker | Finalize early to dodge a dispute | `FinalizeReceipt` panics until the full 14-day window lapses |
| Either party | Swap dispute evidence after seeing the other side | Evidence fingerprints are write-once per party, separate fields, immutable (`AttachDisputeEvidence`) |
| Anyone | Inject markdown/HTML/links into realm pages or the exportable badge | All user text is length-capped and stripped of markdown/control characters; `://` and `@` autolinking defused before storage; unknown Render paths and search terms are never echoed raw; badge re-cleans the display name (defence in depth) |
| Anyone | Spam unbounded storage / Render output | Closed kind set, field length caps, `rowsChecked` capped at 100M, faults ≤ rows enforced, leaderboard/search/client views capped, deterministic total-order sorting (no map-iteration order leaks) |

## Invariants

1. **One-way state machine.** `pending → approved`, `pending → disputed
   → approved`, `pending → finalized`. No transition runs twice; every
   mutating call checks caller, current status, and timing **before**
   mutating state, and panics with a specific reason otherwise.
2. **Counters move exactly once.** Profile aggregates are updated in the
   same transaction as the state transition they belong to, so they
   cannot drift from the receipts. Stats/kind/client/search/badge views
   store nothing — they are computed from receipts at render time.
3. **Score is a pure function of the record.** Fixed formula in
   `ScoreOf`, published in `Render()`, recomputable by anyone from the
   receipts. No admin adjustment, no hidden inputs, never below 0.
4. **Pending and disputed work earns nothing.** Score comes only from
   approved (100) and finalized (60) receipts; an open dispute costs
   −40 until resolved.
5. **Silence is weaker than a signature.** Finalized receipts get no
   rating and no unique-client credit — the strongest signal (a named
   client counter-signing) cannot be farmed by waiting.
6. **No custody, no dependencies.** No coins held or moved; standard
   library only; single `addpkg` deploy. There is nothing to drain and
   no upstream package that can change under the realm.

## Anti-farming caps

| Component | Rate | Cap | Farming cost it imposes |
|---|---|---|---|
| Approved receipt | 100 | — (each needs a distinct client counter-signature act) | A colluding address must sign every fake receipt, on the permanent record |
| Finalized receipt | 60 | — | 14 days per receipt, no rating, no client bonus |
| Unique clients | 15 each | 150 (10 clients) | Breadth of real clients is rewarded; one friend maxes at 15 |
| Average rating | ×20 | 100 (5.0 avg) | One 5★ cannot outweigh volume of approvals |
| Rows checked | ÷1000 | 50 (50k rows) | Inflating row counts past 50k buys nothing |
| Reconciled totals | 10 each | 50 (5 receipts) | Boolean claim, capped hard |
| Open dispute | −40 each | — | Contested work actively hurts until resolved |

## Known limits (stated, not hidden)

- **Colluding addresses.** Two addresses controlled by one person can
  countersign fake work. This is true of every reputation system,
  on-chain or off. ProofLedger raises the cost (unique-client
  weighting, caps, permanent public record of who signed what, client
  pages that expose one-client wonders) rather than pretending to
  eliminate it. It does not claim Sybil resistance beyond that.
- **The fingerprint is an off-chain hash.** The realm stores the
  deliverable's fingerprint; it cannot verify the file's contents.
  Verification is: client received a file, its hash matches the
  receipt, the client signed. Anyone holding the file can re-hash and
  check it against the record.
- **Quality numbers are worker-reported, client-endorsed.** Rows
  checked / faults found / totals reconciled are asserted by the worker
  and become meaningful because the named client counter-signed them —
  a client who disputes those numbers has the dispute path, on record.
- **No identity binding.** Addresses are pseudonymous. The badge links
  an address's record to a profile; proving the profile owner controls
  the address is the usual sign-a-message step, out of scope here.
- **No escrow / no payment enforcement.** Deliberate: custody adds risk
  without adding proof. An escrow companion realm that releases on
  `ApproveReceipt` is on the roadmap, as a separate realm so this one's
  invariants stay untouched.
- **Immutability cuts both ways.** Gno realm paths cannot be redeployed
  over; a bug in a deployed version means a new path. That is why the
  realm is small, dependency-free, and failure-path tested (20 tests).

## Tests

`gno test -v .` — 20 tests covering happy paths and every refusal:
self-approval, stranger approve/dispute, double approval, rating
bounds, dispute→respond→resolve, evidence write-once, early finalize,
late dispute, input validation, markdown/badge injection, unique-client
and cap arithmetic, and every Render path (badge, stats, kind, client,
search + search cap, receipt timestamps, unknown paths).
