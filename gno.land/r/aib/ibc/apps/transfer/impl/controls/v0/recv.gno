package controls

import (
	"strconv"

	"gno.land/p/aib/ibc/ics20/controls/v0"
	"gno.land/p/aib/ibc/ics20/v0"
	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/ufmt/v0"
	"gno.land/r/aib/ibc/apps/transfer"
	ics20impl "gno.land/r/aib/ibc/apps/transfer/impl/ics20/v0"
	"gno.land/r/aib/ibc/ibcgov"
)

// isBridgeRealm reports whether a is a realm of the bridge
// (ibcgov.BridgeRealm): a credit to one is swept, never paid.
func isBridgeRealm(a address) bool { return ibcgov.BridgeRealm(a) != "" }

// receivedDenom is the denom a received token is booked under on rt, its
// accounting denom and accounting: a gno-native token returning is released
// from the route's escrow; an Ethereum token arriving is a voucher keyed by
// the route key.
func receivedDenom(rt *controls.Route, sourceClient string, payload types.Payload, token ics20.Token) (denom ics20.Denom, accDenom, kind string) {
	if token.Denom.HasPrefix(payload.SourcePort, sourceClient) {
		denom = ics20.Denom{Base: token.Denom.Base, Trace: token.Denom.Trace[1:]}
		return denom, denom.IBCDenom(), controls.KindUnescrow
	}
	trace := append([]ics20.Hop{ics20.NewHop(payload.DestinationPort, rt.Key)}, token.Denom.Trace...)
	denom = ics20.Denom{Base: token.Denom.Base, Trace: trace}
	return denom, denom.IBCDenom(), controls.KindMint
}

// ensureVoucher records a minted denom's trace and creates its voucher with
// the configured decimals, so a claim of it can be minted: before a receive
// books a credit of the denom.
func (l *routes) ensureVoucher(_ int, rlm realm, denom ics20.Denom, accDenom string, decimals int) {
	if !l.store.HasDenom(accDenom) {
		l.store.SetDenom(0, rlm, denom)
	}
	transfer.EmitDenom(0, rlm, denom.HashHex(), string(denom.MarshalJSON()))
	l.store.GetOrCreateVoucher(0, rlm, denom.Base, accDenom, decimals)
}

