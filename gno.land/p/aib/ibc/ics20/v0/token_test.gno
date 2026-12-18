package ics20_test

import (
	"chain"
	"testing"

	"gno.land/p/aib/ibc/ics20/v0"
	"gno.land/p/nt/uassert/v0"
	"gno.land/p/nt/urequire/v0"
)

func TestTokenToCoin(t *testing.T) {
	const (
		tokenDenom  = "atom/pool"
		tokenAmount = "100"
	)
	testCases := []struct {
		name     string
		token    ics20.Token
		expCoin  chain.Coin
		expError string
	}{
		{
			"success: convert token to coin",
			ics20.NewToken(tokenDenom, tokenAmount),
			chain.NewCoin(tokenDenom, 100),
			"",
		},
		{
			"failure: invalid amount string",
			ics20.NewToken(tokenDenom, "value"),
			chain.Coin{},
			"unable to parse amount \"value\" into int64: strconv.ParseInt",
		},
	}

	for _, tc := range testCases {
		t.Run(tc.name, func(t *testing.T) {

			coin, err := tc.token.ToCoin()

			if tc.expError == "" {
				urequire.NoError(t, err, tc.name)
				return
			}
			urequire.ErrorContains(t, err, tc.expError)
			uassert.Equal(t, tc.expCoin.Amount, coin.Amount)
			uassert.Equal(t, tc.expCoin.Denom, coin.Denom)
		})
	}
}

func TestParseAmount64(t *testing.T) {
	for s, want := range map[string]int64{"1": 1, "42": 42, "9223372036854775807": 9223372036854775807} {
		got, err := ics20.ParseAmount64(s)
		urequire.NoError(t, err)
		uassert.Equal(t, want, got)
	}
	for _, s := range []string{"", "0", "01", "-1", "+1", " 1", "1 ", "1.0", "1e3", "0x10", "9223372036854775808", "99999999999999999999"} {
		_, err := ics20.ParseAmount64(s)
		uassert.Error(t, err, s)
	}
}
