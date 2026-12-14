package ics20

import (
	"chain"
	"strconv"

	"gno.land/p/nt/ufmt/v0"
)

// Token defines a struct which represents a token to be transferred.
type Token struct {
	// the token denomination
	Denom Denom
	// the token amount to be transferred
	Amount string
}

// NewToken constructs a Token with the given native base denom and amount
// (no trace, no prefix hops). Provided so external callers — which cannot
// construct foreign-stamped composite literals under v2 borrow rule #1 —
// can still build Token values for tests and packet assembly.
func NewToken(baseDenom, amount string) Token {
	return Token{
		Denom:  NewDenom(baseDenom),
		Amount: amount,
	}
}

// ToCoin converts a Token to an chain.Coin.
//
// The function parses the Token.Amount field and returns a new sdk.Coin with
// the IBCDenom of the Token's Denom field and the parsed Amount.
// If the Amount cannot be parsed, an error is returned with a wrapped error
// message.
func (t Token) ToCoin() (chain.Coin, error) {
	amt, err := t.AmountInt64()
	if err != nil {
		return chain.Coin{}, err
	}
	return chain.NewCoin(t.Denom.IBCDenom(), amt), nil
}

// ParseAmount64 reads an amount a user gives as a canonical decimal string
// (ADR pr6375 §5.5: the transfer proxy's entry points take amounts so, and an
// implementation counting in int64 reads them with this): digits only, no
// sign, no leading zero, above zero and at most 2^63 - 1.
func ParseAmount64(s string) (int64, error) {
	if s == "" || len(s) > 19 || (s[0] == '0') {
		return 0, ufmt.Errorf("amount %q is not a positive canonical decimal", s)
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, ufmt.Errorf("amount %q is not a positive canonical decimal", s)
		}
	}
	v, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		return 0, ufmt.Errorf("amount %s is above 2^63 - 1", s)
	}
	return v, nil
}

func (t Token) AmountInt64() (int64, error) {
	amt, err := strconv.ParseInt(t.Amount, 10, 64)
	if err != nil {
		return 0, ufmt.Errorf("unable to parse amount %q into int64: %v", t.Amount, err)
	}
	return amt, nil
}
