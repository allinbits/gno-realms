package controls

import (
	"errors"
	"sort"
	"strconv"
	"strings"

	"gno.land/p/aib/ibc/ics20/govop/v0"
	"gno.land/p/nt/ufmt/v0"
)

// The governance operations a transfer implementation applies on a decision
// of gno.land/r/aib/ibc/ibcgov (through the transfer proxy's GovCheck and
// GovApply). Their parameters travel in the format of
// gno.land/p/aib/ibc/ics20/govop/v0, as named string fields; FromGov reads
// them into Params.
const (
	OpEnroll       = govop.OpEnroll
	OpDenom        = govop.OpDenom
	OpCollector    = govop.OpCollector
	OpRefuse       = govop.OpRefuse
	OpUnrefuse     = govop.OpUnrefuse
	OpVoid         = govop.OpVoid
	OpRestore      = govop.OpRestore
	OpCredit       = govop.OpCredit
	OpSweep        = govop.OpSweep
	OpLoss         = govop.OpLoss
	OpRecapitalize = govop.OpRecapitalize
	OpRevokeRecap  = govop.OpRevokeRecap
	OpReduce       = govop.OpReduce
	OpAccept       = govop.OpAccept
	OpSettle       = govop.OpSettle
	OpReplace      = govop.OpReplace
	OpReopen       = govop.OpReopen
)

// Params are the parameters of a governance operation, read; each operation
// reads the fields opFields names.
type Params struct {
	Route    string
	Denom    string
	Key      string
	Client   string
	Chain    string
	Incident string
	Cause    string
	To       address
	Keys     []string
	Forged   bool
	Amount   int64
	// AmountDec is the amount as the decision gave it, a canonical decimal.
	// A loss or an accepted deficit of a mirror (losses paid on Ethereum,
	// counted in its base units: ADR pr6375 §5.5) may pass int64: Amount is
	// then 0 and AmountWide set, and Check refuses it for anything else.
	AmountDec  string
	AmountWide bool
	ID         int64
	Config     DenomConfig
	Items      []SettleItem
	Height     int64
	// Unit is the operation's unit stamp as the decision recorded it
	// (Route.Unit).
	Unit string
}

var configFields = []string{govop.Kind, govop.CapFloor, govop.SupplyCap, govop.Fee, govop.FeeFloor, govop.SendMax,
	govop.SendMin, govop.RefundCap, govop.Remote, govop.Decimals, govop.Shift}

// opFields are the fields each operation takes besides the unit stamp
// (govop.Unit), which every operation takes; any other is refused.
var opFields = map[string][]string{
	OpEnroll:       {govop.Route, govop.To, govop.Keys},
	OpDenom:        append([]string{govop.Route, govop.Denom}, configFields...),
	OpCollector:    {govop.Route, govop.To},
	OpRefuse:       {govop.Route, govop.Keys},
	OpUnrefuse:     {govop.Route, govop.Keys},
	OpVoid:         {govop.Route, govop.Keys, govop.Forged, govop.Incident},
	OpRestore:      {govop.Route, govop.Keys},
	OpCredit:       {govop.Route, govop.Key, govop.Denom, govop.To, govop.Amount},
	OpSweep:        {govop.Route, govop.Keys, govop.To},
	OpLoss:         {govop.Route, govop.Key, govop.Denom, govop.Amount, govop.Chain, govop.Incident, govop.Cause},
	OpRecapitalize: {govop.Route, govop.Denom, govop.Amount, govop.Incident},
	OpRevokeRecap:  {govop.Route, govop.ID},
	OpReduce:       {govop.Route, govop.Key, govop.Amount, govop.Incident},
	OpAccept:       {govop.Route, govop.Denom, govop.Amount, govop.Incident},
	OpSettle:       {govop.Route, govop.Client, govop.Items, govop.Incident},
	OpReplace:      {govop.Route, govop.Client, govop.Height},
	OpReopen:       {govop.Route},
}

// FromGov reads op's parameters: only the fields op takes, every amount a
// canonical decimal of at most 2^63 - 1 (this implementation counts in
// int64), decimals and shift within their bounds, lists of at most MaxKeys.
func FromGov(op string, g govop.Params) (Params, error) {
	fields, ok := opFields[op]
	if !ok {
		return Params{}, errors.New("controls: unknown operation " + strconv.Quote(op))
	}
	for _, n := range g.Names() {
		if n != govop.Unit && !contains(fields, n) {
			return Params{}, errors.New("controls: operation " + op + " takes no field " + strconv.Quote(n))
		}
	}
	var p Params
	var err error
	num := func(name string) int64 {
		s, ok := g.Get(name)
		if !ok || err != nil {
			return 0
		}
		v, e := parseInt64(s)
		if e != nil {
			err = ufmt.Errorf("controls: %s: %v", name, e)
		}
		return v
	}
	p.Route, p.Denom, p.Key, p.Client = g.Str(govop.Route), g.Str(govop.Denom), g.Str(govop.Key), g.Str(govop.Client)
	p.Chain, p.Incident, p.Cause, p.Unit = g.Str(govop.Chain), g.Str(govop.Incident), g.Str(govop.Cause), g.Str(govop.Unit)
	p.To = address(g.Str(govop.To))
	p.Keys = govop.List(g.Str(govop.Keys))
	if len(p.Keys) > MaxKeys {
		return Params{}, ufmt.Errorf("controls: more than %d keys", MaxKeys)
	}
	switch g.Str(govop.Forged) {
	case "", "false":
	case "true":
		p.Forged = true
	default:
		return Params{}, errors.New("controls: forged is true or false")
	}
	if s, ok := g.Get(govop.Amount); ok && (op == OpLoss || op == OpAccept) {
		if !govop.IsAmount(s) {
			return Params{}, errors.New("controls: amount: " + strconv.Quote(s) + " is not a canonical decimal")
		}
		p.AmountDec = s
		if v, e := strconv.ParseInt(s, 10, 64); e == nil {
			p.Amount = v
		} else {
			p.AmountWide = true
		}
	} else {
		p.Amount = num(govop.Amount)
		if ok {
			p.AmountDec = s
		}
	}
	p.ID, p.Height = num(govop.ID), num(govop.Height)
	c := &p.Config
	c.Kind, c.Remote = g.Str(govop.Kind), g.Str(govop.Remote)
	c.CapFloor, c.SupplyCap, c.Fee, c.FeeFloor = num(govop.CapFloor), num(govop.SupplyCap), num(govop.Fee), num(govop.FeeFloor)
	c.SendMax, c.SendMin, c.RefundCap = num(govop.SendMax), num(govop.SendMin), num(govop.RefundCap)
	decimals, shift := num(govop.Decimals), num(govop.Shift)
	if err != nil {
		return Params{}, err
	}
	if decimals > MaxDecimals {
		return Params{}, ufmt.Errorf("controls: a voucher has 0 to %d decimals, not %d", MaxDecimals, decimals)
	}
	if shift > MaxShift {
		return Params{}, ufmt.Errorf("controls: a shift is 0 to %d, not %d", MaxShift, shift)
	}
	c.Decimals, c.Shift = int(decimals), int(shift)
	items := govop.List(g.Str(govop.Items))
	if len(items) > MaxKeys {
		return Params{}, ufmt.Errorf("controls: more than %d items", MaxKeys)
	}
	for _, s := range items {
		f := strings.Split(s, ":")
		if len(f) != 3 {
			return Params{}, errors.New("controls: a settlement item is sequence:action:amount, not " + s)
		}
		// A sequence is a packet's, uint64; an amount is this
		// implementation's, int64.
		seq, e1 := strconv.ParseUint(f[0], 10, 64)
		action, e2 := strconv.ParseUint(f[1], 10, 8)
		amount, e3 := parseInt64(f[2])
		if e1 != nil || e2 != nil || e3 != nil || !govop.IsAmount(f[0]) || !govop.IsAmount(f[1]) {
			return Params{}, errors.New("controls: not a settlement item: " + s)
		}
		p.Items = append(p.Items, SettleItem{Seq: seq, Action: uint8(action), Amount: amount})
	}
	return p, nil
}

