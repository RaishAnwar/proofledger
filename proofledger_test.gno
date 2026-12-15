package proofledger

import (
	"crypto/bech32"
	"strings"
	"testing"
)

// testAddr derives a deterministic valid g1 address from a name,
// mirroring gno.land/p/nt/testutils without taking the dependency.
func testAddr(name string) address {
	b := []byte("____________________")
	copy(b[:], name)
	converted, err := bech32.ConvertBits(b, 8, 5, true)
	if err != nil {
		panic(err)
	}
	enc, err := bech32.Encode("g", converted)
	if err != nil {
		panic(err)
	}
	return address(enc)
}

var (
	worker   = testAddr("worker-raish")
	client   = testAddr("client-acme")
	client2  = testAddr("client-globex")
	stranger = testAddr("stranger")
)

func reset() {
	receipts = nil
	profiles = map[string]*Profile{}
	byWorker = map[string][]int{}
}

func as(cur realm, addr address) {
	testing.SetRealm(testing.NewUserRealm(addr))
	_ = cur
}

// mustPanic runs fn and fails the test if it does not panic/abort.
// revive() is Gno's builtin for capturing a panic value, including
// aborts from crossed realm calls — the same mechanism
// gno.land/p/nt/uassert's AbortsWithMessage is built on. Plain
// defer/recover does not catch cross-realm aborts.
func mustPanic(t *testing.T, label string, fn func()) {
	t.Helper()
	if r := revive(fn); r == nil {
		t.Fatalf("%s: expected panic, got none", label)
	}
}

func TestApproveHappyPathAndScore(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	RegisterProfile(cross(cur), "Raish", "SQL, Python, data cleaning")
	id := CreateReceipt(cross(cur), client,
		"Invoice extraction, March batch", "invoice-extraction",
		"sha256:abc123", "200 invoices to CSV, totals checked",
		200, 9, true)
	if id != 0 {
		t.Fatalf("first receipt id = %d, want 0", id)
	}
	if ScoreOf(worker) != 0 {
		t.Fatalf("pending receipt must score 0, got %d", ScoreOf(worker))
	}

	as(cur, client)
	ApproveReceipt(cross(cur), id, 5)

	// 100 approved + 15 unique client + 100 rating(5x20) + 0 rows(200/1000)
	// + 10 reconciled = 225
	if got := ScoreOf(worker); got != 225 {
		t.Fatalf("score = %d, want 225", got)
	}
	if !strings.Contains(GetReceipt(id), "approved") {
		t.Fatalf("receipt should render approved: %s", GetReceipt(id))
	}
	if !strings.Contains(Render(""), "Raish") {
		t.Fatalf("leaderboard should show worker name:\n%s", Render(""))
	}
	if !strings.Contains(Render("receipt/0"), "Invoice extraction") {
		t.Fatalf("receipt page missing title")
	}
	if !strings.Contains(Render("worker/"+worker.String()), "score: 225") {
		t.Fatalf("worker page missing score:\n%s", Render("worker/"+worker.String()))
	}
}

func TestSelfApprovalImpossible(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	mustPanic(t, "client == worker", func() {
		CreateReceipt(cross(cur), worker, "x", "other", "fp", "", 0, 0, false)
	})
	mustPanic(t, "empty client", func() {
		CreateReceipt(cross(cur), address(""), "x", "other", "fp", "", 0, 0, false)
	})
}

func TestOnlyClientCanApproveOrDispute(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	id := CreateReceipt(cross(cur), client, "SQL report", "sql-report", "fp1", "", 1000, 3, true)

	as(cur, stranger)
	mustPanic(t, "stranger approve", func() { ApproveReceipt(cross(cur), id, 5) })
	mustPanic(t, "stranger dispute", func() { DisputeReceipt(cross(cur), id, "nope") })

	as(cur, worker)
	mustPanic(t, "worker approves own receipt", func() { ApproveReceipt(cross(cur), id, 5) })

	// state untouched by failed attempts
	if receipts[id].Status != StatusPending {
		t.Fatalf("status changed by unauthorized calls: %s", receipts[id].Status)
	}
}

