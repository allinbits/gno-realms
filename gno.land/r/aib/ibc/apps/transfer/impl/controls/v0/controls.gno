package controls

import (
	"bytes"
	"chain"
	"strconv"
	"strings"

	"gno.land/p/aib/ibc/host/v0"
	"gno.land/p/aib/ibc/ics20/controls/v0"
	"gno.land/p/aib/ibc/ics20/govop/v0"
	"gno.land/p/aib/ibc/ics20/v0"
	"gno.land/p/aib/ibc/lightclient/ethereum/v0"
	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/ufmt/v0"
	"gno.land/r/aib/ibc/apps/transfer"
	"gno.land/r/aib/ibc/core"
	"gno.land/r/aib/ibc/ibcgov"
)

// routeFor is the route a permissionless call names (Claim, ClaimRefunds,
// ContinueReopen, Recapitalize): by its current client id, or by its route
// key.
func (l *routes) routeFor(_ int, rlm realm, clientOrRoute string) *controls.Route {
	reg := l.registry(0, rlm)
	if rt := reg.RouteOf(clientOrRoute); rt != nil {
		return rt
	}
	if rt := reg.Route(clientOrRoute); rt != nil {
		return rt
	}
	panic("no route " + clientOrRoute)
}

// lockOf is the escrow a gno-native denom of the route holds (its lock), 0
// for a minted denom.
func (l *routes) lockOf(rt *controls.Route, denom string) int64 {
	if acc := rt.Denom(denom); acc == nil || acc.Config.Kind == controls.KindMint {
		return 0
	}
	return l.store.Escrowed(rt.Key, denom)
}

// Claim pays up to n claims of denom on the route (ADR pr6375 §7.1); a claim
// whose recipient has become a bridge realm is swept instead. Under a
// payouts flag, on a closed route, or while a loss has no restoring decision,
// it pays nothing.
func (l *routes) Claim(_ int, rlm realm, clientID, denom string, n int) int {
	rt := l.routeFor(0, rlm, clientID)
	if ibcgov.Flagged(rt.Key, ibcgov.FnPayouts) || rt.ExposureClosed() {
		return 0
	}
	epoch, epochAt := ibcgov.PayoutsEpoch(rt.Key)
	// The recipient is checked again at payout: one that became a bridge
	// realm after its credit (an implementation registered since) is not
	// paid; its claim moves to the owed sweep.
	ps, moved, err := rt.PayClaimsSweeping(now(), epoch, epochAt, denom, n, l.lockOf(rt, denom), isBridgeRealm)
	if err != nil {
		panic(err)
	}
	for _, k := range moved {
		transfer.EmitRoute(0, rlm, "claim_swept", "route", rt.Key, "packet", k, "denom", denom, "reason", "bridge realm")
	}
	for _, p := range ps {
		l.payOut(0, rlm, rt, denom, p.To, p.Amount)
		l.payOut(0, rlm, rt, denom, rt.FeeCollector, p.Fee)
		transfer.EmitRoute(0, rlm, "claim", "route", rt.Key, "packet", p.Key, "denom", denom, "to", string(p.To),
			"amount", strconv.FormatInt(p.Amount, 10), "fee", strconv.FormatInt(p.Fee, 10), transfer.AttributeKeyShift, strconv.Itoa(rt.ShiftOf(denom)))
	}
	return len(ps)
}

// ClaimRefunds pays up to n queued refunds of denom on the route (ADR pr6375
// §7.13). Under a refunds hold, or on a route a replacement closed, it pays
// nothing; a loss does not hold refunds.
func (l *routes) ClaimRefunds(_ int, rlm realm, clientID, denom string, n int) int {
	rt := l.routeFor(0, rlm, clientID)
	hold := ibcgov.Flagged(rt.Key, ibcgov.FnRefunds) || rt.IsClosed()
	ps, err := rt.PayRefunds(now(), denom, n, hold, l.lockOf(rt, denom))
	if err != nil {
		panic(err)
	}
	for _, p := range ps {
		l.payOut(0, rlm, rt, denom, p.To, p.Amount)
		transfer.EmitRoute(0, rlm, "refund", "route", rt.Key, "packet", p.Key, "denom", denom, "to", string(p.To),
			"amount", strconv.FormatInt(p.Amount, 10), transfer.AttributeKeyShift, strconv.Itoa(rt.ShiftOf(denom)))
	}
	return len(ps)
}

// ProveOutcome reads the destination router's receipt and acknowledgement of
// a retired client's send through the route's replacement client and stores
// the outcome on the record (ADR pr6375 §7.12): no receipt, or the packet's
// receipt with an error acknowledgement, is refundable; the packet's receipt
// with a success acknowledgement is delivered; another packet's receipt is a
// collision. The router's receipt is keccak256(abi.encode(packet)).
func (l *routes) ProveOutcome(_ int, rlm realm, packet types.Packet, proofHeight types.Height, receiptProof, ackProof []byte) {
	reg := l.registry(0, rlm)
	k := reg.RetiredRouteOf(packet.SourceClient)
	if k == "" {
		panic("client " + packet.SourceClient + " is no client a replacement retired")
	}
	rt := reg.Route(k)
	// The trust generation the proof is read under: the outcome is void once
	// the verifier is recovered, frozen, upgraded, migrated or substituted.
	gen := core.ClientTrustGeneration(rt.Client)
	// CounterpartyValue refuses a verifier that is not Active or retired.
	receipt, err := core.CounterpartyValue(rt.Client, proofHeight, receiptProof, host.PacketReceiptKey(packet.DestinationClient, packet.Sequence))
	if err != nil {
		panic(err)
	}
	var outcome uint8
	switch {
	case isZero(receipt):
		// An absence is final only once the destination can never receive
		// the packet: at a proof height whose destination time is at or
		// past the packet's timeout (IBC's own timeout rule).
		at, err := core.ClientTimestampAt(rt.Client, proofHeight)
		if err != nil {
			panic(err)
		}
		if at < packet.TimeoutTimestamp {
			panic(ufmt.Sprintf("the destination's time at that height (%d) precedes the packet's timeout (%d): its absence is not final", at, packet.TimeoutTimestamp))
		}
		outcome = controls.ProvenRefundable
	case bytes.Equal(receipt, ethereum.PacketReceiptCommitment(packet)):
		ack, err := core.CounterpartyValue(rt.Client, proofHeight, ackProof, host.PacketAcknowledgementKey(packet.DestinationClient, packet.Sequence))
		if err != nil {
			panic(err)
		}
		errAck := types.CommitAcknowledgement(types.Acknowledgement{AppAcknowledgements: [][]byte{types.UniversalErrorAcknowledgement()}})
		switch {
		case bytes.Equal(ack, successAckCommitment()):
			outcome = controls.ProvenDelivered
		case bytes.Equal(ack, errAck):
			outcome = controls.ProvenRefundable
		default:
			panic("the destination wrote no final acknowledgement of the packet")
		}
	default:
		outcome = controls.ProvenCollision
	}
	key := controls.PacketKey(packet.SourceClient, packet.Sequence)
	if err := rt.ProveOutcome(key, packet, outcome, proofHeight.RevisionHeight, rt.Client, gen, verifierTrusted); err != nil {
		panic(err)
	}
	transfer.EmitRoute(0, rlm, "proven", "route", rt.Key, "packet", key, "outcome", strconv.Itoa(int(outcome)),
		"height", proofHeight.String())
}

// verifierTrusted reports whether a client can still vouch for an outcome it
// proved under trust generation gen: Active (not frozen or expired), not
// retired, and gen still its current generation (no recovery, freeze,
// upgrade, migration or substitution since).
func verifierTrusted(client string, gen uint64) bool {
	return client != "" && core.ClientStatus(client) == "Active" && !core.IsClientRetiredFor(client, transfer.PortID) &&
		core.ClientTrustGeneration(client) == gen
}

func isZero(b []byte) bool {
	for _, c := range b {
		if c != 0 {
			return false
		}
	}
	return true
}

// ContinueReopen runs the next bounded batch of a route's reopening (ADR
// pr6375 §5.4 kind 13); anyone may.
func (l *routes) ContinueReopen(_ int, rlm realm, route string) bool {
	rt := l.routeFor(0, rlm, route)
	_, done, err := rt.ContinueReopen()
	if err != nil {
		panic(err)
	}
	// The deficits accepted are each denom's, in its units (its Totals): the
	// event says how many denoms still wait, not a sum over them.
	transfer.EmitRoute(0, rlm, "reopen", "route", rt.Key, "unresolved_denoms", strconv.Itoa(rt.UnresolvedDenoms()), "open", strconv.FormatBool(done))
	return done
}

// PrepareReplacement walks the next batch of a replaced route's retired
// records (ADR pr6375 §7.12); anyone may.
func (l *routes) PrepareReplacement(_ int, rlm realm, route string, n int) bool {
	rt := l.routeFor(0, rlm, route)
	reserved, done, err := rt.PrepareReplacement(n)
	if err != nil {
		panic(err)
	}
	transfer.EmitRoute(0, rlm, "prepare", "route", rt.Key, "reserved", strconv.Itoa(reserved), "done", strconv.FormatBool(done))
	return done
}

