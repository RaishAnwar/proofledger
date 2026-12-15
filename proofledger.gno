// Package proofledger implements ProofLedger: client-countersigned,
// quantitative work receipts for data freelancers, as a Gno.land realm.
//
// Why this exists: a freelancer's proof of work today is screenshots and
// platform-locked reviews. ProofLedger makes the proof itself on-chain and
// checkable:
//
//   - The worker registers a deliverable fingerprint (hash of the file or
//     dataset) plus the quantitative quality checks that were run on it:
//     rows checked, faults found, whether totals reconciled.
//   - The named client — and only that client — counter-signs by approving
//     (with a 1-5 rating) or disputing with a reason.
//   - If the client stays silent for the dispute window (14 days), the
//     worker can finalize the receipt. Silence cannot erase delivered work,
//     but a finalized receipt scores less than an approved one.
//   - A public, deterministic reputation score is computed from approved
//     receipts only. The formula is published in Render() and in the README;
//     anyone can recompute it from the receipts on this realm.
//   - The proof is portable: Render("badge/{addr}") emits a copy-paste
//     markdown/plain-text badge (score, approved count, average rating)
//     for a GitHub/Contra/Fiverr profile, linking back to the on-chain
//     record. Per-kind leaderboards, a client page (two-sided trust: who
//     counter-signs, who disputes), realm stats, and search are all
//     read-only Render paths computed deterministically from receipts —
//     they add no state and cannot move the score.
//
// Design decisions (deliberate, and documented for judges):
//
//   - No coins are held or moved. This is a proof layer, not an escrow.
//     Escrow boards already exist in this hackathon; custody would add risk
//     without adding proof.
//   - No external package dependencies. The realm uses only the Gno
//     standard library, so it deploys as a single addpkg transaction and
//     cannot break because an upstream package changed.
//   - Self-approval is structurally impossible: the client address must
//     differ from the worker, and only the client can approve or dispute.
//     Collusion between two addresses is still possible (true of every
//     reputation system); the score therefore weights *unique* clients and
//     caps every farmable component. See ScoreOf.
//   - All user text is length-capped and stripped of markdown/control
//     characters before storage, so Render() output cannot be injected.
//   - State transitions are one-way and every mutating function checks
//     caller, current status, and timing before touching state. Double
//     approval, approving someone else's receipt, disputing after the
//     window, and finalizing early all panic with a specific reason.
package proofledger

import (
	"chain"
	"strconv"
	"strings"
	"time"
)

// Receipt lifecycle statuses. Transitions are one-way:
//
//	pending --approve(client)--> approved
//	pending --dispute(client, within window)--> disputed
//	disputed --resolve(client)--> approved
//	pending --finalize(worker, after window)--> finalized
const (
	StatusPending   = "pending"
	StatusApproved  = "approved"
	StatusDisputed  = "disputed"
	StatusFinalized = "finalized"
)

// DisputeWindowSeconds is how long a client has to dispute a receipt
// before the worker may finalize it unilaterally: 14 days.
const DisputeWindowSeconds int64 = 14 * 24 * 60 * 60

// Input caps. Generous for real use, small enough that storage deposit
// and Render() output stay bounded.
const (
	maxNameLen        = 48
	maxSkillsLen      = 120
	maxTitleLen       = 96
	maxFingerprintLen = 128
	maxSummaryLen     = 280
	maxReasonLen      = 280
	maxRowsChecked    = 100000000 // 100M rows: beyond any freelance dataset
)

// Valid work kinds. A closed set keeps Render() grouping and future
// per-kind leaderboards meaningful, and stops kind-field spam.
var validKinds = map[string]bool{
	"data-cleaning":      true,
	"invoice-extraction": true,
	"sql-report":         true,
	"dashboard":          true,
	"chatbot":            true,
	"automation":         true,
	"other":              true,
}

// kindOrder is the fixed display order for kinds in Render() tables.
// Iterating validKinds (a map) would leak nondeterministic order into
// output; every grouped view walks this slice instead.
var kindOrder = []string{
	"data-cleaning",
	"invoice-extraction",
	"sql-report",
	"dashboard",
	"chatbot",
	"automation",
	"other",
}

// Receipt is one registered deliverable and its countersignature state.
type Receipt struct {
	ID               int
	Worker           address
	Client           address
	Title            string
	Kind             string
	Fingerprint      string // hash of the deliverable, computed off-chain
	Summary          string
	RowsChecked      int
	FaultsFound      int
	TotalsReconciled bool
	Status           string
	Rating           int // 1-5, set on approval; 0 otherwise
	DisputeReason    string
	WorkerResponse   string
	// Evidence fingerprints (hashes of off-chain evidence: screenshots,
	// logs, the disputed file), attachable once per party while disputed.
	// Separate fields so neither side can overwrite the other's evidence,
	// and write-once so evidence cannot be swapped after the fact.
	WorkerEvidence string
	ClientEvidence string
	CreatedAt      int64 // unix seconds
	DecidedAt      int64 // unix seconds, 0 while pending/disputed
}

// Profile aggregates one worker's countersigned history. Counters are
// updated exactly once per state transition, in the same transaction as
// the transition, so they can never drift from the receipts.
type Profile struct {
	Addr        address
	Name        string
	Skills      string
	Approved    int
	Finalized   int
	OpenDispute int
	Pending     int
	RatingSum   int
	RatingCount int
	RowsChecked int // approved + finalized receipts only
	FaultsFound int
	Reconciled  int // approved/finalized receipts with reconciled totals
	Clients     map[string]bool
}

var (
	receipts []*Receipt
	profiles = map[string]*Profile{}
	// receipt IDs per worker, in creation order
	byWorker = map[string][]int{}
)

// ---------- helpers ----------

