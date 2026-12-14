package controls

import "gno.land/p/nt/ufmt/v0"

// Checked arithmetic of the controls. Every int64 aggregate goes through one
// of these, by what reads it:
//
//   - checkedAdd for a liability, reservation or loss total a check reads:
//     the operation that would overflow it is refused before anything changes
//     (a send, a credit, a loss, a settlement);
//   - mustAdd where an earlier check bounds the sum (a move between totals
//     whose sum was checked, a resolution bounded by its losses): an overflow
//     there is a broken invariant and aborts;
//   - boundAdd for a sum only ever used as the upper bound of what is reserved
//     or booked (Reserved, booked, the unpaid authorizations): saturating at
//     the int64 maximum can only make the check it feeds refuse more;
//   - statAdd for a statistic no check reads (credited, paid, fees, sent,
//     refunded...): it saturates, and the JSON shows the maximum;
//   - a wide counter for the open sends' remainders and the refunds owed
//     (InFlight, Returning, QueuedRefunds, Parked, ProvenOwed): each can
//     genuinely pass 2^63 (coins escrowed or burned by an open send can be
//     paid out by a claim and sent again while it is open), and no send,
//     acknowledgement, timeout, settlement or proof may be refused for it.
//     It is kept exact beyond int64 (wide), and its int64 view saturates; the
//     checks that read it bound what is reserved, so a saturated view only
//     makes them refuse more.
//
// Counters that grow by one per transaction (queue and refund sequences,
// recapitalization ids, open-record counts) cannot reach 2^63.

// checkedAdd is a + b for non-negative terms, and whether it fits an int64.
func checkedAdd(a, b int64) (int64, bool) {
	if a < 0 || b < 0 || b > maxInt64-a {
		return 0, false
	}
	return a + b, true
}

// mustAdd is a + b where a check bounded the sum.
func mustAdd(a, b int64) int64 {
	s, ok := checkedAdd(a, b)
	if !ok {
		panic("controls: an aggregate would overflow")
	}
	return s
}

// boundAdd is a + b for non-negative terms, saturating at the int64 maximum.
func boundAdd(a, b int64) int64 {
	if b > maxInt64-a {
		return maxInt64
	}
	return a + b
}

// statAdd is boundAdd for a statistic.
func statAdd(a, b int64) int64 { return boundAdd(a, b) }

// wideBase is the base of a wide counter's low limb: 2^62.
const wideBase = int64(1) << 62

// wide is an exact non-negative counter beyond int64: hi * 2^62 + lo, lo in
// [0, 2^62).
type wide struct{ hi, lo int64 }

func (w *wide) add(x int64) {
	if x < 0 {
		panic("controls: a negative wide addition")
	}
	w.hi += x / wideBase
	w.lo += x % wideBase
	if w.lo >= wideBase {
		w.lo -= wideBase
		w.hi++
	}
}

func (w *wide) sub(x int64) {
	if x < 0 {
		panic("controls: a negative wide subtraction")
	}
	w.hi -= x / wideBase
	w.lo -= x % wideBase
	if w.lo < 0 {
		w.lo += wideBase
		w.hi--
	}
	if w.hi < 0 {
		panic("controls: a wide counter went negative")
	}
}

// sat is the counter as an int64, saturating at the int64 maximum.
func (w wide) sat() int64 {
	if w.hi >= 2 {
		return maxInt64
	}
	return w.hi*wideBase + w.lo
}

// minusSat is the counter less x (at most the counter), as a saturated int64.
func (w wide) minusSat(x int64) int64 {
	w.sub(x)
	return w.sat()
}

// wideLess reports whether a < b.
func wideLess(a, b wide) bool { return a.hi < b.hi || a.hi == b.hi && a.lo < b.lo }

// wideRest is a - b, saturated at the int64 maximum when it stays past it,
// and -1 when b is more than a: what remains, exact on both sides.
func wideRest(a, b wide) int64 {
	if wideLess(a, b) {
		return -1
	}
	return a.minusWideSat(b)
}

// minusWideSat is the counter less o (at most the counter), exact, as a
// saturated int64.
func (w wide) minusWideSat(o wide) int64 {
	return wideMinus(w, o).sat()
}

// wideMinus is w less o (at most w), exact.
func wideMinus(w, o wide) wide {
	w.hi -= o.hi
	w.lo -= o.lo
	if w.lo < 0 {
		w.lo += wideBase
		w.hi--
	}
	if w.hi < 0 {
		panic("controls: a wide counter went negative")
	}
	return w
}

// widePlus is w plus o, exact.
func widePlus(w, o wide) wide {
	w.hi += o.hi
	w.lo += o.lo
	if w.lo >= wideBase {
		w.lo -= wideBase
		w.hi++
	}
	return w
}

// isZero reports whether the counter is 0.
func (w wide) isZero() bool { return w.hi == 0 && w.lo == 0 }

// maxWideDigits bounds a decimal read into a wide counter: 10^36 - 1 is
// below 2^120, far within its range.
const maxWideDigits = 36

// wideOfDecimal reads s, a canonical decimal of at most 36 digits, as a wide
// counter: the exact base units of a loss mirrored from Ethereum (ADR pr6375
// §5.5), or of a deficit accepted on such losses.
func wideOfDecimal(s string) (wide, error) {
	if !canonicalDigits(s) || len(s) > maxWideDigits {
		return wide{}, ufmt.Errorf("controls: %q is not a canonical decimal of at most %d digits", s, maxWideDigits)
	}
	var w wide
	for i := 0; i < len(s); i++ {
		w = w.times10()
		w.add(int64(s[i] - '0'))
	}
	return w, nil
}

// times10 is the counter times 10, exact: lo is split at 2^31 so no product
// overflows int64.
func (w wide) times10() wide {
	a, b := w.lo>>31, w.lo&(1<<31-1)
	x := a * 10 // below 2^35
	r := wide{hi: w.hi*10 + x>>31}
	r.add((x&(1<<31-1))<<31 + b*10)
	return r
}

// decimal writes the counter in decimal, exact. Each step divides by 10:
// (r·2^62 + lo)/10 = r·(2^62/10) + (r·4 + lo)/10, as 2^62 = 10·(2^62/10) + 4.
func (w wide) decimal() string {
	if w.isZero() {
		return "0"
	}
	var digits []byte
	for !w.isZero() {
		r := w.hi % 10
		w.hi /= 10
		low := r*4 + w.lo // below 2^62 + 40
		w.lo = r*(wideBase/10) + low/10
		digits = append(digits, byte('0'+low%10))
		if w.lo >= wideBase {
			w.lo -= wideBase
			w.hi++
		}
	}
	for i, j := 0, len(digits)-1; i < j; i, j = i+1, j-1 {
		digits[i], digits[j] = digits[j], digits[i]
	}
	return string(digits)
}