// Recapitalize pays an authorized recapitalization into the route's escrow
// (ADR pr6375 §7.9): exactly its amount, credited to the accounted backing
// and debited from the unrecovered losses. A plain transfer to the escrow
// address stays surplus and repairs nothing.
func (l *routes) Recapitalize(_ int, rlm realm, sent []chain.Coin, route string, id int64) {
	rt := l.routeFor(0, rlm, route)
	r, ok := rt.Recap(id)
	if !ok || r.Paid || r.Revoked {
		panic(ufmt.Sprintf("no unpaid recapitalization %d on route %s", id, route))
	}
	payer := rlm.Previous().Address()
	c := chain.NewCoin(r.Denom, r.Amount)
	if transfer.IsGRC20Alias(r.Denom) {
		if len(sent) > 0 {
			panic("a GRC20 recapitalization takes no coins")
		}
		if err := l.store.EscrowGRC20(0, rlm, rt.Key, transfer.ResolveGRC20Alias(r.Denom), payer, c); err != nil {
			panic(err)
		}
	} else {
		if len(sent) != 1 || sent[0].Denom != r.Denom || sent[0].Amount != r.Amount {
			panic(ufmt.Sprintf("send exactly %d%s in a direct call", r.Amount, r.Denom))
		}
		l.store.AddEscrow(0, rlm, rt.Key, c)
	}
	if err := rt.Recapitalize(id, r.Denom, r.Amount, payer); err != nil {
		panic(err)
	}
	transfer.EmitRoute(0, rlm, "recapitalize", "route", rt.Key, "id", strconv.FormatInt(id, 10), "denom", r.Denom,
		"amount", strconv.FormatInt(r.Amount, 10), "payer", string(payer), transfer.AttributeKeyShift, strconv.Itoa(rt.ShiftOf(r.Denom)))
}

// successAckCommitment is the acknowledgement commitment of this app's
// success acknowledgement, what a credited packet's acknowledgement must be.
func successAckCommitment() []byte {
	ack := ics20.SuccessAck()
	return types.CommitAcknowledgement(types.Acknowledgement{AppAcknowledgements: [][]byte{ack.MarshalJSON()}})
}

// govCheck reads a governance operation (govop format) and checks it
// against the state as it stands, changing nothing: the checks of the
// route's records (controls.Reader.GovCheck) and those of the proxy's denom
// namespace. withUnit requires the unit stamp the parameters carry to be the
// operation's (a decision recorded in one unit never applies in another);
// otherwise only a stamp present is compared. It returns the parameters
// read, the unit stamp, whether the operation must wait the 7-day delay,
// and the refusal.
func (l *routes) govCheck(op string, params []byte, withUnit bool) (controls.Params, string, bool, string) {
	g, err := govop.Decode(params)
	if err != nil {
		return controls.Params{}, "", false, err.Error()
	}
	p, err := controls.FromGov(op, g)
	if err != nil {
		return controls.Params{}, "", false, err.Error()
	}
	// A payee or fee collector is stored and paid in its canonical spelling:
	// the GRC20 ledger keys balances by the string, so an uppercase one would
	// strand what it receives.
	if p.To != "" {
		to, ok := transfer.CanonicalAddress(string(p.To))
		if !ok {
			return p, "", false, "not an address: " + string(p.To)
		}
		p.To = to
	}
	// A fee collector is never a realm of the bridge (the transfer realm
	// itself, the core, an implementation...): a GRC20 fee paid to the
	// transfer realm is a self-transfer the token refuses, which would stop
	// every GRC20 send and every claim's first installment on the route.
	if (op == controls.OpEnroll || op == controls.OpCollector) && isBridgeRealm(p.To) {
		return p, "", false, "the fee collector " + string(p.To) + " is a realm of the bridge"
	}
	rd := l.reader()
	if op != controls.OpEnroll && rd.Client(p.Route) == "" {
		return p, "", false, "no route " + p.Route
	}
	if op == controls.OpDenom {
		minted := strings.HasPrefix(p.Denom, "ibc/")
		if minted != (p.Config.Kind == controls.KindMint) {
			return p, "", false, "a minted denom is a voucher's ibc/ denom, an unescrowed one is not"
		}
		// A voucher of one route is never a denom of another (ADR 0007): no
		// unescrowed denom in the voucher namespace, allocated or not, and a
		// minted denom already allocated is this route's.
		if !minted && transfer.IsVoucherKey(p.Denom) {
			return p, "", false, p.Denom + " is in the voucher namespace: a voucher is a minted denom of its own route only"
		}
		if d, ok := l.store.Denom(p.Denom); minted && ok && !d.HasPrefix(transfer.PortID, p.Route) {
			return p, "", false, p.Denom + " is a voucher of " + d.Path() + ", not of route " + p.Route
		}
	}
	unit, queued, err := rd.GovCheck(op, p)
	if err != nil {
		return p, "", false, err.Error()
	}
	if _, stamped := g.Get(govop.Unit); (withUnit || stamped) && p.Unit != unit {
		return p, "", false, "the decision's amounts are in " + quoteUnit(p.Unit) + ", the route counts them in " + quoteUnit(unit)
	}
	return p, unit, queued, ""
}