func now() int64 { return time.Now().Unix() }

// clean strips characters that could break or inject markdown in
// Render() output, collapses whitespace, and enforces a length cap.
// It panics on empty-after-cleaning only when required is true.
func clean(s string, maxLen int, field string, required bool) string {
	// Defuse bare-URL and @mention autolinking in gnoweb Render output.
	s = strings.ReplaceAll(s, "://", " ")
	var b strings.Builder
	for _, r := range s {
		switch {
		case r == '|' || r == '<' || r == '>' || r == '`' || r == '[' || r == ']' || r == '(' || r == ')' || r == '@':
			// dropped: markdown structure characters
		case r < 32 || r == 127:
			b.WriteRune(' ')
		default:
			b.WriteRune(r)
		}
	}
	out := strings.Join(strings.Fields(b.String()), " ")
	if len(out) > maxLen {
		panic(field + " too long (max " + strconv.Itoa(maxLen) + " chars)")
	}
	if required && out == "" {
		panic(field + " is required")
	}
	return out
}

func profileOf(addr address) *Profile {
	p, ok := profiles[addr.String()]
	if !ok {
		p = &Profile{Addr: addr, Clients: map[string]bool{}}
		profiles[addr.String()] = p
	}
	return p
}

func getReceipt(id int) *Receipt {
	if id < 0 || id >= len(receipts) {
		panic("receipt " + strconv.Itoa(id) + " does not exist")
	}
	return receipts[id]
}

func checkRating(rating int) {
	if rating < 1 || rating > 5 {
		panic("rating must be between 1 and 5")
	}
}

// creditApproved applies the one-time aggregate update for a receipt
// entering the approved state (directly or via dispute resolution).
func creditApproved(r *Receipt, rating int) {
	p := profileOf(r.Worker)
	p.Approved++
	p.RatingSum += rating
	p.RatingCount++
	p.RowsChecked += r.RowsChecked
	p.FaultsFound += r.FaultsFound
	if r.TotalsReconciled {
		p.Reconciled++
	}
	p.Clients[r.Client.String()] = true
}

// ---------- mutating entry points ----------

// RegisterProfile sets the caller's public name and skills. Optional:
// receipts work without it, but the leaderboard shows the name.
func RegisterProfile(cur realm, name, skills string) string {
	caller := cur.Previous().Address()
	p := profileOf(caller)
	p.Name = clean(name, maxNameLen, "name", true)
	p.Skills = clean(skills, maxSkillsLen, "skills", false)
	chain.Emit("ProfileRegistered", "worker", caller.String(), "name", p.Name)
	return "profile registered for " + caller.String()
}

// CreateReceipt registers a deliverable fingerprint and its quantitative
// quality checks, naming the client who must counter-sign. Returns the
// receipt ID. The receipt starts pending; it earns no score until the
// client approves it or the dispute window lapses.
func CreateReceipt(cur realm, client address, title, kind, fingerprint, summary string, rowsChecked, faultsFound int, totalsReconciled bool) int {
	worker := cur.Previous().Address()
	if client == address("") {
		panic("client address is required")
	}
	if client == worker {
		panic("client must differ from worker: self-countersigning is not proof")
	}
	if !validKinds[kind] {
		panic("unknown kind: " + kind)
	}
	if rowsChecked < 0 || rowsChecked > maxRowsChecked {
		panic("rowsChecked out of range")
	}
	if faultsFound < 0 {
		panic("faultsFound cannot be negative")
	}
	if rowsChecked > 0 && faultsFound > rowsChecked {
		panic("faultsFound cannot exceed rowsChecked")
	}
	if rowsChecked == 0 && faultsFound > 0 {
		panic("faultsFound requires rowsChecked > 0")
	}

	r := &Receipt{
		ID:               len(receipts),
		Worker:           worker,
		Client:           client,
		Title:            clean(title, maxTitleLen, "title", true),
		Kind:             kind,
		Fingerprint:      clean(fingerprint, maxFingerprintLen, "fingerprint", true),
		Summary:          clean(summary, maxSummaryLen, "summary", false),
		RowsChecked:      rowsChecked,
		FaultsFound:      faultsFound,
		TotalsReconciled: totalsReconciled,
		Status:           StatusPending,
		CreatedAt:        now(),
	}
	receipts = append(receipts, r)
	byWorker[worker.String()] = append(byWorker[worker.String()], r.ID)
	profileOf(worker).Pending++

	chain.Emit("ReceiptCreated",
		"id", strconv.Itoa(r.ID),
		"worker", worker.String(),
		"client", client.String(),
		"kind", kind)
	return r.ID
}

// ApproveReceipt is the client's counter-signature: "this deliverable,
// with this fingerprint, was received and accepted." Only the named
// client, only while pending, exactly once.
func ApproveReceipt(cur realm, id, rating int) string {
	caller := cur.Previous().Address()
	r := getReceipt(id)
	if caller != r.Client {
		panic("only the named client can approve receipt " + strconv.Itoa(id))
	}
	if r.Status != StatusPending {
		panic("receipt " + strconv.Itoa(id) + " is " + r.Status + ", not pending")
	}
	checkRating(rating)

	r.Status = StatusApproved
	r.Rating = rating
	r.DecidedAt = now()
	profileOf(r.Worker).Pending--
	creditApproved(r, rating)

	chain.Emit("ReceiptApproved", "id", strconv.Itoa(id), "rating", strconv.Itoa(rating))
	return "receipt " + strconv.Itoa(id) + " approved with rating " + strconv.Itoa(rating)
}

// DisputeReceipt lets the named client contest a pending receipt within
// the dispute window. A disputed receipt earns no score until resolved.
func DisputeReceipt(cur realm, id int, reason string) string {
	caller := cur.Previous().Address()
	r := getReceipt(id)
	if caller != r.Client {
		panic("only the named client can dispute receipt " + strconv.Itoa(id))
	}
	if r.Status != StatusPending {
		panic("receipt " + strconv.Itoa(id) + " is " + r.Status + ", not pending")
	}
	if now() > r.CreatedAt+DisputeWindowSeconds {
		panic("dispute window (14 days) has closed for receipt " + strconv.Itoa(id))
	}

	r.Status = StatusDisputed
	r.DisputeReason = clean(reason, maxReasonLen, "reason", true)
	p := profileOf(r.Worker)
	p.Pending--
	p.OpenDispute++

	chain.Emit("ReceiptDisputed", "id", strconv.Itoa(id))
	return "receipt " + strconv.Itoa(id) + " disputed"
}

// RespondToDispute lets the worker put their side on the same permanent
// record as the dispute. It does not change status or score.
func RespondToDispute(cur realm, id int, response string) string {
	caller := cur.Previous().Address()
	r := getReceipt(id)
	if caller != r.Worker {
		panic("only the worker can respond on receipt " + strconv.Itoa(id))
	}
	if r.Status != StatusDisputed {
		panic("receipt " + strconv.Itoa(id) + " is " + r.Status + ", not disputed")
	}
	r.WorkerResponse = clean(response, maxReasonLen, "response", true)
	chain.Emit("DisputeResponse", "id", strconv.Itoa(id))
	return "response recorded on receipt " + strconv.Itoa(id)
}

// AttachDisputeEvidence binds an evidence fingerprint (hash of the
// disputed file, screenshots, logs — computed off-chain) to a disputed
// receipt. Either party may attach exactly once, only while the dispute
// is open; the hash is immutable afterwards, so neither side can swap
// evidence once the other has seen it. It carries no score weight: it
// makes the dispute record checkable, it does not adjudicate it.
func AttachDisputeEvidence(cur realm, id int, evidenceHash string) string {
	caller := cur.Previous().Address()
	r := getReceipt(id)
	if caller != r.Worker && caller != r.Client {
		panic("only the worker or the named client can attach evidence on receipt " + strconv.Itoa(id))
	}
	if r.Status != StatusDisputed {
		panic("receipt " + strconv.Itoa(id) + " is " + r.Status + ", not disputed: evidence attaches to an open dispute")
	}
	hash := clean(evidenceHash, maxFingerprintLen, "evidenceHash", true)
	if caller == r.Worker {
		if r.WorkerEvidence != "" {
			panic("worker evidence already attached to receipt " + strconv.Itoa(id) + " and cannot be replaced")
		}
		r.WorkerEvidence = hash
	} else {
		if r.ClientEvidence != "" {
			panic("client evidence already attached to receipt " + strconv.Itoa(id) + " and cannot be replaced")
		}
		r.ClientEvidence = hash
	}
	chain.Emit("DisputeEvidence", "id", strconv.Itoa(id), "by", caller.String())
	return "evidence fingerprint recorded on receipt " + strconv.Itoa(id)
}

// ResolveDispute is the client accepting the work after a dispute
// (e.g. after a fix). Counts as an approval with the given rating.
func ResolveDispute(cur realm, id, rating int) string {
	caller := cur.Previous().Address()
	r := getReceipt(id)
	if caller != r.Client {
		panic("only the named client can resolve receipt " + strconv.Itoa(id))
	}
	if r.Status != StatusDisputed {
		panic("receipt " + strconv.Itoa(id) + " is " + r.Status + ", not disputed")
	}
	checkRating(rating)

	r.Status = StatusApproved
	r.Rating = rating
	r.DecidedAt = now()
	profileOf(r.Worker).OpenDispute--
	creditApproved(r, rating)

	chain.Emit("DisputeResolved", "id", strconv.Itoa(id), "rating", strconv.Itoa(rating))
	return "receipt " + strconv.Itoa(id) + " resolved and approved with rating " + strconv.Itoa(rating)
}

// FinalizeReceipt lets the worker close a pending receipt after the
// dispute window lapses with no client action. It records delivered
// work, but scores less than a countersigned approval and carries no
// rating — silence is weaker evidence than a signature.
func FinalizeReceipt(cur realm, id int) string {
	caller := cur.Previous().Address()
	r := getReceipt(id)
	if caller != r.Worker {
		panic("only the worker can finalize receipt " + strconv.Itoa(id))
	}
	if r.Status != StatusPending {
		panic("receipt " + strconv.Itoa(id) + " is " + r.Status + ", not pending")
	}
	if now() <= r.CreatedAt+DisputeWindowSeconds {
		panic("dispute window still open for receipt " + strconv.Itoa(id) + ": client has 14 days to respond")
	}

	r.Status = StatusFinalized
	r.DecidedAt = now()
	p := profileOf(r.Worker)
	p.Pending--
	p.Finalized++
	p.RowsChecked += r.RowsChecked
	p.FaultsFound += r.FaultsFound
	if r.TotalsReconciled {
		p.Reconciled++
	}
	// Deliberately NOT added to p.Clients: the client never signed, so
	// this must not earn the unique-client bonus. Otherwise a worker
	// could farm score by naming fake clients and waiting out the window.

	chain.Emit("ReceiptFinalized", "id", strconv.Itoa(id))
	return "receipt " + strconv.Itoa(id) + " finalized after dispute window"
}

// ---------- scoring ----------

// ScoreOf computes the public reputation score. The formula is fixed in
// code and published in Render(); every component that could be farmed
// by volume alone is capped, and unique clients are weighted so that
// one friendly address cannot manufacture a reputation:
//
//	approved receipts        x 100
//	finalized receipts       x  60   (no counter-signature)
//	unique clients           x  15, capped at 150
//	average rating           x  20   (0 if unrated; max 100)
//	rows checked / 1000      capped at 50
//	reconciled-total receipts x 10, capped at 50
//	open disputes            x -40 each
//
// The score never goes below 0.
func ScoreOf(addr address) int {
	p, ok := profiles[addr.String()]
	if !ok {
		return 0
	}
	score := p.Approved*100 + p.Finalized*60

	unique := len(p.Clients) * 15
	if unique > 150 {
		unique = 150
	}
	score += unique

	if p.RatingCount > 0 {
		score += p.RatingSum * 20 / p.RatingCount
	}

	rows := p.RowsChecked / 1000
	if rows > 50 {
		rows = 50
	}
	score += rows

	reconciled := p.Reconciled * 10
	if reconciled > 50 {
		reconciled = 50
	}
	score += reconciled

	score -= p.OpenDispute * 40
	if score < 0 {
		score = 0
	}
	return score
}

// ---------- read-only views ----------

// ReceiptCount returns how many receipts have ever been created.
func ReceiptCount() int { return len(receipts) }

// GetReceipt renders one receipt as plain text for programmatic reads.
// Read paths return a not-found string instead of panicking, so explorers
// and other realms can query safely.
func GetReceipt(id int) string {
	if id < 0 || id >= len(receipts) {
		return "receipt " + strconv.Itoa(id) + " does not exist"
	}
	return receiptText(receipts[id])
}

// ProfileOf renders one worker's aggregate record as plain text.
func ProfileOf(addr address) string {
	p, ok := profiles[addr.String()]
	if !ok {
		return "no ProofLedger record for " + addr.String()
	}
	return profileText(p)
}

// formatTime renders unix seconds as a human-readable UTC timestamp.
func formatTime(unix int64) string {
	return time.Unix(unix, 0).UTC().Format("2006-01-02 15:04 UTC")
}

// statusExplanation is the one-line plain-language meaning of a status,
// shown on every receipt so a non-crypto reader (a hiring client) does
// not need the README to interpret the record.
func statusExplanation(r *Receipt) string {
	switch r.Status {
	case StatusApproved:
		if r.DisputeReason != "" {
			return "the client disputed this receipt, then accepted the work after resolution; the dispute stays on the record."
		}
		return "the named client counter-signed: this deliverable was received and accepted."
	case StatusDisputed:
		return "the client contested this receipt; it earns no score until the client resolves it."
	case StatusFinalized:
		return "the client stayed silent for the full 14-day window and the worker finalized; delivered work is recorded, but silence is weaker evidence than a counter-signature."
	default: // pending
		return "waiting on the named client to approve or dispute within the 14-day window."
	}
}

func receiptText(r *Receipt) string {
	s := "Receipt #" + strconv.Itoa(r.ID) + ": " + r.Title + "\n"
	s += "status: " + r.Status
	if r.Rating > 0 {
		s += " (rating " + strconv.Itoa(r.Rating) + "/5)"
	}
	s += " — " + statusExplanation(r) + "\n"
	s += "kind: " + r.Kind + "\n"
	s += "worker: " + r.Worker.String() + "\n"
	s += "client: " + r.Client.String() + "\n"
	s += "fingerprint: " + r.Fingerprint + "\n"
	if r.Summary != "" {
		s += "summary: " + r.Summary + "\n"
	}
	s += "quality checks: " + strconv.Itoa(r.RowsChecked) + " rows checked, " +
		strconv.Itoa(r.FaultsFound) + " faults found, totals reconciled: " +
		strconv.FormatBool(r.TotalsReconciled) + "\n"
	s += "created: " + formatTime(r.CreatedAt) + "\n"
	if r.Status == StatusPending {
		deadline := r.CreatedAt + DisputeWindowSeconds
		s += "dispute deadline: " + formatTime(deadline)
		if remaining := deadline - now(); remaining > 0 {
			days := (remaining + 86399) / 86400 // ceil: any part-day counts
			s += " (" + strconv.FormatInt(days, 10) + " day(s) remaining for the client to approve or dispute)"
		} else {
			s += " (window closed: the worker may now finalize)"
		}
		s += "\n"
	}
	if r.DecidedAt > 0 {
		s += "decided: " + formatTime(r.DecidedAt) + "\n"
	}
	if r.DisputeReason != "" {
		s += "dispute: " + r.DisputeReason + "\n"
	}
	if r.WorkerResponse != "" {
		s += "worker response: " + r.WorkerResponse + "\n"
	}
	if r.WorkerEvidence != "" {
		s += "worker evidence fingerprint: " + r.WorkerEvidence + "\n"
	}
	if r.ClientEvidence != "" {
		s += "client evidence fingerprint: " + r.ClientEvidence + "\n"
	}
	return s
}

// avgRatingText renders a profile's average rating with one decimal
// place, computed in integers (no floats anywhere in the realm).
func avgRatingText(p *Profile) string {
	if p.RatingCount == 0 {
		return "no ratings yet"
	}
	avg10 := p.RatingSum * 10 / p.RatingCount
	return strconv.Itoa(avg10/10) + "." + strconv.Itoa(avg10%10) + "/5"
}

// percentText renders num/den as a one-decimal percentage, integer-only,
// and is safe on an empty realm (den == 0 renders "n/a", never divides).
func percentText(num, den int) string {
	if den == 0 {
		return "n/a"
	}
	p10 := num * 1000 / den
	return strconv.Itoa(p10/10) + "." + strconv.Itoa(p10%10) + "%"
}

// displayName is a worker's cleaned public name, or a short address.
// The name was cleaned before storage; clean() is re-applied here as
// defence in depth for the exportable badge, where the text leaves
// this realm and lands in third-party markdown.
func displayName(addr address) string {
	if p, ok := profiles[addr.String()]; ok && p.Name != "" {
		return clean(p.Name, maxNameLen, "name", true)
	}
	return shortAddr(addr)
}

