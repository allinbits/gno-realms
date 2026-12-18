package controls

import (
	"strings"
	"testing"

	"gno.land/p/aib/ibc/ics20/v0"
)

// A receive is taken in whole units only, within the route's bound and the
// int64 range of units; anything else is refused (ADR pr6375 §5.5).
func TestToUnits(t *testing.T) {
	ok := []struct {
		w     string
		shift int
		u     int64
	}{
		{"1000000000000", 12, 1},
		{"1500000000000000000", 12, 1_500_000},
		{"25", 0, 25},
		{"9223372036854775807", 0, 9223372036854775807},
		{"9223372036854775807" + strings.Repeat("0", 9), 9, 9223372036854775807},
		{"1" + strings.Repeat("0", 28), 28, 1},
		{"7" + strings.Repeat("0", 28), 28, 7},
	}
	for _, c := range ok {
		u, err := ToUnits(c.w, c.shift)
		if err != nil || u != c.u {
			t.Errorf("ToUnits(%s, %d) = %d, %v; want %d", c.w, c.shift, u, err, c.u)
		}
	}
	bad := []struct {
		w     string
		shift int
	}{
		{"1000000000001", 12},      // not a whole unit
		{"999999999999", 12},       // less than one unit
		{"1000000000000", 13},      // one digit short of a unit
		{"0", 0},                   // zero
		{"0000", 2},                // leading zeros
		{"01", 0},                  // leading zero
		{"+5", 0},                  // a sign
		{"-5", 0},                  // a sign
		{"5 ", 0},                  // a space
		{"", 0},                    // empty
		{"9223372036854775808", 0}, // 2^63 units
		{"9223372036854775808" + strings.Repeat("0", 9), 9}, // 2^63 units after the shift
		{"79228162514264337593543950336", 0},                // 2^96, above the route's bound
		{"8" + strings.Repeat("0", 28), 28},                 // above 2^96 - 1 though whole
		{"100", -1},                                         // shift out of range
		{"100", MaxShift + 1},
	}
	for _, c := range bad {
		if u, err := ToUnits(c.w, c.shift); err == nil {
			t.Errorf("ToUnits(%q, %d) = %d, want a refusal", c.w, c.shift, u)
		}
	}
}

// A send carries its amount followed by the shift's zeros, and never more
// than the route's bound.
func TestToWire(t *testing.T) {
	if w, err := ToWire(1_500_000, 12); err != nil || w != "1500000000000000000" {
		t.Fatalf("ToWire = %s, %v", w, err)
	}
	if w, err := ToWire(25, 0); err != nil || w != "25" {
		t.Fatalf("ToWire unshifted = %s, %v", w, err)
	}
	if w, err := ToWire(7, 28); err != nil || w != "7"+strings.Repeat("0", 28) {
		t.Fatalf("ToWire at the maximum shift = %s, %v", w, err)
	}
	for _, c := range []struct {
		u     int64
		shift int
	}{{0, 12}, {-1, 0}, {8, 28}, {9223372036854775807, 12}, {1, MaxShift + 1}, {1, -1}} {
		if w, err := ToWire(c.u, c.shift); err == nil {
			t.Errorf("ToWire(%d, %d) = %s, want a refusal", c.u, c.shift, w)
		}
	}
	// Every amount round-trips.
	for _, u := range []int64{1, 999_999, 9223372036854775807} {
		for _, k := range []int{0, 6, 9} {
			w, err := ToWire(u, k)
			if err != nil {
				t.Fatal(err)
			}
			if back, err := ToUnits(w, k); err != nil || back != u {
				t.Fatalf("round trip %d at %d: %d, %v", u, k, back, err)
			}
		}
	}
}

// The unit is part of a minted denom's configuration only, within its bounds
// (ADR pr6375 §5.5).
func TestUnitValidate(t *testing.T) {
	g := gnot()
	g.Shift = 1
	if g.Validate() == nil {
		t.Fatal("an unescrowed denom took a shift")
	}
	g = gnot()
	g.Decimals = 6
	if g.Validate() == nil {
		t.Fatal("an unescrowed denom took decimals")
	}
	m := mintCfg()
	m.Decimals, m.Shift = 6, 12
	if err := m.Validate(); err != nil {
		t.Fatal(err)
	}
	for _, c := range [][2]int{{-1, 0}, {MaxDecimals + 1, 0}, {6, -1}, {6, MaxShift + 1}} {
		m.Decimals, m.Shift = c[0], c[1]
		if m.Validate() == nil {
			t.Fatalf("decimals %d shift %d taken", c[0], c[1])
		}
	}
}

// The unit is fixed by the first configuration: SetDenom and Reconfigure
// refuse another, whatever the builder checked when the decision was made.
func TestUnitFixed(t *testing.T) {
	_, rt := newRoute(t)
	m := mintCfg()
	m.Decimals, m.Shift = 6, 12
	if err := rt.SetDenom("ibc/WBTC", m, t0, 0, 0); err != nil {
		t.Fatal(err)
	}
	for _, c := range [][2]int{{6, 11}, {7, 12}, {0, 0}} {
		next := m
		next.Decimals, next.Shift = c[0], c[1]
		if err := rt.SetDenom("ibc/WBTC", next, t0, 0, 0); err == nil {
			t.Fatalf("SetDenom moved the unit to %v", c)
		}
		if err := rt.Reconfigure("ibc/WBTC", next, t0, 0, 0, 0, 0); err == nil {
			t.Fatalf("Reconfigure moved the unit to %v", c)
		}
	}
	m.SupplyCap--
	if err := rt.Reconfigure("ibc/WBTC", m, t0, 0, 0, 0, 0); err != nil {
		t.Fatalf("the same unit refused: %v", err)
	}
	if c := rt.Denom("ibc/WBTC").Config; c.Decimals != 6 || c.Shift != 12 {
		t.Fatalf("unit %d/%d", c.Decimals, c.Shift)
	}
}

// A route's losses are counted per denom, never summed across denoms of
// different units: the route JSON gives the number of denoms with an open
// or unresolved loss, and each denom its own amounts and shift.
func TestLossesCountedPerDenom(t *testing.T) {
	_, rt := newRoute(t)
	m := mintCfg()
	m.Decimals, m.Shift = 6, 12
	if err := rt.SetDenom("ibc/WBTC", m, t0, 0, 0); err != nil {
		t.Fatal(err)
	}
	if rt.UnrecoveredDenoms() != 0 || rt.UnresolvedDenoms() != 0 {
		t.Fatal("losses before any")
	}
	if err := rt.RecordLoss(pk(1), "ibc/WETH", 5, ChainGno, "inc", "collision"); err != nil {
		t.Fatal(err)
	}
	if err := rt.RecordLoss(pk(2), "ibc/WBTC", 7, ChainGno, "inc", "collision"); err != nil {
		t.Fatal(err)
	}
	if err := rt.RecordLoss(pk(3), "ibc/WBTC", 9, ChainGno, "inc", "collision"); err != nil {
		t.Fatal(err)
	}
	if rt.UnrecoveredDenoms() != 2 || rt.UnresolvedDenoms() != 2 {
		t.Fatalf("denoms with losses: %d unrecovered, %d unresolved", rt.UnrecoveredDenoms(), rt.UnresolvedDenoms())
	}
	// UnresolvedDenoms is the maintained counter, which the reopening
	// paths read in constant work: it agrees with a walk of the denoms
	// before and after a deficit is accepted.
	walk := func() int {
		n := 0
		for _, d := range rt.Denoms() {
			if rt.Denom(d).Totals.Unresolved() > 0 {
				n++
			}
		}
		return n
	}
	if rt.UnresolvedDenoms() != int(rt.unresolvedDenoms) || walk() != 2 {
		t.Fatalf("counter %d, walk %d", rt.unresolvedDenoms, walk())
	}
	if err := rt.Accept("ibc/WETH", 5, "inc"); err != nil {
		t.Fatal(err)
	}
	if rt.UnresolvedDenoms() != 1 || walk() != 1 {
		t.Fatalf("after accepting WETH: counter %d, walk %d", rt.UnresolvedDenoms(), walk())
	}
	// The count is the counter itself, never a walk of the denoms, whose
	// cost would grow with every denom of the route and could stop the
	// reopening (both reopening paths read it): a counter set apart from
	// the walk shows which one is read, through the route and the reader.
	rt.unresolvedDenoms = 1000
	viaReader := NewRegistry()
	viaReader.routes.Set(rt.Key, rt)
	if rt.UnresolvedDenoms() != 1000 || viaReader.ReadOnly().(Reader).UnresolvedDenoms(rt.Key) != 1000 || walk() != 1 {
		t.Fatalf("UnresolvedDenoms does not read the counter: %d", rt.UnresolvedDenoms())
	}
	rt.unresolvedDenoms = 1
	if err := rt.RecordLoss(pk(4), "ibc/WETH", 3, ChainGno, "inc", "collision"); err != nil {
		t.Fatal(err)
	}
	js := Reader{r: nil}.RouteJSON("x")
	if js != "null" {
		t.Fatalf("unknown route: %s", js)
	}
	reg := NewRegistry()
	reg.routes.Set(rt.Key, rt)
	js = reg.ReadOnly().(Reader).RouteJSON(rt.Key)
	for _, want := range []string{`"unrecovered_denoms":2,"unresolved_denoms":2,`, `"decimals":6,"shift":12,`} {
		if !strings.Contains(js, want) {
			t.Fatalf("route JSON lacks %s: %s", want, js)
		}
	}
	// Each denom gives its own amounts, in its own units.
	for _, d := range []string{"ibc/WETH", "ibc/WBTC"} {
		tt := rt.Denom(d).Totals
		want := `"unrecovered":` + itoa(tt.Unrecovered()) + `,"unresolved":` + itoa(tt.Unresolved()) + "}"
		if tt.Unresolved() == 0 || !strings.Contains(js, want) {
			t.Fatalf("route JSON lacks %s's %s", d, want)
		}
	}
}

// TokenShift is what Ethereum's limits take as the token's unit (ADR pr6375
// §5.5): a minted denom's shift for an Ethereum-native token, keyed by its
// voucher's IBC denom on the route; 0 for a gno-native denom's GnoVoucher;
// none for a token the route does not configure.
func TestTokenShift(t *testing.T) {
	_, rt := newRoute(t)
	m := mintCfg()
	m.Decimals, m.Shift = 6, 12
	const weth = "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
	voucher := ics20.NewDenom(weth, ics20.NewHop("transfer", rt.Key)).IBCDenom()
	if _, ok := rt.TokenShift(weth); ok {
		t.Fatal("a token the route does not configure")
	}
	if err := rt.SetDenom(voucher, m, t0, 0, 0); err != nil {
		t.Fatal(err)
	}
	if s, ok := rt.TokenShift(weth); !ok || s != 12 {
		t.Fatalf("WETH: %d %v", s, ok)
	}
	// ugnot's GnoVoucher, its Remote (gnot()), in any case.
	if s, ok := rt.TokenShift("0x0000000000000000000000000000000000C0FFEE"); !ok || s != 0 {
		t.Fatalf("a GnoVoucher: %d %v", s, ok)
	}
}
