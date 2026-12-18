package controls

import (
	"encoding/hex"
	"errors"
	"strconv"
	"strings"

	"gno.land/p/aib/jsonmd/v0"

	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/avl/v0"
)

// Reader is a read-only view of a Registry: it exposes no mutator and hands
// out values only, so the transfer proxy can give it to anyone (its renders,
// ibcgov's builders, monitors). Its registry pointer is unexported, so no
// other package can reach the Registry's mutators through it.
type Reader struct {
	r *Registry
}

// Valid reports whether the reader views a registry.
func (rd Reader) Valid() bool { return rd.r != nil }

func (rd Reader) route(key string) *Route {
	if rd.r == nil {
		return nil
	}
	return rd.r.Route(key)
}

// Routes lists the route keys.
func (rd Reader) Routes() []string {
	if rd.r == nil {
		return nil
	}
	return rd.r.Keys()
}

// HasRoutes reports whether any route is enrolled, in constant work.
func (rd Reader) HasRoutes() bool { return rd.r != nil && rd.r.HasRoutes() }

// RoutesFrom lists at most n route keys from from on ("" from the first).
func (rd Reader) RoutesFrom(from string, n int) []string {
	if rd.r == nil {
		return nil
	}
	return rd.r.KeysFrom(from, n)
}

// RouteOf is the key of the route whose current client is clientID, or "".
func (rd Reader) RouteOf(clientID string) string {
	if rd.r == nil {
		return ""
	}
	if rt := rd.r.RouteOf(clientID); rt != nil {
		return rt.Key
	}
	return ""
}

// RetiredRouteOf is the key of the route a replacement retired clientID
// from, or "".
func (rd Reader) RetiredRouteOf(clientID string) string {
	if rd.r == nil {
		return ""
	}
	return rd.r.RetiredRouteOf(clientID)
}

// Client is the current client of a route, or "".
func (rd Reader) Client(route string) string {
	if rt := rd.route(route); rt != nil {
		return rt.Client
	}
	return ""
}

// Replaced lists the clients replacements retired from a route, oldest
// first.
func (rd Reader) Replaced(route string) []string {
	if rt := rd.route(route); rt != nil {
		return append([]string{}, rt.Replaced...)
	}
	return nil
}

// SuspectUnsettled is how many send records of a retired client processed
// in its suspect interval are not settled (see Route.SuspectUnsettled).
func (rd Reader) SuspectUnsettled(route, clientID string) int64 {
	if rt := rd.route(route); rt != nil {
		return rt.SuspectUnsettled(clientID)
	}
	return 0
}

// ReopenBlockers is every retired client still blocking the route's
// reopening (see Route.ReopenBlockers): empty when the reopening may apply.
func (rd Reader) ReopenBlockers(route string) []string {
	if rt := rd.route(route); rt != nil {
		return rt.ReopenBlockers()
	}
	return nil
}

// SuspectFrom is the suspect height recorded when a replacement retired
// clientID from the route, and whether one did.
func (rd Reader) SuspectFrom(route, clientID string) (int64, bool) {
	if rt := rd.route(route); rt != nil {
		return rt.SuspectFrom(clientID)
	}
	return 0, false
}

// OpenSends is how many send records of clientID on the route are open.
func (rd Reader) OpenSends(route, clientID string) int64 {
	if rt := rd.route(route); rt != nil {
		return rt.OpenSends(clientID)
	}
	return 0
}

// LossClosed reports whether a route takes no new exposure because a loss
// has no restoring decision (see Route.ExposureClosed).
func (rd Reader) LossClosed(route string) bool {
	if rt := rd.route(route); rt != nil {
		return rt.LossClosed()
	}
	return false
}

// Closed reports whether a replacement closed a route (see Route.IsClosed).
func (rd Reader) Closed(route string) bool {
	if rt := rd.route(route); rt != nil {
		return rt.IsClosed()
	}
	return false
}

// IsFeeCollector reports whether a is the fee collector of any route.
func (rd Reader) IsFeeCollector(a address) bool {
	return rd.r != nil && rd.r.IsFeeCollector(a)
}

// FeeCollector is a route's fee collector, or "".
func (rd Reader) FeeCollector(route string) address {
	if rt := rd.route(route); rt != nil {
		return rt.FeeCollector
	}
	return ""
}

// Denoms lists a route's denoms.
func (rd Reader) Denoms(route string) []string {
	if rt := rd.route(route); rt != nil {
		return rt.Denoms()
	}
	return nil
}