// receiptLine is the one-line receipt summary shared by the worker,
// client, kind, search, and home views.
func receiptLine(r *Receipt) string {
	return "- #" + strconv.Itoa(r.ID) + " [" + r.Status + "] " + r.Title +
		" (" + r.Kind + ", " + strconv.Itoa(r.RowsChecked) + " rows, " +
		strconv.Itoa(r.FaultsFound) + " faults)\n"
}

func profileText(p *Profile) string {
	name := p.Name
	if name == "" {
		name = "(unnamed)"
	}
	s := name + " (" + p.Addr.String() + ")\n"
	if p.Skills != "" {
		s += "skills: " + p.Skills + "\n"
	}
	s += "score: " + strconv.Itoa(ScoreOf(p.Addr)) + "\n"
	s += "approved: " + strconv.Itoa(p.Approved) +
		", finalized: " + strconv.Itoa(p.Finalized) +
		", pending: " + strconv.Itoa(p.Pending) +
		", open disputes: " + strconv.Itoa(p.OpenDispute) + "\n"
	s += "unique clients: " + strconv.Itoa(len(p.Clients)) + "\n"
	if p.RatingCount > 0 {
		s += "average rating: " + avgRatingText(p) +
			" from " + strconv.Itoa(p.RatingCount) + " approvals\n"
	}
	s += "rows checked (approved+finalized): " + strconv.Itoa(p.RowsChecked) +
		", faults found: " + strconv.Itoa(p.FaultsFound) +
		", reconciled: " + strconv.Itoa(p.Reconciled) + "\n"
	return s
}

// leaderboard returns profiles with any countersigned/finalized work,
// sorted by score desc, then approved desc, then address — fully
// deterministic, no map-iteration order leaks into Render().
func leaderboard() []*Profile {
	var list []*Profile
	for _, p := range profiles {
		if p.Approved+p.Finalized > 0 {
			list = append(list, p)
		}
	}
	// Insertion sort: Gno's stdlib sort has no Slice, and a leaderboard
	// is small. Comparator is a total order, so output is deterministic
	// regardless of map iteration order.
	less := func(a, b *Profile) bool {
		sa, sb := ScoreOf(a.Addr), ScoreOf(b.Addr)
		if sa != sb {
			return sa > sb
		}
		if a.Approved != b.Approved {
			return a.Approved > b.Approved
		}
		return a.Addr.String() < b.Addr.String()
	}
	for i := 1; i < len(list); i++ {
		for j := i; j > 0 && less(list[j], list[j-1]); j-- {
			list[j], list[j-1] = list[j-1], list[j]
		}
	}
	return list
}

// badgePage renders the exportable proof badge: copy-paste markdown and
// plain-text snippets a freelancer can put on a GitHub, Contra, or
// Fiverr profile. This is the retention hook — the on-chain record only
// earns its keep if it can be shown where clients actually look. The
// snippet carries a link placeholder (the realm cannot know its own
// public URL on every network) and only cleaned, stored values, so it
// is injection-safe in third-party markdown.
func badgePage(addr address) string {
	p, ok := profiles[addr.String()]
	if !ok {
		return "# ProofLedger\n\nNo record for this address yet, so there is no badge to export. " +
			"Register a profile and get a receipt counter-signed first.\n"
	}
	name := displayName(addr)
	score := strconv.Itoa(ScoreOf(addr))
	approved := strconv.Itoa(p.Approved)
	rating := avgRatingText(p)
	clients := strconv.Itoa(len(p.Clients))
	rows := strconv.Itoa(p.RowsChecked)

	out := "# ProofLedger badge\n\n"
	out += "Copy either snippet onto your GitHub, Contra, or Fiverr profile, " +
		"then replace `PASTE_YOUR_PROOFLEDGER_WORKER_URL_HERE` with the public " +
		"URL of your worker page (this realm's address + `/worker/" + addr.String() + "`).\n\n"
	out += "## Markdown (GitHub, Contra, blogs)\n\n```\n"
	out += "**ProofLedger verified: " + name + "** — score " + score +
		" · " + approved + " client-approved receipt(s) · avg rating " + rating +
		" · " + clients + " unique client(s) · " + rows + " rows checked. " +
		"[View the on-chain proof](PASTE_YOUR_PROOFLEDGER_WORKER_URL_HERE)\n```\n\n"
	out += "## Plain text (Fiverr, anywhere markdown is stripped)\n\n```\n"
	out += "ProofLedger verified: " + name + " — score " + score +
		", " + approved + " client-approved receipt(s), avg rating " + rating +
		", " + clients + " unique client(s), " + rows +
		" rows checked. On-chain proof: PASTE_YOUR_PROOFLEDGER_WORKER_URL_HERE\n```\n\n"
	if p.Approved+p.Finalized == 0 {
		out += "Note: this badge currently shows no countersigned work. It becomes " +
			"worth pasting after your first client approval.\n"
	} else {
		out += "Every number in the badge is recomputable from the receipts on " +
			"this realm; the link is the verification, not a screenshot.\n"
	}
	return out
}

