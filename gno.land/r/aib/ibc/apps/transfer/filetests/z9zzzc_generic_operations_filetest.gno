// PKGPATH: gno.land/r/aib/ibc/apps/transfer/impl/later
package later

import (
	"strconv"
	"strings"
	"testing"
	"time"

	"gno.land/p/aib/ibc/ics20/govop/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/r/aib/ibc/apps/transfer"
	controlsimpl "gno.land/r/aib/ibc/apps/transfer/impl/controls/v0"
	ics20impl "gno.land/r/aib/ibc/apps/transfer/impl/ics20/v0"
	_ "gno.land/r/aib/ibc/core/impl/v0"
	"gno.land/r/aib/ibc/ibcgov"
)

const self = "gno.land/r/aib/ibc/apps/transfer/impl/later"

var bob = testutils.TestAddress("bob")

// later stands for a later implementation (impl/controls/v0 around the plain
// app) that adds one governance operation, "set precision", and one holder
// operation, "convert" (ADR pr6375 §5.5, "One generic operation on each
// side"): neither the proxy nor ibcgov changes for them.
type later struct {
	transfer.Logic
	transfer.ControlsLogic
}

func (later) Version() string { return "v1" }

func (l later) GovCheck(op string, params []byte) (string, bool, string) {
	if op != "set precision" {
		return l.ControlsLogic.GovCheck(op, params)
	}
	g, err := govop.Decode(params)
	if err != nil {
		return "", false, err.Error()
	}
	if g.Str("denom") == "" {
		return "", false, "set precision names a denom"
	}
	unit := g.Str("denom") + "=12"
	if u, stamped := g.Get(govop.Unit); stamped && u != unit {
		return "", false, "stale unit " + u
	}
	return unit, false, ""
}

func (l later) GovApply(_ int, rlm realm, op string, params []byte) string {
	if op != "set precision" {
		return l.ControlsLogic.GovApply(0, rlm, op, params)
	}
	g, _ := govop.Decode(params)
	if g.Str("fail") != "" {
		// Shows what reached the implementation: the decision's fields and
		// the unit stamp ibcgov recorded.
		var got []string
		for _, n := range g.Names() {
			got = append(got, n+"="+g.Str(n))
		}
		return "received " + strings.Join(got, " ")
	}
	return ""
}

func (later) HolderOp(_ int, rlm realm, holder address, op, params string) string {
	if op != "convert" {
		panic("unknown holder operation " + op)
	}
	return "convert " + params + " for " + string(holder)
}

func newLater(s transfer.Store) transfer.Logic {
	l := controlsimpl.New(ics20impl.New(s), s)
	return later{Logic: l, ControlsLogic: l.(transfer.ControlsLogic)}
}

func init(cur realm) {
	transfer.RegisterImpl(cross(cur), newLater, "v1", nil, true)
}

func advance(d time.Duration) {
	ctx := testing.GetContext()
	ctx.Time = ctx.Time.Add(d)
	testing.SetContext(ctx)
}

func govern(cur realm, req ibcgov.Request) int64 {
	testing.SetRealm(testing.NewUserRealm(ibcgov.Governor()))
	ibcgov.Govern(cross(cur), req)
	testing.SetRealm(testing.NewCodeRealm(self))
	return ibcgov.LastDecision()
}

func execute(cur realm, id int64) {
	advance(7*24*time.Hour + time.Second)
	ibcgov.Execute(cross(cur), id)
}

func decided(id int64) string {
	d, _ := ibcgov.Decision(id)
	return d.State() + " - " + d.Note
}

func main(cur realm) {
	switched := govern(cur, ibcgov.NewTransferUpdateImplRequest(cross(cur), self))
	execute(cur, switched)
	println("active:", transfer.ImplPath(), transfer.ImplVersion())

	// A governance operation ibcgov has no builder for: checked and stamped
	// by the implementation, always 7 days, applied by it.
	r := ibcgov.NewTransferOpRequest(cross(cur), "", "set precision", "denom=ibc/X\nshift=9")
	println(r.Description())
	id := govern(cur, r)
	println("recorded:", decided(id))
	execute(cur, id)
	println("executed:", decided(id))
	id = govern(cur, ibcgov.NewTransferOpRequest(cross(cur), "", "set precision", "denom=ibc/X\nshift=9\nfail=yes"))
	execute(cur, id)
	println("what reached it:", decided(id))
	println("refused when built:", revive(func() { ibcgov.NewTransferOpRequest(cross(cur), "", "set precision", "shift=9") }))
	// A name with '_' reaches the implementation, which refuses one it does
	// not know.
	println("set_precision:", revive(func() { ibcgov.NewTransferOpRequest(cross(cur), "", "set_precision", "denom=ibc/X") }))

	// The bounds hold with the unit stamp: 31 fields and the stamp fit the
	// format's 32, a 32nd field does not; and an encoding that fits only
	// without the stamp is refused when built, never left to fail later.
	fields := func(n int) string {
		lines := []string{"denom=ibc/X"}
		for i := 1; i < n; i++ {
			lines = append(lines, "f"+strconv.Itoa(i)+"=v")
		}
		return strings.Join(lines, "\n")
	}
	println("31 fields:", revive(func() { ibcgov.NewTransferOpRequest(cross(cur), "", "set precision", fields(31)) }) == nil)
	println("32 fields:", revive(func() { ibcgov.NewTransferOpRequest(cross(cur), "", "set precision", fields(32)) }))
	unstamped := func(l int) int {
		return len(govop.New("denom", "ibc/X", "big", strings.Repeat("a", l)).Encode())
	}
	l := govop.MaxSize - 64
	for unstamped(l+1) <= govop.MaxSize {
		l++
	}
	// unstamped(l) is the largest that fits without the stamp.
	println("fits only without the stamp:", unstamped(l) <= govop.MaxSize, revive(func() {
		ibcgov.NewTransferOpRequest(cross(cur), "", "set precision", "denom=ibc/X\nbig="+strings.Repeat("a", l))
	}))
	// A free-form value is shown inert: no link or markup in the proposal.
	r = ibcgov.NewTransferOpRequest(cross(cur), "", "set precision", "denom=ibc/X\nnote=[click](https://example.com) **bold**")
	println(r.Description())

	// A holder operation, with the caller as the holder.
	testing.SetRealm(testing.NewUserRealm(bob))
	println(transfer.HolderOp(cross(cur), "convert", "5"))
}

// Output:
// active: gno.land/r/aib/ibc/apps/transfer/impl/later v1
// transfer operation "set precision": denom=ibc/X; shift=9 [unit ibc/X=12]
// recorded: pending - queued 7 days
// executed: applied - set precision
// what reached it: spent - spent: received denom=ibc/X fail=yes shift=9 unit=ibc/X=12
// refused when built: ibcgov: set precision names a denom
// set_precision: ibcgov: controls: unknown operation "set_precision"
// 31 fields: true
// 32 fields: ibcgov: the operation's parameters with their unit stamp exceed the format's bounds (32 fields, 16384 bytes)
// fits only without the stamp: true ibcgov: the operation's parameters with their unit stamp exceed the format's bounds (32 fields, 16384 bytes)
// transfer operation "set precision": denom=ibc/X; note=\[click\]\(https://example\.com\) \*\*bold\*\* [unit ibc/X=12]
// convert 5 for g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu
