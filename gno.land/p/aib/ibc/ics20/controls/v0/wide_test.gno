package controls

import (
	"strconv"
	"strings"
	"testing"
)

// The mirrored losses' exact counter reads and writes decimals across int64,
// 2^62 (its limb) and 2^96 - 1, the route's bound on one packet.
func TestWideDecimal(t *testing.T) {
	for _, s := range []string{"0", "1", "9", "10", "4611686018427387903", "4611686018427387904", "4611686018427387905",
		"9223372036854775807", "9223372036854775808", "18446744073709551616", "123456789012345678901234567", MaxWireAmount} {
		w, err := wideOfDecimal(s)
		if err != nil {
			t.Fatalf("%s: %v", s, err)
		}
		if got := w.decimal(); got != s {
			t.Fatalf("%s read back as %s", s, got)
		}
	}
	for _, s := range []string{"", "01", "-1", "1.5", "1000000000000000000000000000000000000"} {
		if _, err := wideOfDecimal(s); err == nil {
			t.Errorf("%q taken", s)
		}
	}
	// Sums and differences stay exact past 2^96: a balance of many losses.
	max, _ := wideOfDecimal(MaxWireAmount)
	var sum wide
	for i := 0; i < 1000; i++ {
		sum = widePlus(sum, max)
	}
	if got, want := sum.decimal(), "79228162514264337593543950335000"; got != want {
		t.Fatalf("1000 times the bound: %s, want %s", got, want)
	}
	if wideMinus(sum, max).decimal() != "79148934351750073255950406384665" {
		t.Fatal("difference")
	}
	// Against int64 arithmetic where it fits.
	for _, v := range []int64{0, 7, 1 << 40, 1<<62 - 1, 1 << 62, maxInt64} {
		var w wide
		w.add(v)
		if w.decimal() != strconv.FormatInt(v, 10) || !strings.HasPrefix(w.times10().decimal(), strconv.FormatInt(v, 10)) {
			t.Fatalf("%d: %s", v, w.decimal())
		}
	}
}