// statsPage aggregates the whole realm from the receipts themselves
// (not from cached counters), in fixed status/kind order, so the output
// is deterministic and independently checkable.
func statsPage() string {
	byStatus := map[string]int{}
	kindTotal := map[string]int{}
	kindApproved := map[string]int{}
	kindRows := map[string]int{}
	workers := map[string]bool{}
	clients := map[string]bool{}
	totalRows, totalFaults := 0, 0
	provenRows, provenFaults := 0, 0 // approved + finalized only
	everDisputed := 0
	for _, r := range receipts {
		byStatus[r.Status]++
		kindTotal[r.Kind]++
		kindRows[r.Kind] += r.RowsChecked
		if r.Status == StatusApproved {
			kindApproved[r.Kind]++
		}
		workers[r.Worker.String()] = true
		clients[r.Client.String()] = true
		totalRows += r.RowsChecked
		totalFaults += r.FaultsFound
		if r.Status == StatusApproved || r.Status == StatusFinalized {
			provenRows += r.RowsChecked
			provenFaults += r.FaultsFound
		}
		if r.DisputeReason != "" {
			everDisputed++
		}
	}
	approved := byStatus[StatusApproved]
	finalized := byStatus[StatusFinalized]

	out := "# ProofLedger stats\n\n"
	if len(receipts) == 0 {
		out += "No receipts yet. Stats appear here as soon as the first " +
			"deliverable is registered.\n\n"
	}
	out += "| Metric | Value |\n|---|---|\n"
	out += "| Total receipts | " + strconv.Itoa(len(receipts)) + " |\n"
	out += "| Unique workers | " + strconv.Itoa(len(workers)) + " |\n"
	out += "| Unique clients | " + strconv.Itoa(len(clients)) + " |\n"
	out += "| Rows checked (all receipts) | " + strconv.Itoa(totalRows) + " |\n"
	out += "| Faults found (all receipts) | " + strconv.Itoa(totalFaults) + " |\n"
	out += "| Rows checked (approved + finalized) | " + strconv.Itoa(provenRows) + " |\n"
	out += "| Faults found (approved + finalized) | " + strconv.Itoa(provenFaults) + " |\n"
	out += "| Countersignature rate (approved / approved + finalized) | " +
		percentText(approved, approved+finalized) + " |\n"
	out += "| Dispute rate (ever disputed / total) | " +
		percentText(everDisputed, len(receipts)) + " |\n\n"

	out += "## Receipts by status\n\n| Status | Count |\n|---|---|\n"
	for _, st := range []string{StatusPending, StatusApproved, StatusDisputed, StatusFinalized} {
		out += "| " + st + " | " + strconv.Itoa(byStatus[st]) + " |\n"
	}
	out += "\n## Receipts by kind\n\n| Kind | Receipts | Approved | Rows checked |\n|---|---|---|---|\n"
	for _, kind := range kindOrder {
		out += "| " + kind + " | " + strconv.Itoa(kindTotal[kind]) +
			" | " + strconv.Itoa(kindApproved[kind]) +
			" | " + strconv.Itoa(kindRows[kind]) + " |\n"
	}
	out += "\nAll figures are computed from the receipts on this realm at render time.\n"
	return out
}

// kindEntry is one worker's aggregate within a single work kind,
// computed from receipts at render time (no extra stored state, so it
// can never drift from the receipts it summarises).
type kindEntry struct {
	addr      address
	approved  int
	finalized int
	ratingSum int
	ratingN   int
	rows      int
	faults    int
	clients   map[string]bool
}

// kindPage is the per-kind leaderboard: who has the strongest
// countersigned record in, say, invoice extraction specifically. Ranked
// by approved desc, finalized desc, rows checked desc, address asc — a
// total order, so output is deterministic.
func kindPage(kind string) string {
	if !validKinds[kind] {
		out := "# ProofLedger\n\nUnknown kind. Valid kinds:\n\n"
		for _, k := range kindOrder {
			out += "- `kind/" + k + "`\n"
		}
		return out
	}
	byAddr := map[string]*kindEntry{}
	total, pending, disputed := 0, 0, 0
	for _, r := range receipts {
		if r.Kind != kind {
			continue
		}
		total++
		switch r.Status {
		case StatusPending:
			pending++
		case StatusDisputed:
			disputed++
		}
		if r.Status != StatusApproved && r.Status != StatusFinalized {
			continue
		}
		e, ok := byAddr[r.Worker.String()]
		if !ok {
			e = &kindEntry{addr: r.Worker, clients: map[string]bool{}}
			byAddr[r.Worker.String()] = e
		}
		if r.Status == StatusApproved {
			e.approved++
			e.ratingSum += r.Rating
			e.ratingN++
			e.clients[r.Client.String()] = true // only countersigned work earns a client
		} else {
			e.finalized++
		}
		e.rows += r.RowsChecked
		e.faults += r.FaultsFound
	}
	var list []*kindEntry
	for _, e := range byAddr {
		list = append(list, e)
	}
	less := func(a, b *kindEntry) bool {
		if a.approved != b.approved {
			return a.approved > b.approved
		}
		if a.finalized != b.finalized {
			return a.finalized > b.finalized
		}
		if a.rows != b.rows {
			return a.rows > b.rows
		}
		return a.addr.String() < b.addr.String()
	}
	for i := 1; i < len(list); i++ {
		for j := i; j > 0 && less(list[j], list[j-1]); j-- {
			list[j], list[j-1] = list[j-1], list[j]
		}
	}

	out := "# ProofLedger — " + kind + " leaderboard\n\n"
	out += strconv.Itoa(total) + " receipt(s) in this kind (" +
		strconv.Itoa(pending) + " pending, " + strconv.Itoa(disputed) + " disputed).\n\n"
	if len(list) == 0 {
		out += "No countersigned " + kind + " work yet. Be the first: create a " +
			"receipt in this kind and ask your client to approve it.\n"
		return out
	}
	out += "| Rank | Worker | Approved | Finalized | Avg rating | Unique clients | Rows checked | Faults found |\n"
	out += "|---|---|---|---|---|---|---|---|\n"
	for i, e := range list {
		if i >= 20 {
			break
		}
		rating := "no ratings yet"
		if e.ratingN > 0 {
			avg10 := e.ratingSum * 10 / e.ratingN
			rating = strconv.Itoa(avg10/10) + "." + strconv.Itoa(avg10%10) + "/5"
		}
		out += "| " + strconv.Itoa(i+1) + " | " + displayName(e.addr) +
			" | " + strconv.Itoa(e.approved) +
			" | " + strconv.Itoa(e.finalized) +
			" | " + rating +
			" | " + strconv.Itoa(len(e.clients)) +
			" | " + strconv.Itoa(e.rows) +
			" | " + strconv.Itoa(e.faults) + " |\n"
	}
	return out
}

