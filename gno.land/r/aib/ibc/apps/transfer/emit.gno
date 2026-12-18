package transfer

import "chain"

// The Emit* functions below keep the transfer events attributed to this
// realm: chain.Emit stamps the event with the package whose code contains the
// call, so the implementation emits through them. They are exported because
// the implementation lives in another package, hence the assertProxyRealm
// guard.

// EmitTransfer emits ibc_transfer, the record of a send accepted by
// OnSendPacket.
func EmitTransfer(_ int, rlm realm, sender, receiver, denom, amount, memo string, extra ...string) {
	assertProxyRealm(0, rlm)
	attrs := []string{
		AttributeKeySender, sender,
		AttributeKeyReceiver, receiver,
		AttributeKeyDenom, denom,
		AttributeKeyAmount, amount,
		AttributeKeyMemo, memo,
	}
	chain.Emit(EventTypeTransfer, append(attrs, extra...)...)
}

// EmitPacket emits fungible_token_packet with the given key/value pairs: the
// outcome of a receive or of an acknowledgement.
func EmitPacket(_ int, rlm realm, attrs ...string) {
	assertProxyRealm(0, rlm)
	chain.Emit(EventTypePacket, attrs...)
}

// EmitTimeout emits timeout, the refund of a timed-out send.
func EmitTimeout(_ int, rlm realm, receiver, denom, amount, memo string, extra ...string) {
	assertProxyRealm(0, rlm)
	attrs := []string{
		AttributeKeyReceiver, receiver,
		AttributeKeyDenom, denom,
		AttributeKeyAmount, amount,
		AttributeKeyMemo, memo,
	}
	chain.Emit(EventTypeTimeout, append(attrs, extra...)...)
}

// EmitDenom emits denomination, the first sighting of a voucher denom.
func EmitDenom(_ int, rlm realm, denomHash, denomJSON string) {
	assertProxyRealm(0, rlm)
	chain.Emit(EventTypeDenom,
		AttributeKeyDenomHash, denomHash,
		AttributeKeyDenom, denomJSON,
	)
}

// EventTypeRoutePrefix prefixes the events of the Ethereum route controls
// (ADR pr6375 §7): route_claim, route_refund, route_sweep, route_credit,
// route_gov and the like, emitted under this realm's pkg_path.
const EventTypeRoutePrefix = "route_"

// EmitRoute emits route_<kind> with the given key/value pairs.
func EmitRoute(_ int, rlm realm, kind string, attrs ...string) {
	assertProxyRealm(0, rlm)
	chain.Emit(EventTypeRoutePrefix+kind, attrs...)
}
