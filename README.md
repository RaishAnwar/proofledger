# ProofLedger

**Client-countersigned work receipts for data freelancers — a Gno.land realm.**

Built for the **Gnome Tavern Hackathon** (DoraHacks × Gno.land), Onyx testnet (`onyx-1`).

> A freelancer's proof of work today is screenshots and platform-locked
> reviews. ProofLedger makes the proof itself on-chain, quantitative, and
> countersigned by the client who received the work.

## Judges: start here (2 minutes, no wallet)

**[JUDGE.md](JUDGE.md)** is the explicit no-wallet path: open the live
Onyx realm, click receipt #0 (client-approved 5/5), open the worker
page, recompute the score of **225** by hand, and see the list of things
the chain refuses (self-approval, stranger approval, double approval,
late dispute, early finalize, markdown injection, silence farming) —
each tied to a named test.

- Live on Onyx testnet:
  https://onyx.testnets.gno.land/r/g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h/proofledger
  (height 1873407, deploy tx `PkXg5yLy64ecQGginDBVWeFvjU6f7n1bIg8PQMQ7m5k=`,
  seeded with labelled demo data: profile + 2 receipts + 1 approval 5/5)
- Mainnet: pending the organizers' GNOT batch; the judged deployment is
  this exact code at the same path,
  `gno.land/r/g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h/proofledger`,
  before the 18 Dec 01:00 UTC deadline. Gno paths are immutable, so the
  Onyx realm runs the version deployed at that height; the badge/stats/
  kind/client/search views and dispute evidence in this repo ship in the
  mainnet version (same core state machine and score; see JUDGE.md).
- Demo video (≤60s): [proofledger-demo.mp4](proofledger-demo.mp4)
- Threat model, invariants, anti-farming caps: [SECURITY.md](SECURITY.md)
- Tests: `gno test -v .` — **20 tests**, happy paths + every failure path.

## Architecture

```mermaid
flowchart LR
    W[Worker] -->|CreateReceipt<br/>fingerprint + rows/faults/reconciled| R[(ProofLedger realm<br/>one-way state machine)]
    C[Named client] -->|ApproveReceipt rating 1-5<br/>or DisputeReceipt within 14d| R
    W -->|FinalizeReceipt<br/>after 14d silence, lower score| R
    W -.->|RespondToDispute +<br/>evidence fingerprint| R
    C -.->|ResolveDispute /<br/>evidence fingerprint| R
    R --> S[ScoreOf<br/>fixed formula, capped components]
    R --> V[Render views, computed not cached<br/>leaderboard · receipt · worker · badge<br/>client · kind · stats · search]
    V --> B[Copy-paste badge on<br/>GitHub / Contra / Fiverr]
    B -->|link back to on-chain record| R
```

One realm, zero external dependencies, no coins held or moved. All
views are read-only `Render` paths computed from the receipts at render
time, so they can never drift from the record — and cannot move the
score.

## Judging-criteria map

| Criterion | Weight | Evidence in this repo |
|---|---|---|
| Technical implementation | 40 | One-way state machine with caller/status/timing guards before any mutation; anti-farming score (unique-client weighting + caps, silence earns no client bonus); injection-safe rendering; deterministic total-order leaderboards; dispute evidence fingerprints (write-once); zero dependencies, single `addpkg`; **20 tests** incl. every failure path — `proofledger.gno`, `proofledger_test.gno`, [SECURITY.md](SECURITY.md) |
| User appeal / retention | 20 | Solves platform-locked reputation for data freelancers; the Render front page *is* the product (no frontend to host); exportable badge puts proof where clients actually look (GitHub/Contra/Fiverr); two-sided trust via `client/{addr}`; retention roadmap below |
| Creativity / originality | 20 | Quantitative QA attestations (rows checked, faults found, totals reconciled) bound to a named client's counter-signature; silence-finalize lifecycle that records work without letting silence farm the strongest signal; not an escrow board, game, or generic notary |
| Documentation & demo | 20 | [JUDGE.md](JUDGE.md) 2-minute no-wallet path with hand-recomputed score; [SECURITY.md](SECURITY.md) threat model + honest limits; this README (design decisions, deploy/seed scripts); ≤60s demo video; live seeded testnet realm with deploy tx hash |

## Retention roadmap (targets, not traction claims)

No users are claimed today — the seeded realm data is labelled demo.
These are the thresholds the build is aimed at, and what ships to earn
each one:

