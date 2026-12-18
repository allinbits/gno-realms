package controls

import (
	"errors"
	"strconv"
	"strings"

	"gno.land/p/nt/ufmt/v0"
)

// A minted denom's unit (ADR pr6375 §5.5). gno.land keeps an Ethereum token
// to fewer decimals than the token has: one base unit of the voucher is
// 10^Shift base units of the token, and the packets and Ethereum keep every
// decimal. ToUnits and ToWire convert at the packet boundary, as decimal
// strings, so a wire amount is never held as a number here.

// MaxShift bounds a denom's shift: one unit, 10^28 base units, still fits
// the route's amount bound, 2^96 - 1.
const MaxShift = 28

// MaxDecimals bounds a voucher's decimals.
const MaxDecimals = 18

// MaxWireAmount is the most Ethereum's transfer app takes on a send or a
// receive (2^96 - 1, ADR pr6375 E6), as decimal digits: a packet amount
// above it is refused on the route in either direction.
const MaxWireAmount = "79228162514264337593543950335"

// ToUnits reads a packet amount w in base units of the token as an amount in
// units of 10^shift: w must be canonical decimal digits, positive, at most
// MaxWireAmount, end in shift zeros, and leave at most 2^63 - 1 units. A
// receive whose amount fails any of these is refused (§5.5).
func ToUnits(w string, shift int) (int64, error) {
	if shift < 0 || shift > MaxShift {
		return 0, ufmt.Errorf("controls: shift %d out of range", shift)
	}
	if !canonicalDigits(w) {
		return 0, ufmt.Errorf("controls: amount %q is not canonical decimal digits", w)
	}
	if w == "0" {
		return 0, errors.New("controls: zero amount")
	}
	if wireAbove(w, MaxWireAmount) {
		return 0, ufmt.Errorf("controls: amount %s is above the route's bound %s", w, MaxWireAmount)
	}
	if len(w) <= shift || strings.TrimRight(w[len(w)-shift:], "0") != "" {
		return 0, ufmt.Errorf("controls: amount %s is not a whole number of units of 10^%d", w, shift)
	}
	u, err := strconv.ParseInt(w[:len(w)-shift], 10, 64)
	if err != nil {
		return 0, ufmt.Errorf("controls: amount %s is more than 2^63 - 1 units of 10^%d", w, shift)
	}
	return u, nil
}

// ToWire writes an amount of u units of 10^shift as the packet amount: the
// decimal of u followed by shift zeros, refused above MaxWireAmount.
func ToWire(u int64, shift int) (string, error) {
	if shift < 0 || shift > MaxShift {
		return "", ufmt.Errorf("controls: shift %d out of range", shift)
	}
	if u <= 0 {
		return "", errors.New("controls: the amount must be positive")
	}
	w := strconv.FormatInt(u, 10) + strings.Repeat("0", shift)
	if wireAbove(w, MaxWireAmount) {
		return "", ufmt.Errorf("controls: amount %s is above the route's bound %s", w, MaxWireAmount)
	}
	return w, nil
}

// canonicalDigits reports whether s is decimal digits with no sign and no
// leading zero (except "0" itself).
func canonicalDigits(s string) bool {
	if s == "" || (len(s) > 1 && s[0] == '0') {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// wireAbove reports whether canonical decimal a is greater than b.
func wireAbove(a, b string) bool {
	if len(a) != len(b) {
		return len(a) > len(b)
	}
	return a > b
}

// ShiftOf is the shift of denom on the route: its configured shift, 0 for a
// denom not enabled (an unescrowed denom's is 0 too).
func (rt *Route) ShiftOf(denom string) int {
	if d := rt.Denom(denom); d != nil {
		return d.Config.Shift
	}
	return 0
}