// Gov writes p as op's parameters, the fields op takes and the unit stamp
// when p has one (FromGov's inverse, for tests and tooling: ibcgov builds
// its own).
func (p Params) Gov(op string) govop.Params {
	c := p.Config
	var items []string
	for _, it := range p.Items {
		items = append(items, strconv.FormatUint(it.Seq, 10)+":"+strconv.Itoa(int(it.Action))+":"+strconv.FormatInt(it.Amount, 10))
	}
	i64 := func(v int64) string { return strconv.FormatInt(v, 10) }
	all := map[string]string{
		govop.Route: p.Route, govop.Denom: p.Denom, govop.Key: p.Key, govop.Client: p.Client, govop.Chain: p.Chain,
		govop.Incident: p.Incident, govop.Cause: p.Cause, govop.To: string(p.To), govop.Keys: strings.Join(p.Keys, ","),
		govop.Forged: strconv.FormatBool(p.Forged), govop.Amount: amountDec(p), govop.ID: i64(p.ID),
		govop.Items: strings.Join(items, ","), govop.Height: i64(p.Height),
		govop.Kind: c.Kind, govop.CapFloor: i64(c.CapFloor), govop.SupplyCap: i64(c.SupplyCap), govop.Fee: i64(c.Fee),
		govop.FeeFloor: i64(c.FeeFloor), govop.SendMax: i64(c.SendMax), govop.SendMin: i64(c.SendMin),
		govop.RefundCap: i64(c.RefundCap), govop.Remote: c.Remote,
		govop.Decimals: strconv.Itoa(c.Decimals), govop.Shift: strconv.Itoa(c.Shift),
	}
	// An empty unit is left out: GovCheck then gives the stamp rather
	// than comparing it.
	var g govop.Params
	if p.Unit != "" {
		g = g.With(govop.Unit, p.Unit)
	}
	for _, n := range opFields[op] {
		g = g.With(n, all[n])
	}
	return g
}

// amountDec is p's amount as a decimal: AmountDec when set, else Amount.
func amountDec(p Params) string {
	if p.AmountDec != "" {
		return p.AmountDec
	}
	return strconv.FormatInt(p.Amount, 10)
}

// parseInt64 reads a canonical decimal of at most 2^63 - 1.
func parseInt64(s string) (int64, error) {
	if !govop.IsAmount(s) {
		return 0, errors.New(strconv.Quote(s) + " is not a canonical decimal")
	}
	v, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		return 0, errors.New(s + " is above 2^63 - 1")
	}
	return v, nil
}

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

// Unit is the unit stamp of op's amounts on the route (ADR pr6375 §5.5: a
// gno.land amount in a decision names its unit): the denoms they are counted
// in, each with its shift, as "denom=shift" sorted and comma-separated; ""
// for an operation without amounts. A denom of the route takes its
// configured shift; a denom the route does not configure yet takes the one
// the operation configures (OpDenom). Every other reference resolves, or
// Check refuses the operation before a stamp is given.
func (rt *Route) Unit(op string, p Params) string {
	set := map[string]bool{}
	add := func(denom string) {
		if denom != "" {
			set[denom] = true
		}
	}
	received := func(key string) {
		if c := rt.claim(key); c != nil {
			add(c.Denom)
		} else if e := rt.sweep(key); e != nil {
			add(e.Denom)
		}
	}
	switch op {
	case OpDenom, OpCredit, OpLoss, OpRecapitalize, OpAccept:
		add(p.Denom)
	case OpReduce:
		received(p.Key)
	case OpSettle:
		for _, it := range p.Items {
			key := PacketKey(p.Client, it.Seq)
			if it.Action == SettleForgedReceive {
				received(key)
			} else if r := rt.send(key); r != nil {
				add(r.Denom)
			}
		}
	default:
		return ""
	}
	// A mirror's amount is in Ethereum's base units: shift 0, whatever the
	// denom's (ADR pr6375 §5.5).
	mirror := (op == OpLoss && p.Chain == ChainEthereum) || (op == OpAccept && rt.Incident(p.Denom, p.Incident).Mirror)
	var out []string
	for denom := range set {
		shift := p.Config.Shift // OpDenom's own, for a denom not configured yet
		if d := rt.Denom(denom); d != nil {
			shift = d.Config.Shift
		}
		if mirror {
			shift = 0
		}
		out = append(out, denom+"="+strconv.Itoa(shift))
	}
	sort.Strings(out)
	return strings.Join(out, ",")
}