// DenomConfig is a denom's configuration, and whether it is enabled.
func (rd Reader) DenomConfig(route, denom string) (DenomConfig, bool) {
	if rt := rd.route(route); rt != nil {
		if d := rt.Denom(denom); d != nil {
			return d.Config, true
		}
	}
	return DenomConfig{}, false
}

// Totals is a denom's accounting, and whether it is enabled.
func (rd Reader) Totals(route, denom string) (Totals, bool) {
	if rt := rd.route(route); rt != nil {
		if d := rt.Denom(denom); d != nil {
			return d.Totals, true
		}
	}
	return Totals{}, false
}

// TokenShift is the shift of the Ethereum token token on route
// (Route.TokenShift).
func (rd Reader) TokenShift(route, token string) (int, bool) {
	if rt := rd.route(route); rt != nil {
		return rt.TokenShift(token)
	}
	return 0, false
}

// Mirrored is a denom's balance of losses mirrored from Ethereum, in its
// base units (ADR pr6375 §5.5).
func (rd Reader) Mirrored(route, denom string) (Mirrored, bool) {
	if rt := rd.route(route); rt != nil {
		if d := rt.Denom(denom); d != nil {
			return d.Mirror, true
		}
	}
	return Mirrored{}, false
}

// Claim is a claim by packet key.
func (rd Reader) Claim(route, key string) (Claim, bool) {
	if rt := rd.route(route); rt != nil {
		return rt.Claim(key)
	}
	return Claim{}, false
}

// Sweep is a sweep entry by packet key.
func (rd Reader) Sweep(route, key string) (SweepEntry, bool) {
	if rt := rd.route(route); rt != nil {
		return rt.Sweep(key)
	}
	return SweepEntry{}, false
}

// Send is a send record by packet key.
func (rd Reader) Send(route, key string) (SendRecord, bool) {
	if rt := rd.route(route); rt != nil {
		return rt.Send(key)
	}
	return SendRecord{}, false
}

// Voidable reports whether a void can take key as it stands.
func (rd Reader) Voidable(route, key string, forged bool) bool {
	if rt := rd.route(route); rt != nil {
		return rt.Voidable(key, forged)
	}
	return false
}

// UnrecoveredDenoms is the number of a route's denoms with an open loss
// (Route.UnrecoveredDenoms); Totals gives each denom's amount.
func (rd Reader) UnrecoveredDenoms(route string) int {
	if rt := rd.route(route); rt != nil {
		return rt.UnrecoveredDenoms()
	}
	return 0
}

// UnresolvedDenoms is the number of a route's denoms with a loss still
// waiting for a restoring decision.
func (rd Reader) UnresolvedDenoms(route string) int {
	if rt := rd.route(route); rt != nil {
		return rt.UnresolvedDenoms()
	}
	return 0
}

// Meters is what the bridge meter and a recipient's meter of a denom hold at
// now under the payouts epoch (epoch, as of epochAt) and lock, as PayClaims
// would find them, computed on copies: the state does not change. A
// recipient without a queue reads 0.
func (rd Reader) Meters(route, denom string, to address, now, epoch, epochAt, lock int64) (bridge, recipient int64) {
	rt := rd.route(route)
	if rt == nil {
		return 0, 0
	}
	d := rt.Denom(denom)
	if d == nil {
		return 0, 0
	}
	c := d.DayCap(lock)
	m := d.meter
	m.Refill(now, c, c, epoch, epochAt)
	if v := d.queues.Get(string(to)); v != nil {
		q := v.(*queue).meter
		q.Refill(now, c/4, c/4, epoch, epochAt)
		recipient = q.Level
	}
	return m.Level, recipient
}

// IsRefused reports whether addr is a refused send recipient of the route.
func (rd Reader) IsRefused(route, addr string) bool {
	if rt := rd.route(route); rt != nil {
		return rt.IsRefused(addr)
	}
	return false
}

// Recap is a recapitalization authorization of a route.
func (rd Reader) Recap(route string, id int64) (Recap, bool) {
	if rt := rd.route(route); rt != nil {
		return rt.Recap(id)
	}
	return Recap{}, false
}

// ------------------------------------------------------------------- JSON

// q is s as a JSON string, inert in Markdown (jsonmd.Quote): the records
// keep raw, attacker-chosen strings, such as an undecodable receiver.
func q(s string) string { return jsonmd.Quote(s) }

