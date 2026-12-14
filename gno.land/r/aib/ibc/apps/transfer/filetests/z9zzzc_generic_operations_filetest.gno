// PKGPATH: gno.land/r/aib/ibc/apps/transfer/impl/later
package later

import (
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
// convert 5 for g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu
