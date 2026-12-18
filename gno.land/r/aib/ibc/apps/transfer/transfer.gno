package transfer

import (
	"chain/runtime/unsafe"

	"gno.land/p/aib/ibc/ics20/v0"
	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/ufmt/v0"
)

// Transfer is the entry point for sending tokens to another chain using the
// IBC protocol. It supports three token types, detected automatically from the
// denom argument:
//   - IBC voucher (denom starts with "ibc/"): burns the voucher GRC20 token.
//     denom is then the voucher's key (VoucherKeyOf): its IBC denom for the
//     first voucher of a denom, which is every voucher this code line makes.
//   - Non-IBC GRC20 token (registered in grc20reg): escrows via TransferFrom.
//   - Native coin (everything else): the coin must be sent with the transaction
//     via the send field, and must match denom and amount.
//
// memo is included in the IBC packet payload. amount is a canonical decimal
// string in the token's base units (ADR pr6375 §5.5: the proxy is frozen, and
// a later implementation may count in a type wider than int64).
//
// The classification and the packet construction are the implementation's
// (see upgrade.gno). Three things stay here. The value-moving authority must
// come from a direct user call, because the packet sender is the tx origin and
// unsafe.OriginSend describes coins that actually landed at this realm (an
// intermediate realm or a `maketx run` script can attach coins to the tx and
// spend them elsewhere). The send envelope is read here and handed to the
// implementation: the VM attributes the read to the realm whose code performs
// it, and refuses a MsgCall whose coins the paid realm never observed, so a
// read from the implementation's code would not count (the coins would be
// reported as stranded). And the sends the implementation records for
// OnSendPacket are cleared on every exit path, so nothing bleeds into a later
// transaction.
func Transfer(cur realm, clientID, receiver, denom, amount string, timeoutTimestamp uint64, memo string) (
	packet types.MsgSendPacket, sequence uint64,
) {
	if !cur.Previous().IsUserCall() {
		panic("transfer must be a direct user call (maketx call)")
	}
	defer clearPendingSends()
	return mustImpl().Transfer(0, cur, unsafe.OriginSend(), clientID, receiver, denom, amount, timeoutTimestamp, memo)
}

// VoucherSend is a convenience helper to send an IBC voucher token from the
// caller to the provided recipient. The recipient is taken in its canonical
// spelling: the ledger keys balances by the string, so an uppercase one
// would credit a balance its owner cannot spend. amount is a positive
// canonical decimal string, in the voucher's base units.
//
// ibcDenom names the voucher by its key (VoucherKeyOf), as every voucher
// entry point does.
func VoucherSend(cur realm, ibcDenom string, to address, amount string) {
	to = mustCanonicalAddress(to)
	n, err := ics20.ParseAmount64(amount)
	if err != nil {
		panic(err)
	}
	inst := getVoucher(ibcDenom)
	if inst == nil {
		panic(ufmt.Errorf("voucher token not found for denom %s", ibcDenom))
	}
	teller := inst.ledger.ImpersonateTeller(cur.Previous().Address())
	if err := teller.Transfer(0, cur, to, n); err != nil {
		panic(ufmt.Errorf("transfer voucher %s error: %v", ibcDenom, err))
	}
}

// VoucherApprove is a convenience helper to set a spender allowance for an IBC
// voucher token on behalf of the caller, for the spender's canonical spelling.
// amount is a canonical decimal string ("0" withdraws the allowance).
func VoucherApprove(cur realm, ibcDenom string, spender address, amount string) {
	spender = mustCanonicalAddress(spender)
	var n int64
	if amount != "0" {
		var err error
		if n, err = ics20.ParseAmount64(amount); err != nil {
			panic(err)
		}
	}
	inst := getVoucher(ibcDenom)
	if inst == nil {
		panic(ufmt.Errorf("voucher token not found for denom %s", ibcDenom))
	}
	teller := inst.ledger.ImpersonateTeller(cur.Previous().Address())
	if err := teller.Approve(0, cur, spender, n); err != nil {
		panic(ufmt.Errorf("approve voucher %s error: %v", ibcDenom, err))
	}
}