// OnRecvPacket, on a route, books the transfer as a claim keyed by the packet (or a sweep entry) in
// the transaction of the receipt, and answers a success acknowledgement; the
// claim is paid later by Claim. Every refusal answers an error acknowledgement
// before any state change, so the sender is refunded on Ethereum: a credits
// flag, a closed route, an Ethereum client of no route, a blocked receiver, a
// denom not enabled on the route, a minted denom past its supply cap. An
// undecodable receiver is no refusal: it is swept, owed to a decision.
func (l *routes) OnRecvPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) types.RecvPacketResult {
	rt := l.routeOf(0, rlm, destinationClient)
	var (
		data   ics20.FungibleTokenPacketData
		token  ics20.Token
		ackErr error
		swept  bool
		units  string // the amount in the denom's units, once read
		shift  string // the denom's shift, once known
	)
	refuse := func(err error) types.RecvPacketResult {
		ackErr = err
		ack := types.NewErrorAppAcknowledgement(err)
		transfer.EmitPacket(0, rlm,
			transfer.AttributeKeySender, data.Sender,
			transfer.AttributeKeyReceiver, data.Receiver,
			transfer.AttributeKeyDenom, token.Denom.Path(),
			transfer.AttributeKeyAmount, units,
			transfer.AttributeKeyMemo, data.Memo,
			transfer.AttributeKeyAckSuccess, strconv.FormatBool(ack.Success()),
			transfer.AttributeKeyAckError, ackErr.Error(),
			transfer.AttributeKeyShift, shift,
			transfer.AttributeKeyWireAmount, token.Amount,
		)
		return types.RecvPacketResult{Status: types.PacketStatus_Failure}
	}
	if rt == nil {
		return refuse(ufmt.Errorf("client %s is an Ethereum client of no enrolled route", destinationClient))
	}
	if rt.ExposureClosed() {
		return refuse(ufmt.Errorf("route %s is closed (a replacement awaiting its reopening, or a loss without a restoring decision)", rt.Key))
	}
	if err := validateRouterPayload(destinationClient, sourceClient, payload); err != nil {
		return refuse(err)
	}
	var err error
	data, token, err = unmarshalRouterPayload(sourceClient, payload)
	if err != nil {
		return refuse(err)
	}
	if err := ics20impl.ValidateBaseDenomNoSlash(token); err != nil {
		return refuse(err)
	}
	// The denom's unit, for every event from here on, a refusal's too.
	denom, accDenom, kind := receivedDenom(rt, sourceClient, payload, token)
	acc := rt.Denom(accDenom)
	if acc != nil {
		shift = strconv.Itoa(acc.Config.Shift)
		if u, err := controls.ToUnits(token.Amount, acc.Config.Shift); err == nil {
			units = strconv.FormatInt(u, 10)
		}
	}
	if ibcgov.Flagged(rt.Key, ibcgov.FnCredits) {
		return refuse(ufmt.Errorf("credits are paused on route %s", rt.Key))
	}
	// An undecodable receiver is booked as an owed sweep entry keeping the
	// raw receiver, with a success acknowledgement: it is paid only by a
	// 7-day decision naming the payee (ADR pr6375 §6.8, §7.1).
	reason := ""
	receiver, ok := transfer.CanonicalAddress(data.Receiver)
	if !ok {
		receiver, reason = address(data.Receiver), "invalid receiver"
	} else if transfer.IsBlocked(receiver) {
		return refuse(ufmt.Errorf("receiver %s is blocked", data.Receiver))
	}
	if acc == nil {
		return refuse(rt.CheckCredit(accDenom, 1)) // not enabled
	}
	if acc.Config.Kind != kind {
		return refuse(ufmt.Errorf("denom %s is accounted as %s on route %s", accDenom, acc.Config.Kind, rt.Key))
	}
	// The packet carries the token's base units; the denom is booked in its
	// units of 10^Shift (0 for an unescrowed denom): an amount that is not a
	// whole number of units, or more than 2^63 - 1 of them, or above the
	// route's bound, is refused, so Ethereum refunds it whole (ADR pr6375
	// §5.5).
	amount, err := controls.ToUnits(token.Amount, acc.Config.Shift)
	if err != nil {
		return refuse(err)
	}
	if err := rt.CheckCredit(accDenom, amount); err != nil {
		return refuse(err)
	}

	// No refusal from here: book the credit.
	if kind == controls.KindMint {
		l.ensureVoucher(0, rlm, denom, accDenom, acc.Config.Decimals)
	}
	if reason == "" && isBridgeRealm(receiver) {
		reason = "bridge realm"
	}
	epoch, _ := ibcgov.PayoutsEpoch(rt.Key)
	lock := l.store.Escrowed(rt.Key, accDenom)
	key := controls.PacketKey(destinationClient, sequence)
	swept, err = rt.Credit(now(), chainHeight(), epoch, key, accDenom, receiver, amount, controls.ByPacket, reason, lock)
	if err != nil {
		// CheckCredit passed and the key is the receipt's: a failure here is
		// a broken invariant, which must abort the receive.
		panic(err)
	}
	ack := ics20.SuccessAck()
	booked := "claim"
	if swept {
		booked = "sweep"
	}
	transfer.EmitPacket(0, rlm,
		transfer.AttributeKeySender, data.Sender,
		transfer.AttributeKeyReceiver, data.Receiver,
		transfer.AttributeKeyDenom, token.Denom.Path(),
		transfer.AttributeKeyAmount, units,
		transfer.AttributeKeyMemo, data.Memo,
		transfer.AttributeKeyAckSuccess, strconv.FormatBool(ack.Success()),
		transfer.AttributeKeyShift, shift,
		transfer.AttributeKeyWireAmount, token.Amount,
	)
	transfer.EmitRoute(0, rlm, "credit", "route", rt.Key, "packet", key, "denom", accDenom,
		"receiver", string(receiver), "amount", strconv.FormatInt(amount, 10), "booked", booked, transfer.AttributeKeyShift, shift)
	return types.RecvPacketResult{Status: types.PacketStatus_Success, Acknowledgement: ack.MarshalJSON()}
}
