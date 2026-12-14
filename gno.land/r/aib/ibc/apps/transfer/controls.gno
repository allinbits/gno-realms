package transfer

import (
	"chain"
	"chain/runtime/unsafe"

	"gno.land/p/aib/ibc/types/v0"
)

// The entry points of the Ethereum route controls (ADR pr6375 §7.1, §7.9,
// §7.13), forwarded to the active implementation's ControlsLogic.

// Claim pays up to n (at most 20) claims of denom waiting on the route of
// clientID, within the route's meters, and returns how many it paid something
// on. Anyone may call it: credits from Ethereum are booked as claims and paid
// only this way. denom is the escrow denom of a gno-native token ("ugnot", a
// GRC20 alias) or the IBC denom of a voucher.
func Claim(cur realm, clientID, denom string, n int) int {
	return mustControls().Claim(0, cur, clientID, denom, n)
}

// ClaimRefunds pays up to n (at most 20) refunds of denom queued on the route
// of clientID under its refund meter, and returns how many it paid something
// on. Anyone may call it.
func ClaimRefunds(cur realm, clientID, denom string, n int) int {
	return mustControls().ClaimRefunds(0, cur, clientID, denom, n)
}

// ProveOutcome proves, through a replaced route's replacement Ethereum
// client, what the destination did with a send of a retired client (ADR
// pr6375 §7.12 "Proven outcomes"): packet is the send (checked against its
// record's commitment), proofHeight a height of the replacement client,
// receiptProof the destination router's receipt at the packet's sequence
// (membership or absence) and ackProof its acknowledgement when the receipt
// is the packet's. The record keeps the outcome (delivered, refundable,
// collision); a settlement's action must match it. Anyone may call it.
func ProveOutcome(cur realm, packet types.Packet, proofHeight types.Height, receiptProof, ackProof []byte) {
	mustControls().ProveOutcome(0, cur, packet, proofHeight, receiptProof, ackProof)
}

// ContinueReopen runs the next bounded batch of route's reopening, which an
// ibcgov reopen decision started when it had more losses to record as
// accepted deficits, or authorizations to revoke, than one batch takes (ADR
// pr6375 §5.4 kind 13). It reports whether the route is open. Anyone may call
// it.
func ContinueReopen(cur realm, route string) bool {
	return mustControls().ContinueReopen(0, cur, route)
}

// PrepareReplacement walks up to n (1 to 64) send records of the clients a
// replacement retired from route, from where the last call stopped, and
// reserves every refund they may owe and nothing reserves: a success in the
// suspect interval (a forged acknowledgement may have released it) and an
// escrowed send still pending (ADR pr6375 §7.12). Until the walk is complete
// no settlement, sweep payment, credit by vote or reopening applies on the
// route; the replacement itself runs the first batch. It reports whether the
// preparation is complete. Anyone may call it.
func PrepareReplacement(cur realm, route string, n int) bool {
	return mustControls().PrepareReplacement(0, cur, route, n)
}

// Recapitalize pays recapitalization id of route, which an ibcgov decision
// authorized, into the route's escrow (ADR pr6375 §7.9). For a native denom
// it must be a direct user call sending exactly the amount; for a GRC20, the
// caller must have approved this realm for the amount. Anyone may pay it.
func Recapitalize(cur realm, route string, id int64) {
	var sent []chain.Coin
	if cur.Previous().IsUserCall() {
		sent = unsafe.OriginSend()
	}
	mustControls().Recapitalize(0, cur, sent, route, id)
}

// GovApply applies a governance operation of the route controls. Only the
// ibcgov realm calls it, with a decision's parameters in the format of
// gno.land/p/aib/ibc/ics20/govop/v0 (named string fields: ibcgov depends on
// no implementation's types); it returns "" when applied and the reason
// otherwise.
func GovApply(cur realm, op string, params []byte) string {
	assertGovernance(cur, "gov_apply")
	// An implementation without the controls (a later one that drops them)
	// refuses deterministically, so the decision is spent rather than left
	// pending until the controls come back.
	c, ok := mustImpl().(ControlsLogic)
	if !ok {
		return "the active implementation " + implVersion + " keeps no route controls"
	}
	return c.GovApply(0, cur, op, params)
}

// GovCheck asks the active implementation about a governance operation
// without applying it (ADR pr6375 §5.5): refusal is why it would be refused
// against the state as it stands ("" if it would not), queued whether it
// must wait the 7-day delay whatever ibcgov's own rule (a new denom, a denom
// change that loosens), and unit the unit stamp of its amounts, an opaque
// string ibcgov records with the decision and the implementation checks
// again when it applies. ibcgov asks when it builds a decision and when it
// records it. Read-only; anyone may call it.
func GovCheck(op string, params []byte) (unit string, queued bool, refusal string) {
	c, ok := mustImpl().(ControlsLogic)
	if !ok {
		return "", false, "the active implementation " + implVersion + " keeps no route controls"
	}
	return c.GovCheck(op, params)
}

// RouteView is the route topology the governance realm reads: plain strings,
// no implementation's types, so a later implementation answers it too.
type RouteView interface {
	// RouteOf is the key of the route whose current client is clientID,
	// or "".
	RouteOf(clientID string) string
	// RetiredRouteOf is the key of the route a replacement retired
	// clientID from, or "".
	RetiredRouteOf(clientID string) string
	// Client is the current client of route, or "".
	Client(route string) string
	// Replaced lists the clients replacements retired from route.
	Replaced(route string) []string
	// HasRoutes reports whether any route is enrolled.
	HasRoutes() bool
	// IsFeeCollector reports whether a is the fee collector of any route:
	// such an address is never registered as an implementation (ADR pr6375
	// §7.8).
	IsFeeCollector(a address) bool
	// TokenShift is the shift of the Ethereum token token (a lower-case
	// address) on route: its unit on gno.land is 10^shift of its base units,
	// which ibcgov puts in the token's Ethereum limits (kind 4), so the two
	// chains' units are the same (ADR pr6375 §5.5). ok is false when the
	// route configures no denom for token.
	TokenShift(route, token string) (shift int, ok bool)
}

// Routes is the route topology, as the active implementation answers it
// (ControlsLogic.Routes), whatever its state layout; nil when it keeps no
// route controls.
func Routes() RouteView {
	if impl == nil {
		return nil
	}
	c, ok := impl.(ControlsLogic)
	if !ok {
		return nil
	}
	return c.Routes()
}

// ExtView returns the read-only view of an implementation's extension state
// (see Store.ExtView), nil if none. Its type is the implementation's: the
// governance realm reads Routes and GovCheck instead.
func ExtView(key string) any {
	return store.ExtView(key)
}