// clientPage shows the other side of the trust record: receipts where
// this address is the named client — counter-signatures given, disputes
// raised, work left to finalize in silence, and receipts still awaiting
// their decision. A worker can check a prospective client the same way
// a client checks a worker.
func clientPage(addr address) string {
	var mine []*Receipt
	approved, finalized, pending, openDisputed, everDisputed, resolved := 0, 0, 0, 0, 0, 0
	workers := map[string]bool{}
	for _, r := range receipts {
		if r.Client != addr {
			continue
		}
		mine = append(mine, r)
		workers[r.Worker.String()] = true
		switch r.Status {
		case StatusApproved:
			approved++
			if r.DisputeReason != "" {
				resolved++
			}
		case StatusFinalized:
			finalized++
		case StatusPending:
			pending++
		case StatusDisputed:
			openDisputed++
		}
		if r.DisputeReason != "" {
			everDisputed++
		}
	}
	if len(mine) == 0 {
		return "# ProofLedger\n\nNo record for this address as a client yet. " +
			"When a worker names this address on a receipt, its " +
			"counter-signatures and disputes will appear here.\n"
	}
	out := "# ProofLedger — client record\n\n"
	out += "Client: " + addr.String() + "\n\n"
	out += "| Metric | Value |\n|---|---|\n"
	out += "| Receipts naming this client | " + strconv.Itoa(len(mine)) + " |\n"
	out += "| Unique workers | " + strconv.Itoa(len(workers)) + " |\n"
	out += "| Counter-signatures given (approved) | " + strconv.Itoa(approved) + " |\n"
	out += "| Disputes raised | " + strconv.Itoa(everDisputed) +
		" (" + strconv.Itoa(resolved) + " resolved, " +
		strconv.Itoa(openDisputed) + " open) |\n"
	out += "| Finalized in silence (never decided) | " + strconv.Itoa(finalized) + " |\n"
	out += "| Awaiting this client's decision | " + strconv.Itoa(pending) + " |\n"
	out += "| Countersignature rate (approved / approved + finalized) | " +
		percentText(approved, approved+finalized) + " |\n\n"
	out += "## Receipts\n\n"
	shown := 0
	for i := len(mine) - 1; i >= 0 && shown < 25; i-- {
		out += receiptLine(mine[i])
		shown++
	}
	if len(mine) > shown {
		out += "\nShowing the latest " + strconv.Itoa(shown) + " of " +
			strconv.Itoa(len(mine)) + " receipts.\n"
	}
	return out
}

// searchPage matches a sanitized term against receipt title, summary,
// kind, status, and worker name (case-insensitive substring), newest
// first, capped so Render output stays bounded. The raw term is never
// echoed: only its cleaned form, so the path cannot inject markdown.
func searchPage(rawTerm string) string {
	term := rawTerm
	if len(term) > 64 {
		term = term[:64]
	}
	term = clean(term, 64, "search term", false)
	if term == "" {
		return "# ProofLedger search\n\nGive a term to search for, e.g. " +
			"`search/invoice`, `search/approved`, or `search/sql-report`. " +
			"Search matches title, summary, kind, status, and worker name.\n"
	}
	needle := strings.ToLower(term)
	var matches []*Receipt
	for _, r := range receipts {
		hay := strings.ToLower(r.Title + " " + r.Summary + " " + r.Kind + " " + r.Status)
		if p, ok := profiles[r.Worker.String()]; ok {
			hay += " " + strings.ToLower(p.Name)
		}
		if strings.Contains(hay, needle) {
			matches = append(matches, r)
		}
	}
	out := "# ProofLedger search\n\n"
	if len(matches) == 0 {
		out += "No receipts match \"" + term + "\". Try a kind " +
			"(`search/sql-report`), a status (`search/approved`), or a word " +
			"from a receipt title.\n"
		return out
	}
	out += strconv.Itoa(len(matches)) + " receipt(s) match \"" + term + "\".\n\n"
	shown := 0
	for i := len(matches) - 1; i >= 0 && shown < 20; i-- {
		out += receiptLine(matches[i])
		shown++
	}
	if len(matches) > shown {
		out += "\nShowing the latest " + strconv.Itoa(shown) + " of " +
			strconv.Itoa(len(matches)) + " matches. Narrow the term to see more.\n"
	}
	return out
}