// Check validates op against the route's own records as they stand,
// changing nothing, and reports whether it must wait the 7-day delay
// whatever the governance realm decides: a new denom, or a denom change that
// loosens (ADR pr6375 §7.5). The transfer implementation answers GovCheck
// with it; applying the operation re-checks everything.
func (r *Registry) Check(op string, p Params) (queued bool, err error) {
	rt := r.Route(p.Route)
	if op == OpEnroll || rt == nil {
		return false, nil // the implementation checks the route's existence
	}
	switch op {
	case OpDenom:
		if err := p.Config.Validate(); err != nil {
			return false, err
		}
		d := rt.Denom(p.Denom)
		if d == nil {
			return true, nil
		}
		old := d.Config
		if old.Kind != p.Config.Kind {
			return false, errors.New("controls: a denom never changes accounting")
		}
		if old.Decimals != p.Config.Decimals || old.Shift != p.Config.Shift {
			return false, ufmt.Errorf("controls: a denom's unit is fixed by its first configuration: decimals %d, shift %d", old.Decimals, old.Shift)
		}
		return Loosens(old, p.Config), nil
	case OpCredit, OpLoss, OpRecapitalize, OpAccept:
		// Its amount is in the denom's unit, which the route must know.
		if rt.Denom(p.Denom) == nil {
			return false, errors.New("controls: route " + rt.Key + " does not configure " + p.Denom)
		}
		// Only a mirror's amount, in Ethereum's base units, may pass int64.
		mirror := (op == OpLoss && p.Chain == ChainEthereum) || (op == OpAccept && rt.Incident(p.Denom, p.Incident).Mirror)
		if !mirror && p.AmountWide {
			return false, errors.New("controls: amount: " + p.AmountDec + " is above 2^63 - 1")
		}
		// A loss or an acceptance is checked as the operation itself checks
		// it, against the records as they stand: refused when built and
		// recorded, not spent after its delay.
		var err error
		switch {
		case op == OpLoss && mirror:
			_, err = rt.checkMirrorLoss(p.Key, p.Denom, p.AmountDec, p.Incident, p.Cause)
		case op == OpLoss:
			err = rt.checkLoss(p.Key, p.Denom, p.Amount, p.Chain, p.Incident, p.Cause)
		case op == OpAccept && mirror:
			_, err = rt.checkAcceptMirror(p.Denom, p.AmountDec, p.Incident)
		case op == OpAccept:
			err = rt.checkAccept(p.Denom, p.Amount, p.Incident)
		}
		if err != nil {
			return false, err
		}
	case OpReduce:
		if rt.claim(p.Key) == nil && rt.sweep(p.Key) == nil {
			return false, errors.New("controls: no claim or sweep entry " + p.Key)
		}
	case OpVoid:
		for _, k := range p.Keys {
			if !rt.Voidable(k, p.Forged) {
				return false, errors.New("controls: " + k + " cannot be voided that way as it stands")
			}
		}
	case OpRestore:
		for _, k := range p.Keys {
			if c := rt.claim(k); c == nil || c.State != Withheld {
				return false, errors.New("controls: " + k + " is no withheld claim")
			}
		}
	case OpRevokeRecap:
		if rc, ok := rt.Recap(p.ID); !ok || rc.Paid || rc.Revoked {
			return false, ufmt.Errorf("controls: no unpaid recapitalization %d on route %s", p.ID, rt.Key)
		}
	case OpReopen:
		if !rt.IsClosed() {
			return false, errors.New("controls: route " + rt.Key + " is not closed")
		}
	case OpSettle:
		if r.RetiredRouteOf(p.Client) != rt.Key {
			return false, errors.New("controls: " + p.Client + " is no client a replacement retired from route " + rt.Key)
		}
		// Every item names a record, whose denom gives its amount's unit.
		for i, it := range p.Items {
			key := PacketKey(p.Client, it.Seq)
			if it.Action == SettleForgedReceive {
				if rt.claim(key) == nil && rt.sweep(key) == nil {
					return false, ufmt.Errorf("controls: item %d: no receive of %s booked", i, key)
				}
			} else if rt.send(key) == nil {
				return false, ufmt.Errorf("controls: item %d: no send record for %s", i, key)
			}
		}
	}
	return false, nil
}