func TestDoubleApproveRejected(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	id := CreateReceipt(cross(cur), client, "Dashboard", "dashboard", "fp2", "", 0, 0, false)
	as(cur, client)
	ApproveReceipt(cross(cur), id, 4)
	mustPanic(t, "second approve", func() { ApproveReceipt(cross(cur), id, 5) })
	mustPanic(t, "dispute after approve", func() { DisputeReceipt(cross(cur), id, "late") })
	// aggregates credited exactly once
	if profiles[worker.String()].Approved != 1 {
		t.Fatalf("approved count = %d, want 1", profiles[worker.String()].Approved)
	}
}

func TestRatingBounds(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	id := CreateReceipt(cross(cur), client, "Chatbot", "chatbot", "fp3", "", 0, 0, false)
	as(cur, client)
	mustPanic(t, "rating 0", func() { ApproveReceipt(cross(cur), id, 0) })
	mustPanic(t, "rating 6", func() { ApproveReceipt(cross(cur), id, 6) })
	ApproveReceipt(cross(cur), id, 1) // lowest valid rating still works
}

func TestDisputeRespondResolve(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	id := CreateReceipt(cross(cur), client, "Data cleaning", "data-cleaning", "fp4", "", 5000, 40, false)

	as(cur, client)
	DisputeReceipt(cross(cur), id, "duplicates remain in column B")
	if ScoreOf(worker) != 0 {
		t.Fatalf("open dispute must not score positive, got %d", ScoreOf(worker))
	}
	mustPanic(t, "approve while disputed", func() { ApproveReceipt(cross(cur), id, 5) })
	mustPanic(t, "dispute twice", func() { DisputeReceipt(cross(cur), id, "again") })

	as(cur, stranger)
	mustPanic(t, "stranger responds", func() { RespondToDispute(cross(cur), id, "hi") })

	as(cur, worker)
	RespondToDispute(cross(cur), id, "fixed: dedupe key now includes column B, new fingerprint fp4b")
	mustPanic(t, "worker resolves own dispute", func() { ResolveDispute(cross(cur), id, 5) })

	as(cur, client)
	ResolveDispute(cross(cur), id, 4)
	// 100 + 15 + 80 rating + 5 rows(5000/1000) = 200
	if got := ScoreOf(worker); got != 200 {
		t.Fatalf("score after resolve = %d, want 200", got)
	}
	if !strings.Contains(GetReceipt(id), "duplicates remain") {
		t.Fatalf("dispute history must stay on record")
	}
}

func TestFinalizeAfterWindowOnly(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	id := CreateReceipt(cross(cur), client, "Automation script", "automation", "fp5", "", 10000, 0, true)

	mustPanic(t, "finalize inside window", func() { FinalizeReceipt(cross(cur), id) })

	// 14 days at 5s/block = 241920 blocks; skip past it.
	testing.SkipHeights(241921)

	as(cur, client)
	mustPanic(t, "dispute after window", func() { DisputeReceipt(cross(cur), id, "too late") })
	mustPanic(t, "client finalizes", func() { FinalizeReceipt(cross(cur), id) })

	as(cur, worker)
	FinalizeReceipt(cross(cur), id)
	// 60 finalized + 10 rows + 10 reconciled = 80; no rating and NO
	// unique-client bonus (client never signed)
	if got := ScoreOf(worker); got != 80 {
		t.Fatalf("finalized score = %d, want 80", got)
	}
	mustPanic(t, "finalize twice", func() { FinalizeReceipt(cross(cur), id) })
}

func TestInputValidation(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	mustPanic(t, "unknown kind", func() {
		CreateReceipt(cross(cur), client, "x", "nft-flipping", "fp", "", 0, 0, false)
	})
	mustPanic(t, "empty title", func() {
		CreateReceipt(cross(cur), client, "   ", "other", "fp", "", 0, 0, false)
	})
	mustPanic(t, "empty fingerprint", func() {
		CreateReceipt(cross(cur), client, "x", "other", "", "", 0, 0, false)
	})
	mustPanic(t, "negative rows", func() {
		CreateReceipt(cross(cur), client, "x", "other", "fp", "", -1, 0, false)
	})
	mustPanic(t, "faults exceed rows", func() {
		CreateReceipt(cross(cur), client, "x", "other", "fp", "", 10, 11, false)
	})
	mustPanic(t, "faults without rows", func() {
		CreateReceipt(cross(cur), client, "x", "other", "fp", "", 0, 1, false)
	})
	mustPanic(t, "oversized title", func() {
		CreateReceipt(cross(cur), client, strings.Repeat("a", 200), "other", "fp", "", 0, 0, false)
	})
	if GetReceipt(999) != "receipt 999 does not exist" {
		t.Fatalf("GetReceipt(999) should return not-found string, got %q", GetReceipt(999))
	}
	if ReceiptCount() != 0 {
		t.Fatalf("invalid creates must not store receipts, count=%d", ReceiptCount())
	}
}

func TestMarkdownInjectionStripped(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	RegisterProfile(cross(cur), "Evil|Name](http://x)", "a|b")
	id := CreateReceipt(cross(cur), client,
		"Title | with [link](http://evil) <script>", "other", "fp|6", "line1\nline2", 0, 0, false)
	as(cur, client)
	ApproveReceipt(cross(cur), id, 5)
	home := Render("")
	if strings.Contains(home, "http://evil") || strings.Contains(home, "<script>") {
		t.Fatalf("injection survived into Render:\n%s", home)
	}
	if strings.Contains(receipts[id].Title, "|") {
		t.Fatalf("pipe survived in stored title: %q", receipts[id].Title)
	}
}

func TestUniqueClientsAndCaps(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	// Three approvals from the same client: unique-client bonus counts once.
	for i := 0; i < 3; i++ {
		id := CreateReceipt(cross(cur), client, "Job", "sql-report", "fp", "", 100000, 0, true)
		as(cur, client)
		ApproveReceipt(cross(cur), id, 5)
		as(cur, worker)
	}
	// One from a second client.
	id := CreateReceipt(cross(cur), client2, "Job", "sql-report", "fp", "", 0, 0, false)
	as(cur, client2)
	ApproveReceipt(cross(cur), id, 5)

	// approved 4*100=400; unique 2*15=30; rating 100;
	// rows 300000/1000=300 capped 50; reconciled 3*10=30 => 610
	if got := ScoreOf(worker); got != 610 {
		t.Fatalf("score = %d, want 610", got)
	}
}

func TestRenderUnknownPaths(t *testing.T) {
	reset()
	if !strings.Contains(Render("receipt/42"), "not found") {
		t.Fatalf("unknown receipt path should say not found")
	}
	if !strings.Contains(Render("worker/"+stranger.String()), "No record") {
		t.Fatalf("unknown worker path should say no record")
	}
	if !strings.Contains(Render(""), "No countersigned work yet") {
		t.Fatalf("empty leaderboard message missing")
	}
	unknown := Render("bogus/[x](http://evil)")
	if !strings.Contains(unknown, "Unknown page") || strings.Contains(unknown, "http://evil") {
		t.Fatalf("unknown path must be friendly and not echo the raw path:\n%s", unknown)
	}
}

func TestBadgeRender(cur realm, t *testing.T) {
	reset()
	// Unknown address: friendly message, no badge, raw addr not needed.
	if !strings.Contains(Render("badge/"+stranger.String()), "No record") {
		t.Fatalf("badge for unknown addr should say no record")
	}
	as(cur, worker)
	RegisterProfile(cross(cur), "Raish", "SQL")
	// Profile but no countersigned work yet: badge renders with a warning.
	empty := Render("badge/" + worker.String())
	if !strings.Contains(empty, "no countersigned work") {
		t.Fatalf("empty badge should warn:\n%s", empty)
	}
	id := CreateReceipt(cross(cur), client, "Invoices", "invoice-extraction", "fp", "", 200, 9, true)
	id2 := CreateReceipt(cross(cur), client2, "Invoices 2", "invoice-extraction", "fp", "", 300, 1, true)
	as(cur, client)
	ApproveReceipt(cross(cur), id, 5)
	as(cur, client2)
	ApproveReceipt(cross(cur), id2, 4)

	badge := Render("badge/" + worker.String())
	// score: 200 approved + 30 unique + 90 rating(4.5x20) + 0 rows + 20 reconciled = 340
	for _, want := range []string{
		"ProofLedger verified: Raish", "score 340",
		"2 client-approved receipt(s)", "avg rating 4.5/5",
		"2 unique client(s)", "500 rows checked",
		"[View the on-chain proof](PASTE_YOUR_PROOFLEDGER_WORKER_URL_HERE)",
		"Plain text",
	} {
		if !strings.Contains(badge, want) {
			t.Fatalf("badge missing %q:\n%s", want, badge)
		}
	}
}

func TestBadgeInjectionSafe(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	RegisterProfile(cross(cur), "Evil](http://x) Name", "s")
	id := CreateReceipt(cross(cur), client, "Job", "other", "fp", "", 0, 0, false)
	as(cur, client)
	ApproveReceipt(cross(cur), id, 5)
	badge := Render("badge/" + worker.String())
	if strings.Contains(badge, "http://x") || strings.Contains(badge, "](http") {
		t.Fatalf("injection survived into badge:\n%s", badge)
	}
}

func TestStatsRender(cur realm, t *testing.T) {
	reset()
	empty := Render("stats")
	if !strings.Contains(empty, "No receipts yet") || !strings.Contains(empty, "n/a") {
		t.Fatalf("empty stats should be friendly with n/a rates:\n%s", empty)
	}
	as(cur, worker)
	a := CreateReceipt(cross(cur), client, "A", "sql-report", "fp", "", 1000, 10, true)
	CreateReceipt(cross(cur), client, "B", "sql-report", "fp", "", 2000, 20, false)
	c := CreateReceipt(cross(cur), client2, "C", "chatbot", "fp", "", 0, 0, false)
	as(cur, client)
	ApproveReceipt(cross(cur), a, 5)
	as(cur, client2)
	DisputeReceipt(cross(cur), c, "not what was asked")

	stats := Render("stats")
	for _, want := range []string{
		"| Total receipts | 3 |",
		"| Unique workers | 1 |",
		"| Unique clients | 2 |",
		"| Rows checked (all receipts) | 3000 |",
		"| Faults found (all receipts) | 30 |",
		"| Rows checked (approved + finalized) | 1000 |",
		"100.0%", // countersignature rate 1/(1+0)
		"33.3%",  // dispute rate 1/3
		"| pending | 1 |", "| approved | 1 |", "| disputed | 1 |", "| finalized | 0 |",
		"| sql-report | 2 | 1 | 3000 |",
		"| chatbot | 1 | 0 | 0 |",
		"| dashboard | 0 | 0 | 0 |",
	} {
		if !strings.Contains(stats, want) {
			t.Fatalf("stats missing %q:\n%s", want, stats)
		}
	}
	// Deterministic: same state renders byte-identical stats twice.
	if Render("stats") != stats {
		t.Fatalf("stats render is not deterministic")
	}
}

func TestKindLeaderboard(cur realm, t *testing.T) {
	reset()
	unknown := Render("kind/nft-flipping")
	if !strings.Contains(unknown, "Unknown kind") || !strings.Contains(unknown, "kind/sql-report") {
		t.Fatalf("unknown kind should list valid kinds:\n%s", unknown)
	}
	if !strings.Contains(Render("kind/dashboard"), "No countersigned dashboard work yet") {
		t.Fatalf("empty kind should be friendly")
	}
	worker2 := testAddr("worker-two")
	as(cur, worker)
	RegisterProfile(cross(cur), "Raish", "SQL")
	for i := 0; i < 2; i++ {
		id := CreateReceipt(cross(cur), client, "Report", "sql-report", "fp", "", 5000, 5, true)
		as(cur, client)
		ApproveReceipt(cross(cur), id, 5)
		as(cur, worker)
	}
	// A pending sql receipt and an approved chatbot receipt must not
	// inflate the sql leaderboard.
	CreateReceipt(cross(cur), client, "Pending report", "sql-report", "fp", "", 99999, 0, false)
	chat := CreateReceipt(cross(cur), client, "Bot", "chatbot", "fp", "", 0, 0, false)
	as(cur, client)
	ApproveReceipt(cross(cur), chat, 5)

	as(cur, worker2)
	RegisterProfile(cross(cur), "Second", "SQL")
	id := CreateReceipt(cross(cur), client2, "Report", "sql-report", "fp", "", 9000, 1, false)
	as(cur, client2)
	ApproveReceipt(cross(cur), id, 3)

	page := Render("kind/sql-report")
	if !strings.Contains(page, "4 receipt(s) in this kind (1 pending, 0 disputed)") {
		t.Fatalf("kind header counts wrong:\n%s", page)
	}
	// Raish (2 approved) ranks above Second (1 approved) despite fewer rows.
	if strings.Index(page, "Raish") > strings.Index(page, "Second") {
		t.Fatalf("kind ranking wrong:\n%s", page)
	}
	if !strings.Contains(page, "| 1 | Raish | 2 | 0 | 5.0/5 | 1 | 10000 | 10 |") {
		t.Fatalf("kind row for leader wrong:\n%s", page)
	}
	if Render("kind/sql-report") != page {
		t.Fatalf("kind render is not deterministic")
	}
}

func TestClientPage(cur realm, t *testing.T) {
	reset()
	if !strings.Contains(Render("client/"+stranger.String()), "No record") {
		t.Fatalf("unknown client should say no record")
	}
	as(cur, worker)
	a := CreateReceipt(cross(cur), client, "A", "sql-report", "fp", "", 100, 1, true)
	b := CreateReceipt(cross(cur), client, "B", "dashboard", "fp", "", 0, 0, false)
	CreateReceipt(cross(cur), client, "C", "chatbot", "fp", "", 0, 0, false)
	// Another client's receipt must not leak into this page.
	CreateReceipt(cross(cur), client2, "Other", "other", "fp", "", 0, 0, false)
	as(cur, client)
	ApproveReceipt(cross(cur), a, 5)
	DisputeReceipt(cross(cur), b, "chart is wrong")

	page := Render("client/" + client.String())
	for _, want := range []string{
		"| Receipts naming this client | 3 |",
		"| Unique workers | 1 |",
		"| Counter-signatures given (approved) | 1 |",
		"| Disputes raised | 1 (0 resolved, 1 open) |",
		"| Finalized in silence (never decided) | 0 |",
		"| Awaiting this client's decision | 1 |",
		"100.0%",
	} {
		if !strings.Contains(page, want) {
			t.Fatalf("client page missing %q:\n%s", want, page)
		}
	}
	if strings.Contains(page, "Other") {
		t.Fatalf("another client's receipt leaked:\n%s", page)
	}
	// The worker is not a client on any receipt here.
	if !strings.Contains(Render("client/"+worker.String()), "No record") {
		t.Fatalf("worker-only address should have no client record")
	}
}

func TestReceiptDetailTimestamps(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	id := CreateReceipt(cross(cur), client, "Timed job", "automation", "fp", "", 10, 0, false)
	pending := Render("receipt/" + "0")
	for _, want := range []string{
		"created: ", " UTC", "dispute deadline: ",
		"14 day(s) remaining", "waiting on the named client",
	} {
		if !strings.Contains(pending, want) {
			t.Fatalf("pending receipt missing %q:\n%s", want, pending)
		}
	}
	as(cur, client)
	ApproveReceipt(cross(cur), id, 4)
	approved := GetReceipt(id)
	if !strings.Contains(approved, "decided: ") ||
		!strings.Contains(approved, "counter-signed") ||
		strings.Contains(approved, "dispute deadline") {
		t.Fatalf("approved receipt detail wrong:\n%s", approved)
	}
}

func TestSearchRender(cur realm, t *testing.T) {
	reset()
	if !strings.Contains(Render("search/"), "Give a term") {
		t.Fatalf("empty search should prompt for a term")
	}
	if !strings.Contains(Render("search"), "Give a term") {
		t.Fatalf("bare search path should prompt for a term")
	}
	as(cur, worker)
	RegisterProfile(cross(cur), "Raish", "SQL")
	a := CreateReceipt(cross(cur), client, "Invoice extraction March", "invoice-extraction", "fp", "PDFs to CSV", 200, 9, true)
	CreateReceipt(cross(cur), client, "Sales dashboard", "dashboard", "fp", "", 0, 0, false)
	as(cur, client)
	ApproveReceipt(cross(cur), a, 5)

	// Case-insensitive title match.
	if page := Render("search/INVOICE"); !strings.Contains(page, "1 receipt(s) match") ||
		!strings.Contains(page, "Invoice extraction March") {
		t.Fatalf("title search wrong:\n%s", page)
	}
	// Kind, status, worker-name, and summary matches.
	if !strings.Contains(Render("search/dashboard"), "Sales dashboard") {
		t.Fatalf("kind search failed")
	}
	if !strings.Contains(Render("search/approved"), "Invoice extraction March") {
		t.Fatalf("status search failed")
	}
	if page := Render("search/raish"); !strings.Contains(page, "2 receipt(s) match") {
		t.Fatalf("worker-name search wrong:\n%s", page)
	}
	if !strings.Contains(Render("search/csv"), "Invoice extraction March") {
		t.Fatalf("summary search failed")
	}
	// No match is friendly; a hostile term is sanitized, never echoed raw.
	if !strings.Contains(Render("search/zzzznope"), "No receipts match") {
		t.Fatalf("no-match search should be friendly")
	}
	hostile := Render("search/[x](http://evil)")
	if strings.Contains(hostile, "http://evil") || strings.Contains(hostile, "](") {
		t.Fatalf("search term injection survived:\n%s", hostile)
	}
}

func TestSearchCap(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	for i := 0; i < 25; i++ {
		CreateReceipt(cross(cur), client, "Bulk job", "other", "fp", "", 0, 0, false)
	}
	page := Render("search/bulk")
	if !strings.Contains(page, "25 receipt(s) match") ||
		!strings.Contains(page, "Showing the latest 20 of 25") {
		t.Fatalf("search cap wrong:\n%s", page)
	}
}

func TestDisputeEvidence(cur realm, t *testing.T) {
	reset()
	as(cur, worker)
	id := CreateReceipt(cross(cur), client, "Cleaning", "data-cleaning", "fp", "", 100, 2, false)
	mustPanic(t, "evidence while pending", func() {
		AttachDisputeEvidence(cross(cur), id, "sha256:early")
	})
	as(cur, client)
	DisputeReceipt(cross(cur), id, "duplicates remain")
	as(cur, stranger)
	mustPanic(t, "stranger evidence", func() {
		AttachDisputeEvidence(cross(cur), id, "sha256:stranger")
	})
	as(cur, worker)
	AttachDisputeEvidence(cross(cur), id, "sha256:worker-evidence")
	mustPanic(t, "worker evidence twice", func() {
		AttachDisputeEvidence(cross(cur), id, "sha256:swapped")
	})
	as(cur, client)
	AttachDisputeEvidence(cross(cur), id, "sha256:client-evidence")
	mustPanic(t, "client evidence twice", func() {
		AttachDisputeEvidence(cross(cur), id, "sha256:swapped")
	})
	text := GetReceipt(id)
	if !strings.Contains(text, "worker evidence fingerprint: sha256:worker-evidence") ||
		!strings.Contains(text, "client evidence fingerprint: sha256:client-evidence") {
		t.Fatalf("evidence missing from receipt:\n%s", text)
	}
	// Evidence carries no score weight, and resolution still works.
	if ScoreOf(worker) != 0 {
		t.Fatalf("evidence must not move score, got %d", ScoreOf(worker))
	}
	ResolveDispute(cross(cur), id, 4)
	if !strings.Contains(GetReceipt(id), "accepted the work after resolution") {
		t.Fatalf("resolved receipt explanation wrong:\n%s", GetReceipt(id))
	}
	mustPanic(t, "evidence after resolution", func() {
		AttachDisputeEvidence(cross(cur), id, "sha256:late")
	})
}
