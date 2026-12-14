package transfer

import "strconv"

// HolderLogic is implemented by an implementation that offers holder
// operations (ADR pr6375 §5.5, "One generic operation on each side"): named
// operations a holder of vouchers runs on its own holdings, such as a
// conversion between two vouchers of a denom in different units, which a
// later implementation may add without a new proxy. Non-crossing, like every
// Logic method: the implementation runs as this proxy.
type HolderLogic interface {
	// HolderOp runs operation op with params (opaque to the proxy) for
	// holder, the proxy's caller, and returns its result; it panics to
	// refuse, which aborts the transaction.
	HolderOp(_ int, rlm realm, holder address, op, params string) string
}

// HolderOp runs operation op of the active implementation, with params, for
// the caller as the holder: a user, or a realm acting on its own holdings
// (cur.Previous()). An implementation without holder operations, or that does
// not know op, refuses it, and so does the proxy for a blocked holder. The
// implementations of this code line have none.
func HolderOp(cur realm, op, params string) string {
	holder := cur.Previous().Address()
	if IsBlocked(holder) {
		panic("transfer: " + string(holder) + " is blocked")
	}
	h, ok := mustImpl().(HolderLogic)
	if !ok {
		panic("transfer: the active implementation " + implVersion + " runs no holder operation " + strconv.Quote(op))
	}
	defer clearPendingSends()
	return h.HolderOp(0, cur, holder, op, params)
}