func quoteUnit(u string) string {
	if u == "" {
		return "no unit"
	}
	return "(" + u + ")"
}

// GovCheck validates a governance operation without applying it (the
// proxy's GovCheck).
func (l *routes) GovCheck(op string, params []byte) (unit string, queued bool, refusal string) {
	_, unit, queued, refusal = l.govCheck(op, params, false)
	return unit, queued, refusal
}

// Routes is the route topology the proxy hands the governance realm.
func (l *routes) Routes() transfer.RouteView { return l.reader() }

// GovApply applies a governance operation decided by ibcgov (the proxy
// checked the caller). It re-checks the parameters against the live state,
// the unit stamp they carry included, and returns why it refuses, which
// spends the decision; nothing changes then.
func (l *routes) GovApply(_ int, rlm realm, op string, params []byte) string {
	p, _, _, refusal := l.govCheck(op, params, true)
	if refusal != "" {
		return refusal
	}
	var err error
	reg := l.registry(0, rlm)
	t := now()
	if op == controls.OpEnroll {
		if !isRouter(p.Route) || core.IsClientRetiredAny(p.Route) {
			return p.Route + " is no usable router client"
		}
		// The bridge's own contracts are protected recipients from the
		// enrolment on (ADR pr6375 R12, §7.8): Keys names the router, the
		// ICS20 transfer and IBCAdmin.
		if len(p.Keys) != 3 {
			return "an enrolment names the route's router, ICS20 transfer and IBCAdmin"
		}
		if err := controls.CheckBridge(p.Keys[0], p.Keys[1], p.Keys[2]); err != nil {
			return err.Error()
		}
		rt, err := reg.Enroll(p.Route, p.To, t, chainHeight())
		if err != nil {
			return err.Error()
		}
		if err := rt.Protect(p.Keys[0], p.Keys[1], p.Keys[2]); err != nil {
			panic(err) // checked above, on a route just enrolled
		}
		transfer.EmitRoute(0, rlm, "gov", "op", op, "route", p.Route)
		return ""
	}
	rt := reg.Route(p.Route)
	if rt == nil {
		return "no route " + p.Route
	}
	epoch, epochAt := ibcgov.PayoutsEpoch(rt.Key)
	note := ""
	switch op {
	case controls.OpDenom:
		minted := strings.HasPrefix(p.Denom, "ibc/")
		// A minted denom's vouchers already in circulation (minted by
		// the plain app) count against its supply cap from the start.
		var outstanding int64
		if tok := l.store.VoucherToken(p.Denom); minted && tok != nil {
			outstanding = tok.TotalSupply()
		}
		// The meters refill at the old caps up to now first: a new cap
		// never applies to the time before it.
		err = rt.Reconfigure(p.Denom, p.Config, t, epoch, epochAt, outstanding, l.lockOf(rt, p.Denom))
	case controls.OpCollector:
		err = reg.SetFeeCollector(rt.Key, p.To)
	case controls.OpRefuse:
		rt.Refuse(p.Keys)
	case controls.OpUnrefuse:
		rt.Unrefuse(p.Keys)
	case controls.OpVoid:
		err = rt.Void(p.Keys, p.Forged, p.Incident)
	case controls.OpRestore:
		err = rt.Restore(p.Keys, t, epoch)
	case controls.OpCredit:
		client, seq, _ := controls.ParsePacketKey(p.Key)
		switch {
		case rt.ExposureClosed():
			return "route " + rt.Key + " is closed (a replacement awaiting its reopening, or a loss without a restoring decision): it credits nothing"
		case !rt.HasClient(client):
			return "packet " + p.Key + " was not received on route " + rt.Key
		case len(core.PacketReceipt(client, seq)) == 0:
			return "packet " + p.Key + " was never received"
		}
		if !bytes.Equal(core.PacketAcknowledgement(client, seq), successAckCommitment()) {
			return "packet " + p.Key + " has no success acknowledgement: an error-acknowledged packet is refunded at its source"
		}
		err = rt.CreditByVote(t, chainHeight(), epoch, p.Key, p.Denom, p.To, p.Amount, l.lockOf(rt, p.Denom))
	case controls.OpSweep:
		if rt.ExposureClosed() {
			return "route " + rt.Key + " is closed (a replacement awaiting its reopening, or a loss without a restoring decision): it pays nothing out"
		}
		if len(p.Keys) == 0 {
			return "no sweep entry named"
		}
		e, ok := rt.Sweep(p.Keys[0])
		if !ok {
			return "no sweep entry " + p.Keys[0]
		}
		// Every payout checked before anything changes: one that would fail
		// refuses the decision, the entries kept.
		var due []payout
		for _, k := range p.Keys {
			if x, ok := rt.Sweep(k); ok && !x.Voided && !x.Paid {
				due = append(due, payout{x.Denom, p.To, x.Amount})
			}
		}
		if refusal := l.payable(rt, due); refusal != "" {
			return refusal
		}
		var ps []controls.Payment
		ps, err = rt.PaySweeps(p.Keys, p.To, l.lockOf(rt, e.Denom))
		for _, x := range ps {
			l.payOut(0, rlm, rt, x.Denom, x.To, x.Amount)
		}
	case controls.OpLoss:
		// A loss Ethereum paid out is mirrored exactly in its base units,
		// apart from the losses gno.land owns (ADR pr6375 §5.5).
		if p.Chain == controls.ChainEthereum {
			err = rt.RecordMirrorLoss(p.Key, p.Denom, p.AmountDec, p.Incident, p.Cause)
		} else {
			err = rt.RecordLoss(p.Key, p.Denom, p.Amount, p.Chain, p.Incident, p.Cause)
		}
	case controls.OpRecapitalize:
		var id int64
		id, err = rt.AuthorizeRecap(p.Denom, p.Amount, p.Incident)
		note = strconv.FormatInt(id, 10)
	case controls.OpRevokeRecap:
		err = rt.RevokeRecap(p.ID)
	case controls.OpReduce:
		err = rt.Reduce(p.Key, p.Amount, p.Incident)
	case controls.OpAccept:
		if rt.Incident(p.Denom, p.Incident).Mirror {
			err = rt.AcceptMirror(p.Denom, p.AmountDec, p.Incident)
		} else {
			err = rt.Accept(p.Denom, p.Amount, p.Incident)
		}
	case controls.OpSettle:
		// The settlement is planned first, changing nothing: which refunds
		// it pays now and which it parks, the room left for
		// minting bounded by the voucher token's supply too. Only the
		// payments it makes now are checked against their token or the
		// banker; one that would fail refuses the decision, the records
		// unsettled. Then the plan applies whole.
		var plan *controls.SettlePlan
		plan, err = rt.PlanSettlement(p.Client, p.Items, p.Incident, func(denom string) int64 { return l.lockOf(rt, denom) }, l.mintRoom, verifierTrusted)
		if err != nil {
			break
		}
		var due []payout
		for _, x := range plan.Payments {
			due = append(due, payout{x.Denom, x.To, x.Amount})
		}
		if refusal := l.payable(rt, due); refusal != "" {
			return refusal
		}
		for _, x := range rt.ApplySettlement(plan) {
			l.payOut(0, rlm, rt, x.Denom, x.To, x.Amount)
		}
		if parked := plan.Parked(); len(parked) > 0 {
			note = "parked " + strconv.Itoa(len(parked)) + " refunds"
		}
	case controls.OpReopen:
		var done bool
		_, done, err = rt.Reopen()
		note = "deficits accepted; " + strconv.Itoa(rt.UnresolvedDenoms()) + " denoms unresolved"
		if !done {
			note += "; continue with transfer.ContinueReopen"
		}
	case controls.OpReplace:
		if !isRouter(p.Client) || core.IsClientRetiredAny(p.Client) {
			return p.Client + " is no usable router client"
		}
		err = reg.Replace(rt.Key, p.Client, p.Height, chainHeight())
		if err == nil {
			// The first batch of the preparation runs with the replacement:
			// a retired client of at most MaxKeys records is prepared at once.
			var done bool
			_, done, err = rt.PrepareReplacement(controls.MaxKeys)
			if err == nil && !done {
				note = "prepare the rest with transfer.PrepareReplacement"
			}
		}
	default:
		return "unknown operation " + op
	}
	if err != nil {
		return err.Error()
	}
	transfer.EmitRoute(0, rlm, "gov", "op", op, "route", rt.Key, "note", note)
	return ""
}
