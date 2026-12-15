# Judge path — ProofLedger in 2 minutes, no wallet

Everything below is a plain web page. No wallet, no sign-in, no install.
The seeded data is labelled demo data; the score arithmetic is real.

## 0:00 — Open the realm (30 seconds)

**https://onyx.testnets.gno.land/r/g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h/proofledger**

You should see, on one page:

- The one-paragraph explanation of the countersignature model.
- **Leaderboard**: 1 worker ("Raish demo"), **score 225**, 1 approved,
  0 finalized, 1 unique client, 200 rows checked.
- **Latest receipts**: `#1 [pending]` sales data cleaning (50,000 rows,
  312 faults) and `#0 [approved]` invoice extraction (200 rows, 9 faults).
- **How the score works**: the full formula, published on-chain.

## 0:30 — Open receipt #0, the approved one (30 seconds)

Append `:receipt/0` to the realm URL (gnoweb Render path syntax), i.e.
`.../proofledger:receipt/0`. Check:

- Status **approved, rating 5/5** — the named client counter-signed.
- The deliverable fingerprint, kind (`invoice-extraction`), and the
  quantitative quality checks: **200 rows checked, 9 faults found,
  totals reconciled: true**.
- Worker and client are **different addresses** — self-approval is
  structurally impossible, not just discouraged.

Receipt `#1` (`:receipt/1`) is the pending counterpart: registered,
waiting on the client inside the 14-day dispute window, earning **zero**
score until the client acts or the window lapses.

## 1:00 — Open the worker page (20 seconds)

Append `:worker/g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h`. This is the
portable record a freelancer links from GitHub/Contra/Fiverr: score,
approved/finalized/pending counts, unique clients, average rating, rows
checked — plus every receipt behind those numbers.

## 1:20 — Recompute the score by hand (20 seconds)

From receipt #0 alone (receipt #1 is pending and scores nothing):

| Component | Math | Points |
|---|---|---|
| Approved receipt | 1 × 100 | 100 |
| Unique client | 1 × 15 | 15 |
| Average rating | 5.0 × 20 | 100 |
| Rows checked | 200 ÷ 1000 | 0 |
| Reconciled totals | 1 × 10 | 10 |
| **Total** | | **225** |

That is exactly the leaderboard number. The formula is fixed in
`ScoreOf` in `proofledger.gno` and published in `Render()`; anyone can
recompute any worker's score from the receipts themselves.

## 1:40 — What the chain refuses (20 seconds)

Every one of these panics with a specific reason and is covered by a
named test in `proofledger_test.gno`:

- **Self-approval** — `CreateReceipt` rejects `client == worker`
  (`TestSelfApprovalImpossible`).
- **Stranger approval/dispute** — only the named client can approve or
  dispute (`TestOnlyClientCanApproveOrDispute`).
- **Double approval** — transitions are one-way; an approved receipt
  cannot be approved, disputed, or finalized again
  (`TestDoubleApproveRejected`).
- **Late dispute** — after the 14-day window the client can no longer
  dispute (`TestFinalizeAfterWindowOnly`).
- **Early finalize** — the worker cannot finalize before the window
  lapses (`TestFinalizeAfterWindowOnly`).
- **Markdown injection** — all user text is stripped of markdown/control
  characters and URL/@mention autolinking is defused before storage, so
  `Render()` output and the exportable badge cannot be injected
  (`TestMarkdownInjectionStripped`, `TestBadgeInjectionSafe`).
- **Silence farming** — a silence-finalized receipt scores 60, carries no
  rating, and deliberately does **not** earn the unique-client bonus, so
  naming fake clients and waiting out the window cannot manufacture the
  strongest signal in the system (`TestFinalizeAfterWindowOnly`,
  `TestUniqueClientsAndCaps`).
- **Evidence swapping** — dispute evidence fingerprints are write-once
  per party and immutable (`TestDisputeEvidence`).
- **Rating abuse** — ratings outside 1–5 are rejected
  (`TestRatingBounds`); impossible quality numbers (faults > rows) are
  rejected (`TestInputValidation`).

## Verify it yourself (optional, ~1 minute with the Gno toolchain)

```bash
git clone https://github.com/RaishAnwar/proofledger
cd proofledger
export GNOROOT=/path/to/gno-source   # gno v1.9.0 stdlib
gno lint .
gno test -v .    # 20 tests: happy paths + every refusal above
```

Zero external dependencies — Gno standard library only, single `addpkg`
deploy.

## Deployment status, stated plainly

- **Onyx testnet: live now** at the link above, deployed at height
  1873407 (deploy tx `PkXg5yLy64ecQGginDBVWeFvjU6f7n1bIg8PQMQ7m5k=`),
  seeded with the labelled demo profile, 2 receipts, and 1 client
  approval (5/5) you just inspected.
- **Mainnet: pending the organizers' GNOT batch.** The judged version is
  the mainnet deployment at the same path,
  `gno.land/r/g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h/proofledger`,
  from this exact repo code. It will be deployed as soon as the batch
  lands, before the 18 Dec 01:00 UTC deadline.
- **One honest version note:** Gno package paths are immutable —
  `addpkg` to an existing realm path is rejected (`package already
  exists`) — so the Onyx realm runs the version deployed at height
  1873407. This repo's current code adds read-only Render views
  (`badge/{addr}`, `stats`, `kind/{kind}`, `client/{addr}`,
  `search/{term}`), receipt timestamps/dispute countdown, and dispute
  evidence fingerprints on top of the same core state machine, score
  formula, and refusal rules you verified above. Those additions are
  covered by the 20 tests and ship in the mainnet deployment; they add
  no stored state and cannot move the score. The core you can click
  today — register, counter-sign, dispute, silence-finalize, score — is
  identical in both versions.