func strList(ss []string) string {
	parts := make([]string, len(ss))
	for i, s := range ss {
		parts[i] = q(s)
	}
	return "[" + strings.Join(parts, ",") + "]"
}

// RoutesPerPage is how many routes the transfer page lists.
const RoutesPerPage = 20

// RoutesJSON is a page of the routes' JSON, by route key from from on, like
// the other pages: {"entries":[...],"next":<cursor>} (gno-realms ADR 0007:
// routes have no fixed number).
func (rd Reader) RoutesJSON(from string) string {
	if rd.r == nil {
		return emptyPage
	}
	return page(&rd.r.routes, from, func(v any) string { return rd.RouteJSON(v.(*Route).Key) })
}

// RouteJSON is a route's state for monitors (ADR pr6375 §7.11): its client,
// its retired clients, its fee collector, its refused recipients, and per
// denom the configuration, the meter levels as last refilled and the
// accounting terms. "null" for an unknown route.
func (rd Reader) RouteJSON(route string) string {
	rt := rd.route(route)
	if rt == nil {
		return "null"
	}
	var b strings.Builder
	b.WriteString("{\"route\":" + q(rt.Key) + ",\"client\":" + q(rt.Client) + ",\"replaced\":" + strList(rt.Replaced) +
		",\"enrolled\":" + itoa(rt.Enrolled) + ",\"activated\":" + itoa(rt.Activated) + ",\"closed\":" + strconv.FormatBool(rt.IsClosed()) + ",\"loss_closed\":" + strconv.FormatBool(rt.LossClosed()) + ",\"fee_collector\":" + q(string(rt.FeeCollector)) +
		",\"refused_recipients\":" + strList(rt.Refused()) + ",\"protected_recipients\":" + strList(rt.Protected()) + ",\"unrecovered_denoms\":" + itoa(int64(rt.UnrecoveredDenoms())) + ",\"unresolved_denoms\":" + itoa(int64(rt.UnresolvedDenoms())) + ",\"denoms\":[")
	for i, name := range rt.Denoms() {
		if i > 0 {
			b.WriteString(",")
		}
		b.WriteString(denomJSON(rt.Denom(name)))
	}
	b.WriteString("]}")
	return b.String()
}

func denomJSON(d *Denom) string {
	c, t := d.Config, d.Totals
	return "{\"denom\":" + q(d.Name) + ",\"kind\":" + q(c.Kind) +
		",\"cap_floor\":" + itoa(c.CapFloor) + ",\"launch_cap_floor\":" + itoa(d.LaunchCapFloor) +
		",\"supply_cap\":" + itoa(c.SupplyCap) + ",\"fee\":" + itoa(c.Fee) + ",\"fee_floor\":" + itoa(c.FeeFloor) +
		",\"send_max\":" + itoa(c.SendMax) + ",\"send_min\":" + itoa(c.SendMin) + ",\"refund_cap\":" + itoa(c.RefundCap) + ",\"remote\":" + q(c.Remote) +
		",\"decimals\":" + itoa(int64(c.Decimals)) + ",\"shift\":" + itoa(int64(c.Shift)) +
		",\"meter\":{\"level\":" + itoa(d.meter.Level) + ",\"at\":" + itoa(d.meter.At) + ",\"epoch\":" + itoa(d.meter.Epoch) + "}" +
		",\"refund_meter\":{\"level\":" + itoa(d.refundMeter.Level) + ",\"at\":" + itoa(d.refundMeter.At) + "}" +
		",\"waiting\":" + itoa(int64(d.waiting.Size())) + ",\"queued_refunds\":" + itoa(int64(d.refundQueue.Size())) +
		",\"totals\":{\"credited\":" + itoa(t.Credited) + ",\"owed\":" + itoa(t.Owed) + ",\"withheld\":" + itoa(t.Withheld) +
		",\"swept\":" + itoa(t.Swept) + ",\"paid\":" + itoa(t.Paid) + ",\"fees\":" + itoa(t.Fees) +
		",\"sweep_paid\":" + itoa(t.SweepPaid) + ",\"outstanding\":" + itoa(t.Outstanding) + ",\"returning\":" + itoa(t.Returning) + ",\"parked\":" + itoa(t.Parked) + ",\"proven_owed\":" + itoa(t.ProvenOwed) + ",\"in_flight\":" + itoa(t.InFlight) + ",\"sent\":" + itoa(t.Sent) +
		",\"send_fees\":" + itoa(t.SendFees) + ",\"refunded\":" + itoa(t.Refunded) + ",\"queued_refunds\":" + itoa(t.QueuedRefunds) +
		",\"lost\":" + itoa(t.Lost) + ",\"recapitalized\":" + itoa(t.Recapitalized) + ",\"reduced\":" + itoa(t.Reduced) +
		",\"accepted\":" + itoa(t.Accepted) + ",\"unrecovered\":" + itoa(t.Unrecovered()) + ",\"unresolved\":" + itoa(t.Unresolved()) + "}" +
		// Losses mirrored from Ethereum, exact in its base units (shift 0),
		// apart from the owned losses above (ADR pr6375 §5.5).
		",\"mirrored\":{\"shift\":0,\"lost\":" + q(d.Mirror.Lost()) + ",\"accepted\":" + q(d.Mirror.Accepted()) + ",\"unresolved\":" + q(d.Mirror.Unresolved()) + "}}"
}

// ClaimJSON is a claim's JSON; shift is its denom's (ADR pr6375 §5.5): every
// amount of a record is in the denom's units.
func ClaimJSON(c Claim, shift int) string {
	return "{\"key\":" + q(c.Key) + ",\"denom\":" + q(c.Denom) + ",\"shift\":" + itoa(int64(shift)) + ",\"to\":" + q(string(c.To)) +
		",\"amount\":" + itoa(c.Amount) + ",\"paid\":" + itoa(c.Paid) + ",\"reduced\":" + itoa(c.Reduced) + ",\"fee\":" + itoa(c.Fee) +
		",\"state\":" + q(c.State) + ",\"by\":" + q(c.By) + ",\"at\":" + itoa(c.At) + ",\"height\":" + itoa(c.Height) +
		",\"seq\":" + itoa(c.Seq) + "}"
}

// SweepJSON is a sweep entry's JSON, with its denom's shift.
func SweepJSON(e SweepEntry, shift int) string {
	return "{\"key\":" + q(e.Key) + ",\"denom\":" + q(e.Denom) + ",\"shift\":" + itoa(int64(shift)) + ",\"to\":" + q(e.To) + ",\"amount\":" + itoa(e.Amount) + ",\"reduced\":" + itoa(e.Reduced) +
		",\"reason\":" + q(e.Reason) + ",\"height\":" + itoa(e.Height) + ",\"voided\":" + strconv.FormatBool(e.Voided) +
		",\"paid\":" + strconv.FormatBool(e.Paid) + ",\"paid_to\":" + q(e.PaidTo) + fromClaimJSON(e) + "}"
}

// fromClaimJSON is what a sweep entry moved from a claim adds to its JSON.
func fromClaimJSON(e SweepEntry) string {
	if !e.FromClaim {
		return ""
	}
	return ",\"from_claim\":true,\"claim_paid\":" + itoa(e.ClaimPaid)
}

// SendJSON is a send record's JSON: the full packet (hex payload values), its
// commitment, the send's metadata and what the callbacks attached, with its
// denom's shift: the packet's amount is the record's followed by shift zeros.
func SendJSON(r SendRecord, shift int) string {
	return "{\"key\":" + q(r.Key) + ",\"packet\":" + packetJSON(r.Packet) + ",\"commitment\":" + q(hex.EncodeToString(r.Commitment)) +
		",\"sender\":" + q(string(r.Sender)) + ",\"receiver\":" + q(r.Receiver) + ",\"denom\":" + q(r.Denom) + ",\"shift\":" + itoa(int64(shift)) +
		",\"kind\":" + q(r.Kind) + ",\"amount\":" + itoa(r.Amount) + ",\"fee\":" + itoa(r.Fee) +
		",\"sent_height\":" + itoa(r.SentHeight) + ",\"sent_at\":" + itoa(r.SentAt) + ",\"outcome\":" + q(r.Outcome) +
		",\"processed_height\":" + itoa(r.ProcessedHeight) + ",\"processed_at\":" + itoa(r.ProcessedAt) +
		",\"payment\":" + q(r.Payment) + ",\"refunded\":" + itoa(r.Refunded) + ",\"settlement\":" + itoa(int64(r.Settlement)) + ",\"reservation\":" + itoa(r.Reservation) + ",\"proven\":" + itoa(int64(r.Proven)) + ",\"proven_at\":" + strconv.FormatUint(r.ProvenAt, 10) + ",\"proven_by\":" + q(r.ProvenBy) + ",\"proven_gen\":" + strconv.FormatUint(r.ProvenGen, 10) + ",\"incident\":" + q(r.Incident) + "}"
}