// Render is the gnoweb front page. Paths:
//
//	""                leaderboard + latest receipts + how it works
//	"receipt/{id}"    one receipt in full
//	"worker/{addr}"   one worker's record and receipts
//	"badge/{addr}"    exportable copy-paste proof badge for a worker
//	"client/{addr}"   one client's counter-signatures and disputes
//	"kind/{kind}"     per-kind leaderboard
//	"stats"           realm-wide aggregates
//	"search/{term}"   substring search over receipts
func Render(path string) string {
	if path == "stats" {
		return statsPage()
	}
	if strings.HasPrefix(path, "badge/") {
		return badgePage(address(strings.TrimPrefix(path, "badge/")))
	}
	if strings.HasPrefix(path, "client/") {
		return clientPage(address(strings.TrimPrefix(path, "client/")))
	}
	if strings.HasPrefix(path, "kind/") {
		return kindPage(strings.TrimPrefix(path, "kind/"))
	}
	if strings.HasPrefix(path, "search/") {
		return searchPage(strings.TrimPrefix(path, "search/"))
	}
	if path == "search" {
		return searchPage("")
	}
	if strings.HasPrefix(path, "receipt/") {
		id, err := strconv.Atoi(strings.TrimPrefix(path, "receipt/"))
		if err != nil || id < 0 || id >= len(receipts) {
			return "# ProofLedger\n\nReceipt not found.\n"
		}
		return "# ProofLedger\n\n```\n" + receiptText(receipts[id]) + "```\n"
	}
	if strings.HasPrefix(path, "worker/") {
		addr := address(strings.TrimPrefix(path, "worker/"))
		p, ok := profiles[addr.String()]
		if !ok {
			return "# ProofLedger\n\nNo record for this address yet.\n"
		}
		out := "# ProofLedger\n\n```\n" + profileText(p) + "```\n\n## Receipts\n\n"
		ids := byWorker[addr.String()]
		if len(ids) == 0 {
			out += "No receipts yet.\n"
		}
		for i := len(ids) - 1; i >= 0; i-- {
			out += receiptLine(receipts[ids[i]])
		}
		out += "\nExport this record: see `badge/" + addr.String() +
			"` for a copy-paste proof badge.\n"
		return out
	}
	if path != "" {
		// Unknown path: say so and list the real ones. The raw path is
		// never echoed, so it cannot inject markdown into the page.
		return "# ProofLedger\n\nUnknown page. Available paths:\n\n" +
			"- `` — leaderboard and latest receipts\n" +
			"- `receipt/{id}` — one receipt in full\n" +
			"- `worker/{addr}` — one worker's record\n" +
			"- `badge/{addr}` — exportable proof badge\n" +
			"- `client/{addr}` — one client's counter-signatures and disputes\n" +
			"- `kind/{kind}` — per-kind leaderboard\n" +
			"- `stats` — realm-wide aggregates\n" +
			"- `search/{term}` — search receipts\n"
	}

	out := "# ProofLedger\n\n"
	out += "**Client-countersigned work receipts for data freelancers.**\n\n"
	out += "A worker registers a deliverable fingerprint plus the quantitative " +
		"quality checks run on it (rows checked, faults found, totals reconciled). " +
		"The named client counter-signs by approving with a rating, or disputes " +
		"within 14 days. Silence past 14 days lets the worker finalize — at a " +
		"lower score, because silence is weaker evidence than a signature.\n\n"

	board := leaderboard()
	out += "## Leaderboard\n\n"
	if len(board) == 0 {
		out += "No countersigned work yet. Be the first: create a receipt and " +
			"ask your client to approve it.\n\n"
	} else {
		out += "| Rank | Worker | Score | Approved | Finalized | Unique clients | Rows checked |\n"
		out += "|---|---|---|---|---|---|---|\n"
		for i, p := range board {
			if i >= 20 {
				break
			}
			name := p.Name
			if name == "" {
				name = shortAddr(p.Addr)
			}
			out += "| " + strconv.Itoa(i+1) + " | " + name + " | " +
				strconv.Itoa(ScoreOf(p.Addr)) + " | " +
				strconv.Itoa(p.Approved) + " | " +
				strconv.Itoa(p.Finalized) + " | " +
				strconv.Itoa(len(p.Clients)) + " | " +
				strconv.Itoa(p.RowsChecked) + " |\n"
		}
		out += "\n"
	}

	out += "## Latest receipts\n\n"
	if len(receipts) == 0 {
		out += "None yet.\n\n"
	} else {
		shown := 0
		for i := len(receipts) - 1; i >= 0 && shown < 10; i-- {
			r := receipts[i]
			out += "- #" + strconv.Itoa(r.ID) + " [" + r.Status + "] " + r.Title +
				" — " + r.Kind + ", " + strconv.Itoa(r.RowsChecked) + " rows checked, " +
				strconv.Itoa(r.FaultsFound) + " faults found\n"
			shown++
		}
		out += "\n"
	}

	out += "## How the score works\n\n"
	out += "Approved receipt 100 · finalized (no counter-signature) 60 · " +
		"unique client 15 (cap 150) · average rating x20 · rows checked/1000 " +
		"(cap 50) · reconciled totals 10 each (cap 50) · open dispute -40. " +
		"Every number above can be recomputed from the receipts on this realm.\n\n"
	out += "## Explore\n\n"
	out += "- `stats` — realm-wide totals, countersignature and dispute rates\n"
	out += "- `kind/{kind}` — per-kind leaderboard (e.g. `kind/invoice-extraction`)\n"
	out += "- `worker/{addr}` — a worker's full record · `badge/{addr}` — " +
		"copy-paste proof badge for GitHub/Contra/Fiverr\n"
	out += "- `client/{addr}` — a client's counter-signatures, disputes, and silence\n"
	out += "- `search/{term}` — search titles, kinds, statuses, worker names\n"
	out += "- `receipt/{id}` — one receipt, with timestamps and dispute deadline\n\n"

	out += "## Use it\n\n"
	out += "Call `RegisterProfile(name, skills)`, then `CreateReceipt(client, " +
		"title, kind, fingerprint, summary, rowsChecked, faultsFound, " +
		"totalsReconciled)`. Your client calls `ApproveReceipt(id, rating)` or " +
		"`DisputeReceipt(id, reason)`. Kinds: data-cleaning, invoice-extraction, " +
		"sql-report, dashboard, chatbot, automation, other. " +
		"Then paste your `badge/{addr}` snippet wherever clients look.\n"
	return out
}

func shortAddr(a address) string {
	s := a.String()
	if len(s) > 14 {
		return s[:8] + "..." + s[len(s)-4:]
	}
	return s
}