| Horizon | Target | What drives it |
|---|---|---|
| Launch (mainnet) | First real countersigned receipts beyond demo data | Badge distribution: every worker who pastes `badge/{addr}` on GitHub/Contra/Fiverr links back to the realm; per-kind leaderboards give each niche (invoice extraction, SQL reports…) its own front page |
| Month 1 | 10 unique workers with ≥1 approved receipt | Seed from the builder's own freelance profiles; `stats` page makes growth publicly checkable (countersignature rate, dispute rate) |
| Month 3 | **50 unique users, 500 transactions** | Client pages turn every approval into a second retained user (clients vet workers, workers vet clients); search + kind pages make the realm a discovery surface, not just a record; hosted SVG badge image generated from the same on-chain numbers |
| Month 6 | Repeat-client rate visible in `stats`; first escrow-companion pilot | Optional escrow realm releasing payment on `ApproveReceipt` (separate realm, this one's invariants untouched); endorsements only if farm-proof (approved-receipt clients only, unique-endorser weighted, capped) |

## The problem

Freelance marketplaces own your reputation. Leave the platform and your
history stays behind; stay, and a single disputed order can bury years of
delivered work. Screenshots of dashboards and "trust me" testimonials prove
nothing — they are trivially faked and impossible to verify.

Data work has a second problem: quality is invisible. "I cleaned your data"
says nothing about how many rows were checked, how many faults were found,
or whether the totals actually reconciled.

## How ProofLedger works

1. **Register** — The worker calls `CreateReceipt` with the deliverable's
   fingerprint (a hash computed off-chain), the named client's address, and
   the quantitative quality checks that were run: rows checked, faults
   found, whether totals reconciled.
2. **Counter-sign** — Only that named client can `ApproveReceipt(id, rating)`
   or `DisputeReceipt(id, reason)`. Approval is the client's on-chain
   signature: *this deliverable, with this fingerprint, was received and
   accepted.*
3. **Dispute fairly** — A disputed receipt earns no score. The worker can
   `RespondToDispute` on the same permanent record; either party can bind
   an evidence fingerprint with `AttachDisputeEvidence(id, hash)` (once
   each, immutable — evidence cannot be swapped after the fact); the
   client can then `ResolveDispute(id, rating)` after a fix. The dispute
   history is never erased.
4. **Silence can't erase work** — If the client does nothing for 14 days,
   the worker can `FinalizeReceipt`. It records delivered work but scores
   less than an approval and carries no rating: silence is weaker evidence
   than a signature.
5. **Take the proof with you** — `Render("badge/{addr}")` emits a
   copy-paste markdown and plain-text badge (score, client-approved
   count, average rating, unique clients, rows checked) for a GitHub,
   Contra, or Fiverr profile, linking back to the on-chain record. The
   badge is the retention hook: reputation you can show where clients
   actually look, verified by a link instead of a screenshot.

## The score

Fixed in code, published on the realm's front page, recomputable by anyone
from the receipts themselves:

| Component | Points |
|---|---|
| Approved receipt | 100 |
| Finalized receipt (no counter-signature) | 60 |
| Unique client | 15 each, capped at 150 |
| Average rating | × 20 (max 100) |
| Rows checked | ÷ 1000, capped at 50 |
| Reconciled-totals receipt | 10 each, capped at 50 |
| Open dispute | −40 each |

Every farmable component is capped, and unique clients are weighted, so one
friendly address cannot manufacture a reputation.

## Design decisions

- **No coins held or moved.** This is a proof layer, not an escrow.
  Custody would add risk without adding proof.
- **Zero external dependencies.** Only the Gno standard library, so the
  realm deploys as a single `addpkg` transaction and cannot break because
  an upstream package changed.
- **Self-approval is structurally impossible.** Client must differ from
  worker; only the client can approve/dispute; every transition is one-way
  and checked for caller, status, and timing before state is touched.
  Double-approval, stranger approval, late dispute, and early finalize all
  panic with a specific reason (all covered by tests).
- **Injection-safe rendering.** All user text is length-capped and stripped
  of markdown/control characters, and bare-URL/@mention autolinking is
  defused before storage, so `Render()` output cannot be injected.
- **Deterministic leaderboard.** Total-order comparator (score → approved →
  address); no map-iteration order leaks into output. The same rule covers
  every grouped view: stats walk a fixed status/kind order, per-kind
  leaderboards rank by approved → finalized → rows → address.
- **Views are computed, not cached.** Stats, per-kind leaderboards, the
  client page, search, and the badge are read-only `Render` paths computed
  from the receipts at render time. They add no stored state, so they can
  never drift from the record — and they cannot move the score.
- **Two-sided trust.** `client/{addr}` shows counter-signatures given,
  disputes raised/resolved, receipts finalized in silence, and decisions
  still owed. A worker can vet a prospective client the same way a client
  vets a worker.
- **No endorsement/vouching (deliberate).** A generic vouch is the most
  farmable signal in any reputation system — sybil addresses vouching for
  each other — and would dilute the one signal that is hard to fake here:
  a named client counter-signing a specific fingerprinted deliverable.
  Ratings already capture client sentiment, bound to real receipts. If
  endorsements ever ship, they must be restricted to clients with
  approved receipts, unique-endorser weighted, and capped like every
  other score component.

Honest limitation: two colluding addresses can countersign fake work — true
of every reputation system. ProofLedger raises the cost (unique-client
weighting, caps, permanent dispute history) rather than pretending to
eliminate it.

## Functions

| Function | Who | What |
|---|---|---|
| `RegisterProfile(name, skills)` | worker | public name/skills for the leaderboard |
| `CreateReceipt(client, title, kind, fingerprint, summary, rowsChecked, faultsFound, totalsReconciled)` | worker | register a deliverable; returns receipt ID |
| `ApproveReceipt(id, rating)` | named client | counter-sign, rating 1–5 |
| `DisputeReceipt(id, reason)` | named client | contest within 14 days |
| `RespondToDispute(id, response)` | worker | reply on the permanent record |
| `AttachDisputeEvidence(id, evidenceHash)` | worker or named client | bind an evidence fingerprint to an open dispute, once per party, immutable |
| `ResolveDispute(id, rating)` | named client | accept after a fix |
| `FinalizeReceipt(id)` | worker | close after 14 days of client silence |
| `ScoreOf(addr)` / `ProfileOf(addr)` / `GetReceipt(id)` | anyone | read-only views |
| `Render(path)` | anyone | see Render paths below |

### Render paths

| Path | What |
|---|---|
| `""` | leaderboard, latest receipts, score formula, how to use it |
| `receipt/{id}` | one receipt in full: status explanation, created/decided timestamps (UTC), dispute deadline + days remaining while pending, dispute/evidence record |
| `worker/{addr}` | one worker's aggregate record and receipts |
| `badge/{addr}` | exportable copy-paste proof badge (markdown + plain text) for GitHub/Contra/Fiverr |
| `client/{addr}` | one client's counter-signatures, disputes raised/resolved, silence-finalized, decisions owed |
| `kind/{kind}` | per-kind leaderboard (e.g. `kind/invoice-extraction`) |
| `stats` | realm totals: receipts by status/kind, rows/faults, unique workers/clients, countersignature and dispute rates |
| `search/{term}` | case-insensitive substring search over title, summary, kind, status, worker name (latest 20) |

Kinds: `data-cleaning`, `invoice-extraction`, `sql-report`, `dashboard`,
`chatbot`, `automation`, `other`.

## Run it locally

Requires the Gno toolchain (developed against **gno v1.9.0**; the realm
uses the current `cur realm` API) and a Gno source tree for the standard
library (`GNOROOT`).

```bash
export GNOROOT=/path/to/gno-source
gno fmt -w .
gno lint .
gno test -v .     # 20 tests: happy paths + every failure path
```

## Deploy to Onyx testnet

Realm path: `gno.land/r/g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h/proofledger`
Live on Onyx testnet: https://onyx.testnets.gno.land/r/g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h/proofledger
(deployed at height 1873407, seeded with labelled demo receipts — one client-approved 5/5, one pending)

Note: Gno package paths are immutable — `addpkg` to an existing public
realm path is rejected (`package already exists`), so the Onyx deployment
runs the version deployed at that height. The badge/stats/kind/client/
search views and dispute evidence in this repo are the current code,
tested locally (20 tests) and ready for the mainnet deployment, which is
the judged version.

1. Fund the deployer address from https://faucet.gno.land (Onyx, 100 GNOT
   per claim; hCaptcha — a human step). Deploy + storage deposit needs
   well under 1 GNOT.
2. Run `./deploy.sh` (see script header for the proxy note if your network
   requires an egress proxy), or directly:

```bash
gnokey maketx addpkg \
  -pkgpath gno.land/r/g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h/proofledger \
  -pkgdir . \
  -gas-fee 5000ugnot -gas-wanted 50000000 \
  -broadcast -chainid onyx-1 \
  -remote https://rpc.onyx.testnets.gno.land:443 \
  proofledger-deploy
```

3. Seed demo data with `seed.sh` (registers a profile and two receipts,
   approves one from a second demo key) so the leaderboard is alive for
   judges. Demo data is labelled as demo in the receipt titles.

## Roadmap

Shipped in the current code: exportable proof badge (`badge/{addr}`),
per-kind leaderboards (`kind/{kind}`), client record page (`client/{addr}`),
realm stats (`stats`), search (`search/{term}`), receipt timestamps +
dispute-deadline countdown, and dispute evidence fingerprints.

Retention targets and what ships next (escrow companion realm, hosted
SVG badge, farm-proof endorsements only) are in the retention roadmap
near the top of this README. Mainnet deployment at the same realm path
is pending the organizers' GNOT batch and lands before the hackathon
deadline — see JUDGE.md.

## License

MIT. Built with AI assistance under the submitter's direction; every line
reviewed and tested before submission.