func packetJSON(p types.Packet) string {
	var pl []string
	for _, x := range p.Payloads {
		pl = append(pl, "{\"source_port\":"+q(x.SourcePort)+",\"destination_port\":"+q(x.DestinationPort)+
			",\"version\":"+q(x.Version)+",\"encoding\":"+q(x.Encoding)+",\"value\":"+q(hex.EncodeToString(x.Value))+"}")
	}
	return "{\"sequence\":" + strconv.FormatUint(p.Sequence, 10) + ",\"source_client\":" + q(p.SourceClient) +
		",\"destination_client\":" + q(p.DestinationClient) + ",\"timeout_timestamp\":" +
		strconv.FormatUint(p.TimeoutTimestamp, 10) + ",\"payloads\":[" + strings.Join(pl, ",") + "]}"
}

// LossJSON is a loss's JSON, with its denom's shift.
func LossJSON(l Loss, shift int) string {
	// A mirror's amount is exact in Ethereum's base units (shift 0), a
	// decimal string: it may pass int64 (ADR pr6375 §5.5).
	amount := itoa(l.Amount)
	if l.Base != "" {
		shift, amount = 0, q(l.Base)
	}
	return "{\"key\":" + q(l.Key) + ",\"direction\":" + q(l.Direction) + ",\"denom\":" + q(l.Denom) + ",\"shift\":" + itoa(int64(shift)) + ",\"amount\":" + amount + ",\"chain\":" + q(l.Chain) +
		",\"incident\":" + q(l.Incident) + ",\"cause\":" + q(l.Cause) + "}"
}

// page walks a tree from the first storage key at or after from, up to
// PageLines entries: {"entries":[...],"next":<cursor>}. next is the storage
// key of the first entry left out, the from of the following page, or ""
// when the page reaches the end. The cursor is opaque: a claim's, sweep
// entry's or send record's storage key is its packet key, a loss's is its
// direction and packet key.
func page(t *avl.Tree, from string, fn func(v any) string) string {
	var parts []string
	next := ""
	t.Iterate(from, "", func(k string, v any) bool {
		if len(parts) == PageLines {
			next = k
			return true
		}
		parts = append(parts, fn(v))
		return false
	})
	return "{\"entries\":[" + strings.Join(parts, ",") + "],\"next\":" + q(next) + "}"
}

const emptyPage = "{\"entries\":[],\"next\":\"\"}"

// ClaimsJSON is a page of a route's claims (every state), by packet key from
// from on.
func (rd Reader) ClaimsJSON(route, from string) string {
	rt := rd.route(route)
	if rt == nil {
		return emptyPage
	}
	return page(&rt.claims, from, func(v any) string {
		c := v.(*Claim)
		return ClaimJSON(*c, rt.ShiftOf(c.Denom))
	})
}

// SweepsJSON is a page of a route's sweep entries, by packet key.
func (rd Reader) SweepsJSON(route, from string) string {
	rt := rd.route(route)
	if rt == nil {
		return emptyPage
	}
	return page(&rt.sweeps, from, func(v any) string {
		e := v.(*SweepEntry)
		return SweepJSON(*e, rt.ShiftOf(e.Denom))
	})
}

// SendsJSON is a page of a route's send records, by packet key.
func (rd Reader) SendsJSON(route, from string) string {
	rt := rd.route(route)
	if rt == nil {
		return emptyPage
	}
	return page(&rt.sends, from, func(v any) string {
		r := v.(*SendRecord)
		return SendJSON(*r, rt.ShiftOf(r.Denom))
	})
}

// LossesJSON is a page of a route's loss ledger.
func (rd Reader) LossesJSON(route, from string) string {
	rt := rd.route(route)
	if rt == nil {
		return emptyPage
	}
	return page(&rt.losses, from, func(v any) string {
		l := v.(*Loss)
		return LossJSON(*l, rt.ShiftOf(l.Denom))
	})
}

// GovCheck validates a governance operation against the route's records,
// changing nothing (Registry.Check), and gives its unit stamp (Route.Unit).
func (rd Reader) GovCheck(op string, p Params) (unit string, queued bool, err error) {
	if rd.r == nil {
		return "", false, errors.New("controls: no route controls")
	}
	if queued, err = rd.r.Check(op, p); err != nil {
		return "", false, err
	}
	if rt := rd.r.Route(p.Route); rt != nil {
		unit = rt.Unit(op, p)
	}
	return unit, queued, nil
}
