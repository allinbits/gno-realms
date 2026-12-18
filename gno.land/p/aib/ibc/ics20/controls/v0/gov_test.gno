package controls

import (
	"strings"
	"testing"

	"gno.land/p/aib/ibc/ics20/govop/v0"
)

// roundTrip writes p as op's govop parameters, encodes and decodes them, and
// reads them back.
func roundTrip(t *testing.T, op string, p Params) Params {
	t.Helper()
	g, err := govop.Decode(p.Gov(op).Encode())
	if err != nil {
		t.Fatal(err)
	}
	got, err := FromGov(op, g)
	if err != nil {
		t.Fatalf("%s: %v", op, err)
	}
	return got
}

func TestGovRoundTrip(t *testing.T) {
	m := mintCfg()
	m.Decimals, m.Shift = 6, 12
	got := roundTrip(t, OpDenom, Params{Route: "ethereum-1", Denom: "ibc/WBTC", Config: m, Unit: "ibc/WBTC=12"})
	if got.Route != "ethereum-1" || got.Denom != "ibc/WBTC" || got.Config != m || got.Unit != "ibc/WBTC=12" {
		t.Fatalf("denom: %+v", got)
	}
	// Both upper bounds of the unit are read.
	m.Decimals, m.Shift = MaxDecimals, MaxShift
	if got := roundTrip(t, OpDenom, Params{Config: m}); got.Config != m {
		t.Fatalf("the unit's upper bounds: %+v", got.Config)
	}
	cr := Params{Route: "ethereum-1", Key: pk(3), Denom: "ugnot", To: alice, Amount: maxInt64, Unit: "ugnot=0"}
	if got := roundTrip(t, OpCredit, cr); got.Key != cr.Key || got.To != alice || got.Amount != maxInt64 || got.Unit != cr.Unit {
		t.Fatalf("credit: %+v", got)
	}
	v := Params{Route: "ethereum-1", Keys: []string{pk(1), pk(2)}, Forged: true, Incident: "inc"}
	if got := roundTrip(t, OpVoid, v); len(got.Keys) != 2 || got.Keys[1] != pk(2) || !got.Forged || got.Incident != "inc" {
		t.Fatalf("void: %+v", got)
	}
	st := Params{Route: "ethereum-1", Client: "ethereum-2", Incident: "inc",
		Items: []SettleItem{{Seq: 7, Action: SettlePay, Amount: 5}, {Seq: 9, Action: SettleDelivered}}}
	if got := roundTrip(t, OpSettle, st); len(got.Items) != 2 || got.Items[0] != st.Items[0] || got.Items[1] != st.Items[1] || got.Client != "ethereum-2" {
		t.Fatalf("settle: %+v", got)
	}
	// Sequences are uint64 across their whole range.
	for _, seq := range []uint64{1<<63 - 1, 1 << 63, 1<<64 - 1} {
		st.Items = []SettleItem{{Seq: seq, Action: SettleForgedReceive, Amount: 3}}
		if got := roundTrip(t, OpSettle, st); len(got.Items) != 1 || got.Items[0] != st.Items[0] {
			t.Fatalf("settle sequence %d: %+v", seq, got.Items)
		}
	}
	if got := roundTrip(t, OpRevokeRecap, Params{Route: "ethereum-1", ID: 4}); got.ID != 4 || got.Amount != 0 {
		t.Fatalf("revoke recap: %+v", got)
	}
	if got := roundTrip(t, OpReplace, Params{Route: "ethereum-1", Client: "ethereum-2", Height: 77}); got.Height != 77 {
		t.Fatalf("replace: %+v", got)
	}
}

func TestFromGovRefuses(t *testing.T) {
	cases := []struct {
		op   string
		g    govop.Params
		want string
	}{
		{"mint", govop.New(), "unknown operation"},
		{OpReopen, govop.New(govop.Route, "r", govop.Amount, "1"), `takes no field "amount"`},
		{OpCredit, govop.New(govop.Amount, "007"), "not a canonical decimal"},
		{OpCredit, govop.New(govop.Amount, "-1"), "not a canonical decimal"},
		{OpCredit, govop.New(govop.Amount, "9223372036854775808"), "above 2^63 - 1"},
		{OpVoid, govop.New(govop.Forged, "yes"), "forged is true or false"},
		{OpVoid, govop.New(govop.Keys, strings.Repeat("k,", MaxKeys)+"k"), "more than 64 keys"},
		{OpSettle, govop.New(govop.Items, strings.Repeat("1:1:0,", MaxKeys)+"1:1:0"), "more than 64 items"},
		{OpSettle, govop.New(govop.Items, "1:1"), "sequence:action:amount"},
		{OpSettle, govop.New(govop.Items, "1:256:0"), "not a settlement item"},
		{OpSettle, govop.New(govop.Items, "01:1:0"), "not a settlement item"},
		{OpSettle, govop.New(govop.Items, "18446744073709551616:1:0"), "not a settlement item"},
		{OpSettle, govop.New(govop.Items, "1:01:0"), "not a settlement item"},
		{OpDenom, govop.New(govop.Decimals, "19"), "a voucher has 0 to 18 decimals, not 19"},
		{OpDenom, govop.New(govop.Shift, "29"), "a shift is 0 to 28, not 29"},
	}
	for _, c := range cases {
		_, err := FromGov(c.op, c.g)
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s %v: %v, want %q", c.op, c.g.Names(), err, c.want)
		}
	}
}

// Check answers for the route's own records, changing nothing, and says
// when a denom change must wait; Unit names the unit of each amount.
func TestGovCheck(t *testing.T) {
	r, rt := newRoute(t)
	rd := r.ReadOnly().(Reader)
	check := func(op string, p Params) (bool, string) {
		t.Helper()
		p.Route = rt.Key
		_, queued, err := rd.GovCheck(op, p)
		if err != nil {
			return queued, err.Error()
		}
		return queued, ""
	}
	m := mintCfg()
	m.Decimals, m.Shift = 6, 12
	if q, e := check(OpDenom, Params{Denom: "ibc/WBTC", Config: m}); !q || e != "" {
		t.Fatalf("a new denom: queued %v, %s", q, e)
	}
	if err := rt.SetDenom("ibc/WBTC", m, t0, 0, 0); err != nil {
		t.Fatal(err)
	}
	lower, higher := m, m
	lower.CapFloor, higher.CapFloor = m.CapFloor-1, m.CapFloor+1
	if q, e := check(OpDenom, Params{Denom: "ibc/WBTC", Config: lower}); q || e != "" {
		t.Fatalf("a tightening: queued %v, %s", q, e)
	}
	if q, e := check(OpDenom, Params{Denom: "ibc/WBTC", Config: higher}); !q || e != "" {
		t.Fatalf("a loosening: queued %v, %s", q, e)
	}
	other := m
	other.Shift = 11
	refusals := []struct {
		op   string
		p    Params
		want string
	}{
		{OpDenom, Params{Denom: "ibc/WBTC", Config: other}, "unit is fixed by its first configuration: decimals 6, shift 12"},
		{OpDenom, Params{Denom: "ibc/WBTC", Config: DenomConfig{Kind: KindMint}}, "supply cap"},
		{OpDenom, Params{Denom: "ugnot", Config: mintCfg()}, "never changes accounting"},
		{OpVoid, Params{Keys: []string{pk(1)}}, "cannot be voided"},
		{OpRestore, Params{Keys: []string{pk(1)}}, "no withheld claim"},
		{OpRevokeRecap, Params{ID: 1}, "no unpaid recapitalization 1"},
		{OpReopen, Params{}, "is not closed"},
		{OpSettle, Params{Client: "ethereum-9"}, "no client a replacement retired"},
		// A reference that does not resolve is refused before a stamp is
		// given: every amount gets its unit.
		{OpCredit, Params{Denom: "ibc/NONE"}, "does not configure ibc/NONE"},
		{OpLoss, Params{Denom: "ibc/NONE"}, "does not configure ibc/NONE"},
		{OpRecapitalize, Params{Denom: "ibc/NONE"}, "does not configure ibc/NONE"},
		{OpAccept, Params{Denom: "ibc/NONE"}, "does not configure ibc/NONE"},
		{OpReduce, Params{Key: pk(2)}, "no claim or sweep entry " + pk(2)},
	}
	for _, c := range refusals {
		if _, e := check(c.op, c.p); !strings.Contains(e, c.want) {
			t.Errorf("%s: %q, want %q", c.op, e, c.want)
		}
	}
	// The unit stamp: each denom an amount is in, with its shift.
	mustCredit(t, rt, t0, 1, "ibc/WBTC", alice, 5, 0)
	units := []struct {
		op   string
		p    Params
		want string
	}{
		{OpCredit, Params{Denom: "ibc/WBTC"}, "ibc/WBTC=12"},
		{OpAccept, Params{Denom: "ugnot"}, "ugnot=0"},
		{OpReduce, Params{Key: pk(1)}, "ibc/WBTC=12"},
		{OpDenom, Params{Denom: "ibc/NEW", Config: m}, "ibc/NEW=12"},
		{OpSweep, Params{Keys: []string{pk(1)}}, ""},
	}
	for _, c := range units {
		c.p.Route = rt.Key
		if got := rt.Unit(c.op, c.p); got != c.want {
			t.Errorf("%s unit: %q, want %q", c.op, got, c.want)
		}
	}
	// A settlement item names a record: a send, or for action 5 a booked
	// receive.
	if err := replaceReady(r, rt.Key, "ethereum-2", 0, 2); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		it   SettleItem
		want string
	}{
		{SettleItem{Seq: 99, Action: SettlePay}, "item 0: no send record for " + pk(99)},
		{SettleItem{Seq: 99, Action: SettleForgedReceive, Amount: 1}, "item 0: no receive of " + pk(99) + " booked"},
	} {
		if _, e := check(OpSettle, Params{Client: "ethereum-1", Items: []SettleItem{c.it}}); !strings.Contains(e, c.want) {
			t.Errorf("settle %+v: %q, want %q", c.it, e, c.want)
		}
	}
	if _, e := check(OpSettle, Params{Client: "ethereum-1", Items: []SettleItem{{Seq: 1, Action: SettleForgedReceive, Amount: 1}}}); e != "" {
		t.Errorf("settle of a booked receive: %q", e)
	}
	if u := rt.Unit(OpSettle, Params{Client: "ethereum-1", Items: []SettleItem{{Seq: 1, Action: SettleForgedReceive}}}); u != "ibc/WBTC=12" {
		t.Errorf("settle unit: %q", u)
	}
	// Nothing changed.
	if d := rt.Denom("ibc/WBTC"); d.Config != m {
		t.Fatalf("config changed: %+v", d.Config)
	}
}

// A mirror's amount, a loss paid on Ethereum or a deficit accepted on such
// losses, is in Ethereum's base units: it may pass int64, and its stamp has
// shift 0 whatever the denom's (ADR pr6375 §5.5). Every other amount stays
// within int64.
func TestGovMirrorAmounts(t *testing.T) {
	r, rt := newRoute(t)
	rd := r.ReadOnly().(Reader)
	m := mintCfg()
	m.Decimals, m.Shift = 6, 12
	if err := rt.SetDenom("ibc/WBTC", m, t0, 0, 0); err != nil {
		t.Fatal(err)
	}
	read := func(op string, g govop.Params) (string, string) {
		t.Helper()
		p, err := FromGov(op, g)
		if err != nil {
			return "", err.Error()
		}
		unit, _, err := rd.GovCheck(op, p)
		if err != nil {
			return "", err.Error()
		}
		return unit, ""
	}
	const wei = "1180591620717411303424" // 2^70
	mirror := govop.New(govop.Route, rt.Key, govop.Key, pk(3), govop.Denom, "ibc/WBTC", govop.Amount, wei, govop.Chain, ChainEthereum, govop.Incident, "m", govop.Cause, "collision")
	if u, e := read(OpLoss, mirror); e != "" || u != "ibc/WBTC=0" {
		t.Fatalf("a mirror of 2^70 wei: %q %q", u, e)
	}
	owned := mirror.With(govop.Chain, ChainGno)
	if _, e := read(OpLoss, owned); !strings.Contains(e, "above 2^63 - 1") {
		t.Fatalf("an owned loss past int64: %q", e)
	}
	if u, e := read(OpLoss, owned.With(govop.Amount, "5")); e != "" || u != "ibc/WBTC=12" {
		t.Fatalf("an owned loss: %q %q", u, e)
	}
	if _, e := read(OpLoss, mirror.With(govop.Amount, strings.Repeat("9", 37))); e == "" {
		t.Fatal("a mirror past the wide bound")
	}
	// A mirrored loss is one packet's release: 2^96 - 1 is taken, 2^96 is
	// refused when the decision is built, not spent after its delay.
	if _, e := read(OpLoss, mirror.With(govop.Amount, MaxWireAmount)); e != "" {
		t.Fatalf("a mirror of the packet bound: %q", e)
	}
	if _, e := read(OpLoss, mirror.With(govop.Amount, "79228162514264337593543950336")); !strings.Contains(e, "at most "+MaxWireAmount) {
		t.Fatalf("a mirror past the packet bound: %q", e)
	}
	// The mirror booked: accepting its deficit is in base units too.
	if err := rt.RecordMirrorLoss(pk(3), "ibc/WBTC", wei, "m", "collision"); err != nil {
		t.Fatal(err)
	}
	accept := govop.New(govop.Route, rt.Key, govop.Denom, "ibc/WBTC", govop.Amount, wei, govop.Incident, "m")
	if u, e := read(OpAccept, accept); e != "" || u != "ibc/WBTC=0" {
		t.Fatalf("accepting the mirror: %q %q", u, e)
	}
	if _, e := read(OpAccept, accept.With(govop.Incident, "owned")); !strings.Contains(e, "above 2^63 - 1") {
		t.Fatalf("an owned deficit past int64: %q", e)
	}
	// An acceptance is checked against the balance as AcceptMirror checks
	// it: the exact unresolved mirrored balance passes, one more is refused
	// when built, not spent after its delay; so for an owned incident.
	if _, e := read(OpAccept, accept.With(govop.Amount, "1180591620717411303425")); !strings.Contains(e, "is not within incident m's unresolved mirrored losses") {
		t.Fatalf("a mirror acceptance past its balance: %q", e)
	}
	if err := rt.RecordLoss(pk(5), "ibc/WBTC", 40, ChainGno, "owned", "collision"); err != nil {
		t.Fatal(err)
	}
	ownedAccept := accept.With(govop.Incident, "owned")
	if _, e := read(OpAccept, ownedAccept.With(govop.Amount, "40")); e != "" {
		t.Fatalf("an owned acceptance of its balance: %q", e)
	}
	if _, e := read(OpAccept, ownedAccept.With(govop.Amount, "41")); !strings.Contains(e, "is not within incident owned's unresolved losses") {
		t.Fatalf("an owned acceptance past its balance: %q", e)
	}
	// A loss is checked as the operation checks it too: a second loss of a
	// packet is refused when built.
	if _, e := read(OpLoss, mirror); !strings.Contains(e, "is recorded already") {
		t.Fatalf("a second mirror of a packet: %q", e)
	}
	if _, e := read(OpLoss, owned.With(govop.Amount, "5").With(govop.Key, pk(5))); !strings.Contains(e, "is recorded already") {
		t.Fatalf("a second loss of a packet: %q", e)
	}
	// No other operation takes an amount past int64.
	credit := govop.New(govop.Route, rt.Key, govop.Key, pk(4), govop.Denom, "ibc/WBTC", govop.To, string(alice), govop.Amount, wei)
	if _, err := FromGov(OpCredit, credit); err == nil || !strings.Contains(err.Error(), "above 2^63 - 1") {
		t.Fatalf("a credit past int64: %v", err)
	}
}
