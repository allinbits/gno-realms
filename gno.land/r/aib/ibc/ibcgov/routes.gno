package ibcgov

import (
	"chain"
	"strconv"
	"strings"

	"gno.land/p/aib/encoding/ethaddr/v0"
	"gno.land/p/aib/ibc/ics20/govop/v0"
	"gno.land/p/aib/ibc/ics20/v0"
	"gno.land/p/aib/jsonmd/v0"
	"gno.land/r/aib/ibc/apps/transfer"
	"gno.land/r/aib/ibc/core"
)

// The builders of the Ethereum route controls kept by the transfer app (ADR
// pr6375 §7.1, §7.8, §7.9, §7.12, §7.13). This realm depends on no transfer
// implementation's types (ADR pr6375 §5.5): it hands the transfer proxy an
// operation's parameters as named string fields (gno.land/p/aib/ibc/ics20/
// govop/v0), amounts as canonical decimal strings, and reads the route
// topology through transfer.Routes. The installed implementation validates
// every operation, through transfer.GovCheck, when the decision is built (a
// refusal panics) and when it is recorded (a refusal spends it), says when a
// denom change must wait, and gives the unit stamp of its amounts, recorded
// with the decision; transfer.GovApply re-checks everything, the stamp
// included, and refuses (the decision is spent) rather than panics. Delays: enrolling a
// route, a new denom, raising a limit, a new fee collector, unrefusing
// recipients, credits, sweep payments, losses, recapitalizations, reductions,
// accepted deficits, reconciliation settlements and route replacements wait 7
// days; lowering a limit, refusing recipients, a void of packets a guardian
// named and a restore of withheld claims apply at once.

// view is the transfer app's route topology.
func view() transfer.RouteView {
	rd := transfer.Routes()
	if rd == nil {
		panic("ibcgov: the transfer app keeps no route controls (install transfer impl/controls/v0 first)")
	}
	return rd
}

// routeParams is a decision applied through transfer.GovApply.
type routeParams struct {
	op string
	p  govop.Params
	// enrolment and replacement also change this realm's records.
	enroll  bool
	replace string // the old client a replacement retires
	// generic is an operation this realm has no builder for
	// (NewTransferOpRequest); without a route it is global.
	generic bool
}

// deferredBy defers a decision paying out of a route while the matching
// function is flagged: a sweep payment under a payouts flag, a settlement
// paying refunds under a refunds hold.
func (p *routeParams) deferredBy() string {
	route := p.p.Str(govop.Route)
	switch p.op {
	case govop.OpSweep:
		if Flagged(route, FnPayouts) {
			return "the payouts of route " + route + " are flagged"
		}
	case govop.OpSettle:
		for _, it := range govop.List(p.p.Str(govop.Items)) {
			// action 1 (a genuine refund) with an amount above 0 pays.
			if f := strings.Split(it, ":"); len(f) == 3 && f[1] == "1" && f[2] != "0" && Flagged(route, FnRefunds) {
				return "the refunds of route " + route + " are held"
			}
		}
	}
	return ""
}

func (p *routeParams) apply(cur realm, t int64) (string, string) {
	route, client := p.p.Str(govop.Route), p.p.Str(govop.Client)
	if p.op == govop.OpCredit || p.op == govop.OpSweep {
		// An implementation registered during the delay is a bridge realm
		// too (mustPayee).
		to := p.p.Str(govop.To)
		if b := BridgeRealm(address(to)); b != "" {
			return "", "the payee " + to + " is a realm of the bridge (" + b + ")"
		}
	}
	identity := ""
	if p.enroll {
		// Re-check the client on the live state (ADR pr6375 §7.5): one that
		// froze or expired during the delay takes no route, in neither realm.
		if refusal := checkRouteClient(route); refusal != "" {
			return "", refusal
		}
		var refusal string
		if identity, refusal = enrolIdentity(route, govop.List(p.p.Str(govop.Keys))[0]); refusal != "" {
			return "", refusal
		}
		if refusal = checkEnrol(route); refusal != "" {
			return "", refusal
		}
	}
	var g *routeGov
	if !p.enroll && !(p.generic && route == "") {
		if g = enrolledGov(route); g == nil {
			return "", "no route " + route
		}
	}
	if p.op == govop.OpDenom {
		if refusal := checkForeignDenom(route, p.p.Str(govop.Denom), p.p.Str(govop.Kind)); refusal != "" {
			return "", refusal
		}
	}
	if p.replace != "" {
		// Re-check the new client before retiring the old one.
		if refusal := checkRouteClient(client); refusal != "" {
			return "", refusal
		}
		if view().Client(route) != p.replace {
			return "", "the route's client is no longer " + p.replace
		}
		if refusal := checkIdentity(route, client); refusal != "" {
			return "", refusal
		}
		if refusal := checkBoundForReplace(g); refusal != "" {
			return "", refusal
		}
	}
	if refusal := transfer.GovApply(cross(cur), p.op, p.p.Encode()); refusal != "" {
		return "", refusal
	}
	note := p.op
	if p.enroll {
		// The enrolment adopts the route's provisional record, with its
		// seats, flags and seat generations, or creates the record (ADR 0007
		// §5).
		g = govOf(route)
		if g == nil {
			g = newRecord(route, core.ClientChainIdentity(route))
		} else {
			note += " (adopting its provisional record)"
		}
		g.enrolled, g.identity, g.payEpochAt = true, identity, t
	}
	if p.replace != "" {
		// The two-phase epoch switch (ADR pr6375 §7.12): while the
		// governance epoch runs over the old client, it is retired for
		// transfers only, until IBCAdmin's epoch notice moves the epoch.
		// Read once: retiring ports and the meters below change neither the
		// epoch nor the graph.
		expected := onExpectedPath(g, p.replace)
		retired := " retired"
		switch {
		case expected:
			// The epoch runs over it, or may still move through it.
			core.RetireClientPort(cross(cur), p.replace, transfer.PortID)
			awaitGov(g, p.replace)
			retired = " retired for transfers"
		case g.epoch != 0 && !core.IsClientRetiredFor(p.replace, GovPort):
			// A client of the governance channel's route that the graph
			// does not hold may still be a prefix endpoint of a catch-up
			// (the graph may have had no room for its transition): it is
			// never retired for the gov port by a replacement, only by an
			// authenticated epoch switch passing it (one that did already is
			// retired for good here). Its open gov port is
			// inert meanwhile: a notice over it needs an active transition
			// approving it, and decisions go over the epoch's client only.
			core.RetireClientPort(cross(cur), p.replace, transfer.PortID)
			retired = " retired for transfers (kept for governance)"
		case !core.IsClientRetired(p.replace):
			core.RetireClient(cross(cur), p.replace)
		}
		// After a migration every meter starts empty (ADR pr6375 §7.1): a
		// new payouts epoch, reset lazily in constant work.
		bumpPayoutsEpoch(g, t)
		note += ": client " + p.replace + retired + ", meters emptied"
		// The new client is the route's alias from now on: flags standing
		// under its own id join the route's.
		if n := foldFlags(g, client, t); n > 0 {
			note += ", " + strconv.Itoa(n) + " flags of " + client + " moved to the route"
		}
		if expected {
			note += "; governance epoch " + strconv.FormatUint(uint64(g.epoch), 10) + " stays over " + epochClient(g) + " until IBCAdmin's epoch notices arrive"
		}
	}
	return note, ""
}

// routeRequest builds a decision of the transfer app's operation op:
// queued is this realm's own delay rule. The implementation checks the
// operation now (a refusal panics) and gives the unit stamp of its amounts,
// which the parameters and the text record (stampUnit).
func routeRequest(cur realm, op, kind, text string, p govop.Params, queued bool) Request {
	rp := &routeParams{op: op}
	text = rp.stampUnit(p, text)
	sc := routeScope(p.Str(govop.Route))
	return propose(cur, kind, text, func(cur realm, made, t int64) {
		decideRoute(cur, kind, text, rp, made, t, queued, sc)
	})
}

// stampUnit checks p as rp's operation with the transfer app (a refusal
// panics), records p with its unit stamp in rp, and returns text naming the
// unit of its amounts (ADR pr6375 §5.5).
func (rp *routeParams) stampUnit(p govop.Params, text string) string {
	unit, _, refusal := transfer.GovCheck(rp.op, p.Encode())
	if refusal != "" {
		panic("ibcgov: " + refusal)
	}
	rp.p = p.With(govop.Unit, unit)
	if len(rp.p.Encode()) > govop.MaxSize || len(rp.p.Names()) > govop.MaxFields {
		panic("ibcgov: the operation's parameters with their unit stamp exceed the format's bounds (" +
			strconv.Itoa(govop.MaxFields) + " fields, " + strconv.Itoa(govop.MaxSize) + " bytes)")
	}
	if unit != "" {
		// The stamp is the implementation's, opaque here: shown inert.
		text += " [unit " + jsonmd.Text(unit) + "]"
	}
	return text
}

// decideRoute records a decision of the transfer app: the implementation
// checks it again on the state as it stands (a refusal spends it), and it
// waits the 7-day delay when this realm's rule or the implementation says so
// (a new denom, a denom change that loosens).
func decideRoute(cur realm, kind, text string, rp *routeParams, made, t int64, queued bool, sc scope) {
	if sc.check() == "" {
		_, wait, refusal := transfer.GovCheck(rp.op, rp.p.Encode())
		if refusal != "" {
			spendAtRecording(kind, text, rp, made, t, refusal, sc)
			return
		}
		queued = queued || wait
	}
	decide(cur, kind, text, rp, made, t, queued, sc)
}

// mustRoute is the key of the route route names, a route key or one of its
// clients, current or retired (routeKeyOf); it panics if there is none.
func mustRoute(route string) string {
	return mustEnrolledGov(route).key
}

func mustIncident(s string) {
	if !isIdent(s, 32) {
		panic("ibcgov: an incident is 1 to 32 characters of a-z, 0-9 and '-'")
	}
}

func mustKeys(list string) []string {
	keys := splitList(list)
	if len(keys) == 0 || len(keys) > govop.MaxKeys {
		panic("ibcgov: name 1 to " + strconv.Itoa(govop.MaxKeys) + " packet keys")
	}
	for _, k := range keys {
		if _, _, ok := govop.ParsePacketKey(k); !ok {
			panic("ibcgov: not a packet key: " + k)
		}
	}
	return keys
}

// checkRouteClient is why client cannot take a route now, as a new route's
// client or a replacement's, or "": an Active Ethereum client with its
// counterparty registered, not retired, and no route's client already. On a
// fresh deployment the transfer app starts with the route controls, so an
// Ethereum client that is no route's carries nothing and holds no transfer
// state a route's key would no longer reach.
func checkRouteClient(client string) string {
	switch {
	case !core.IsRouterClient(client):
		return client + " is not an Ethereum or Arc client"
	case core.IsClientRetiredAny(client):
		// Retired on any port, governance's included (an epoch notice moved
		// past it): a client Ethereum retired takes no route.
		return client + " is retired"
	case core.ClientStatus(client) != "Active":
		return client + " is not Active"
	case core.CounterpartyClientID(client) == "":
		return client + " has no counterparty registered"
	}
	if rd := transfer.Routes(); rd != nil {
		if rd.RouteOf(client) != "" || rd.RetiredRouteOf(client) != "" {
			return client + " is a route's client already"
		}
	}
	return ""
}

// checkEnrol is why client cannot be enrolled as a new route now, or "": no
// route of that key is enrolled, and its chain is free or reserved by the
// key's own provisional record (ADR 0007 §4: one route per counterparty
// chain, however many chains). Checked when an enrolment is requested and
// again when it executes, so of two requested together for one chain only
// the first applies.
func checkEnrol(client string) string {
	if enrolledGov(client) != nil {
		return client + " is a route already"
	}
	return checkChainFree(client, client)
}

// enrolIdentity is the identity client gives a new route, or why it cannot
// (ADR pr6375 §7.12, "Route identity is preserved"): its verifier must name
// one, and the bridge's router must be the router it reads, so the protected
// contracts and the history the route authenticates are the same router's.
func enrolIdentity(client, router string) (string, string) {
	identity, read := core.ClientRouteIdentity(client)
	switch {
	case identity == "":
		return "", client + "'s verifier names no route identity"
	case read != router:
		return "", "the bridge's router " + router + " is not the router " + read + " that " + client + " reads"
	}
	return identity, ""
}

// checkBoundForReplace is why the route's client cannot be replaced yet, or
// "": not before the governance channel is bound. Ethereum's epoch 1 pairs
// its router client with the route's original gno client; a replacement
// before the binding would retire that client for good and leave the binding
// to open epoch 1 over a pair Ethereum does not use, which nothing could
// repair (Ethereum refuses an emergency recovery until it records its first
// decision from gno.land). A client that fails before the binding is
// recovered in place (NewRecoverClientRequest, same id), or the unlaunched
// deployment is restarted.
func checkBoundForReplace(g *routeGov) string {
	if g.epoch == 0 {
		return "the governance channel is not bound yet: the route's client is replaced only after the binding (before it, recover the client in place, or restart the deployment)"
	}
	return ""
}

// RouteIdentity is the identity route recorded at its enrolment (route is a
// route key or one of its clients), "" if there is no such route: the
// Ethereum chain id, genesis validators root, ICS26 router and commitments
// slot every client of the route authenticates.
func RouteIdentity(route string) string {
	if g := enrolledGov(routeKeyOf(route)); g != nil {
		return g.identity
	}
	return ""
}

// checkIdentity is why client cannot replace route's client, or "": it must
// authenticate the history the route recorded at its enrolment (ADR pr6375
// §7.12). A client of another chain or router, however genuine, would prove
// that router's receipts, not the route's: moving a route there is a
// migration of its own, not a replacement.
func checkIdentity(route, client string) string {
	want := RouteIdentity(route)
	got, _ := core.ClientRouteIdentity(client)
	if want == "" || got != want {
		return client + " authenticates " + quoteIdentity(got) + ", not route " + route + "'s " + quoteIdentity(want)
	}
	return ""
}

func quoteIdentity(s string) string {
	if s == "" {
		return "no route identity"
	}
	return "(" + s + ")"
}

// bridgeRealms are the realms of the bridge with no withdrawal entry point.
// Every implementation the core and transfer proxies ever registered is one
// too, read from their registries (BridgeRealm), so a registration after
// deployment is covered at once, and so is every library realm a transfer
// implementation declares it wraps (transfer.RegisterImpl's wraps: the plain
// ICS-20 app under impl/controls/v0): no versioned path is listed here.
var bridgeRealms = []string{
	CorePath,
	TransferPath,
	PkgPath,
	"gno.land/r/aib/ibc/ethrelay",
}

// bridgeRealmByAddr is bridgeRealms keyed by package address, built once:
// BridgeRealm is read on every receive and every claim payout.
var bridgeRealmByAddr = func() map[address]string {
	m := make(map[address]string, len(bridgeRealms))
	for _, p := range bridgeRealms {
		m[chain.PackageAddress(p)] = p
	}
	return m
}()

// BridgeRealm is which realm of the bridge a is, or "" for none: its path,
// or "a registered implementation". A credit to one of them is swept (ADR
// pr6375 §7.1), never paid to an address whose code could not move it, and
// none can be a fee collector.
func BridgeRealm(a address) string {
	if p, ok := bridgeRealmByAddr[a]; ok {
		return p
	}
	// Every registered implementation, superseded ones included (a registry
	// only grows): one keyed lookup in each proxy's address index, whatever
	// the number registered.
	if core.IsImplAddress(a) || transfer.IsImplAddress(a) {
		return "a registered implementation"
	}
	return ""
}

// mustCollector reads a fee collector: an address that is no realm of the
// bridge (the transfer app checks it again when the decision executes,
// against every implementation registered by then).
func mustCollector(s string) address {
	a := mustAddr(s)
	if p := BridgeRealm(a); p != "" {
		panic("ibcgov: the fee collector " + string(a) + " is a realm of the bridge (" + p + ")")
	}
	return a
}

// mustPayee reads the recipient of a credit or a sweep payment: an address
// that is no realm of the bridge, whose code could not move what it is paid
// (checked again when the decision executes, against every implementation
// registered by then).
func mustPayee(s string) address {
	a := mustAddr(s)
	if p := BridgeRealm(a); p != "" {
		panic("ibcgov: the payee " + string(a) + " is a realm of the bridge (" + p + ")")
	}
	return a
}

// mustBridge reads the bridge contracts of a route: "router ics20 ibcAdmin",
// three distinct non-zero Ethereum addresses, space-separated. They are the
// route's protected recipients from its enrolment on (ADR pr6375 R12, §7.8).
func mustBridge(bridge string) []string {
	f := strings.Fields(bridge)
	if len(f) != 3 {
		panic("ibcgov: the bridge contracts are \"router ics20 ibcAdmin\", three Ethereum addresses, not " + bridge)
	}
	for i, s := range f {
		a, err := ethaddr.Parse(s)
		if err != nil {
			panic("ibcgov: " + err.Error())
		}
		f[i] = a.Lower()
	}
	for i, a := range f {
		if a == "0x0000000000000000000000000000000000000000" {
			panic("ibcgov: a bridge contract is a non-zero Ethereum address")
		}
		for _, b := range f[:i] {
			if a == b {
				panic("ibcgov: the router, ICS20 transfer and IBCAdmin are three contracts")
			}
		}
	}
	return f
}

func bridgeText(f []string) string {
	return "router " + f[0] + ", ICS20 transfer " + f[1] + ", IBCAdmin " + f[2]
}

// NewEnrollRouteRequest makes the Ethereum client clientID a controlled route
// of the transfer app after 7 days (enrolling a route loosens): its key is
// clientID, its fee collector feeCollector, its protected bridge contracts
// bridge ("router ics20 ibcAdmin", see mustBridge; the router must be the one
// clientID reads). The route records clientID's identity (RouteIdentity), which
// every replacement must match. Until a denom is enabled
// on it (NewSetDenomRequest), the route refuses every send and receive. The
// client is checked again when the decision executes: one no longer Active
// leaves it spent, with no route in either realm.
func NewEnrollRouteRequest(cur realm, clientID, feeCollector, bridge string) Request {
	if refusal := checkRouteClient(clientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	if refusal := checkEnrol(clientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	if refusal := checkClaim(clientID, clientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	fc := mustCollector(feeCollector)
	b := mustBridge(bridge)
	if _, refusal := enrolIdentity(clientID, b[0]); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	text := "enroll route " + clientID + " with fee collector " + string(fc) + " and bridge contracts " + bridgeText(b)
	rp := &routeParams{op: govop.OpEnroll, enroll: true}
	text = rp.stampUnit(govop.New(govop.Route, clientID, govop.To, string(fc), govop.Keys, strings.Join(b, ",")), text)
	sc := routeScope(clientID, clientID)
	return propose(cur, "enroll route", text, func(cur realm, made, t int64) {
		decideRoute(cur, "enroll route", text, rp, made, t, true, sc)
	})
}

// denomText spells out every field of a denom's configuration: the
// parameters are the record (ADR pr6375 §7.5), in the proposal's description
// and the decision's text alike.
func denomText(denom string, c govop.Params) string {
	remote := c.Str(govop.Remote)
	if remote == "" {
		remote = "-"
	}
	return denom + " kind=" + c.Str(govop.Kind) + " capFloor=" + c.Str(govop.CapFloor) + " supplyCap=" + c.Str(govop.SupplyCap) +
		" fee=" + c.Str(govop.Fee) + " feeFloor=" + c.Str(govop.FeeFloor) + " sendMax=" + c.Str(govop.SendMax) + " sendMin=" + c.Str(govop.SendMin) +
		" refundCap=" + c.Str(govop.RefundCap) + " remoteToken=" + remote +
		" decimals=" + c.Str(govop.Decimals) + " shift=" + c.Str(govop.Shift)
}

// Accountings of a denom (ADR pr6375 §7.1).
const (
	kindUnescrow = "unescrow" // a gno-native token, escrowed here
	kindMint     = "mint"     // an Ethereum token, minted here as a voucher
)

// mustAmount reads an amount of a decision: a canonical decimal string
// (govop.IsAmount), positive unless zero is allowed.
func mustAmount(what, s string, zero bool) string {
	if !govop.IsAmount(s) || (!zero && s == "0") {
		if zero {
			panic("ibcgov: " + what + " is a canonical decimal, not " + strconv.Quote(s))
		}
		panic("ibcgov: " + what + " is a positive canonical decimal, not " + strconv.Quote(s))
	}
	return s
}

// denomConfig checks a denom's configuration as NewSetDenomRequest takes it
// and returns the accounting denom (a minted denom named by its token's
// Ethereum address becomes its voucher's IBC denom on route) and the
// operation's parameters. The configuration's own rules are the transfer
// implementation's (GovCheck).
func denomConfig(route, denom, kind, capFloor, supplyCap, fee, feeFloor, sendMax, sendMin, refundCap, remoteToken string, decimals, shift int) (string, govop.Params) {
	if !isDenom(denom) {
		panic("ibcgov: not a denom: " + denom)
	}
	if kind != kindMint && kind != kindUnescrow {
		panic("ibcgov: a denom's accounting is unescrow or mint, not " + strconv.Quote(kind))
	}
	if kind == kindMint && strings.HasPrefix(denom, "0x") {
		a, err := ethaddr.Parse(denom)
		if err != nil {
			panic("ibcgov: " + err.Error())
		}
		denom = ics20.NewDenom(a.Lower(), ics20.NewHop("transfer", route)).IBCDenom()
	} else if kind == kindMint && strings.HasPrefix(denom, "ibc/") {
		// A voucher is named by its trace, not its hash (ADR 0007, foreign
		// vouchers): a raw hash is taken only for a voucher this route
		// already allocated, whose trace says whose it is.
		if path, ok := transfer.DenomPath(denom); !ok || !strings.HasPrefix(path, transfer.PortID+"/"+route+"/") {
			panic("ibcgov: " + denom + " is no voucher allocated to route " + route + ": name a new minted denom by its token's address")
		}
	}
	if (kind == kindMint) != strings.HasPrefix(denom, "ibc/") {
		panic("ibcgov: a minted denom is a voucher's ibc/ denom (or its token's address), an unescrowed one is not")
	}
	if refusal := checkForeignDenom(route, denom, kind); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	remote := ""
	if remoteToken != "" {
		a, err := ethaddr.Parse(remoteToken)
		if err != nil {
			panic("ibcgov: " + err.Error())
		}
		remote = a.Lower()
	}
	if decimals < 0 || shift < 0 {
		panic("ibcgov: decimals and shift are not negative")
	}
	p := govop.New(govop.Route, route, govop.Denom, denom, govop.Kind, kind,
		govop.CapFloor, mustAmount("capFloor", capFloor, true), govop.SupplyCap, mustAmount("supplyCap", supplyCap, true),
		govop.Fee, mustAmount("fee", fee, true), govop.FeeFloor, mustAmount("feeFloor", feeFloor, true),
		govop.SendMax, mustAmount("sendMax", sendMax, true), govop.SendMin, mustAmount("sendMin", sendMin, true),
		govop.RefundCap, mustAmount("refundCap", refundCap, true), govop.Remote, remote,
		govop.Decimals, strconv.Itoa(decimals), govop.Shift, strconv.Itoa(shift))
	return denom, p
}

// checkForeignDenom is why denom cannot be configured on route as kind, or
// "" (ADR 0007, "A voucher of one route is never a denom of another"): an
// unescrowed denom is never in the voucher namespace, allocated or not, so a
// route cannot take another's vouchers, or a voucher key another route will
// be allocated, as its own escrowed token; a minted denom already allocated
// is this route's voucher. Checked when the decision is built, recorded and
// executed.
func checkForeignDenom(route, denom, kind string) string {
	if kind == kindMint {
		if path, ok := transfer.DenomPath(denom); ok && !strings.HasPrefix(path, transfer.PortID+"/"+route+"/") {
			return denom + " is a voucher of " + path + ", not of route " + route
		}
		return ""
	}
	if strings.HasPrefix(denom, "ibc/") || transfer.IsVoucherKey(denom) {
		return denom + " is in the voucher namespace: a voucher is configured as a minted denom on its own route only"
	}
	return ""
}

// NewSetDenomRequest enables a denom on route or changes its limits (ADR
// pr6375 §7.1, §7.8, §9): kind "unescrow" (a gno-native token: denom is its
// escrow denom, "ugnot" or a GRC20 alias) or "mint" (an Ethereum token: denom
// is its token's Ethereum address, 0x…, or, once the route allocated its
// voucher on a first receive, that voucher's ibc/ denom; a new token, whose
// voucher does not exist yet, must be named by its address); capFloor the day cap floor (unescrow) or day
// cap (mint); supplyCap the voucher supply cap (mint, else 0); fee and its
// floor; sendMax and sendMin (unescrow, else 0); refundCap the refund meter's
// day cap; remoteToken (unescrow, else "") the token's GnoVoucher on Ethereum,
// which sends may never name as their receiver; decimals and shift (mint,
// else 0) the denom's unit (ADR pr6375 §5.5): its voucher's decimals, and the
// number of low-order digits of a packet amount this chain does not keep, so
// one voucher base unit is 10^shift base units of the token. Every amount is
// a canonical decimal string in those units. The unit is fixed by the
// denom's first configuration: the transfer implementation refuses a later
// request naming another, as it refuses an invalid configuration (GovCheck,
// when the request is built). A minted denom named by its
// address is configured under its computed voucher denom,
// ibc/<sha256("transfer/<route>/<lower-case address>")>, the denom this chain
// keys the token's vouchers by.
// A change that only tightens applies at once; a new denom or any loosening
// waits 7 days, as the implementation decides when the decision is recorded.
func NewSetDenomRequest(cur realm, route, denom, kind, capFloor, supplyCap, fee, feeFloor, sendMax, sendMin, refundCap, remoteToken string, decimals, shift int) Request {
	route = mustRoute(route)
	denom, p := denomConfig(route, denom, kind, capFloor, supplyCap, fee, feeFloor, sendMax, sendMin, refundCap, remoteToken, decimals, shift)
	// The implementation refuses an accounting or unit change and any
	// invalid configuration, and decides, when the decision is recorded,
	// whether it loosens (or enables the denom) and so waits: another
	// decision may have changed the configuration since the request was
	// built.
	return routeRequest(cur, govop.OpDenom, "set denom", "denom on route "+route+": "+denomText(denom, p), p, false)
}

// NewSetFeeCollectorRequest replaces a route's fee collector after 7 days.
func NewSetFeeCollectorRequest(cur realm, route, feeCollector string) Request {
	route = mustRoute(route)
	fc := mustCollector(feeCollector)
	return routeRequest(cur, govop.OpCollector, "set fee collector", "fee collector of route "+route+": "+string(fc),
		govop.New(govop.Route, route, govop.To, string(fc)), true)
}

func mustEthAddrs(list string) []string {
	items := splitList(list)
	if len(items) == 0 || len(items) > govop.MaxKeys {
		panic("ibcgov: name 1 to " + strconv.Itoa(govop.MaxKeys) + " addresses")
	}
	var out []string
	for _, it := range items {
		a, err := ethaddr.Parse(it)
		if err != nil {
			panic("ibcgov: " + err.Error())
		}
		out = append(out, a.Lower())
	}
	return out
}

// NewRefuseRecipientsRequest adds Ethereum addresses to the route's refused
// send recipients, at once: contracts beyond the protected ones its
// enrolment named (the router, ICS20 transfer and IBCAdmin) and its voucher
// tokens, which are refused already.
func NewRefuseRecipientsRequest(cur realm, route, addrs string) Request {
	route = mustRoute(route)
	list := mustEthAddrs(addrs)
	return routeRequest(cur, govop.OpRefuse, "refuse recipients", "refuse recipients on route "+route+": "+strings.Join(list, ","),
		govop.New(govop.Route, route, govop.Keys, strings.Join(list, ",")), false)
}

// NewUnrefuseRecipientsRequest removes refused send recipients after 7 days.
// The route's protected bridge contracts (its enrolment's router, ICS20
// transfer and IBCAdmin, and its voucher tokens) stay refused whatever it
// names.
func NewUnrefuseRecipientsRequest(cur realm, route, addrs string) Request {
	route = mustRoute(route)
	list := mustEthAddrs(addrs)
	return routeRequest(cur, govop.OpUnrefuse, "unrefuse recipients", "stop refusing recipients on route "+route+": "+strings.Join(list, ","),
		govop.New(govop.Route, route, govop.Keys, strings.Join(list, ",")), true)
}

// NewVoidRequest voids claims or sweep entries of route by packet key (ADR
// pr6375 §7.9): forged drops the remainders and books what was paid as lost;
// withheld keeps the remainders booked and restorable. It applies at once when
// a guardian's standing payouts flag names every packet, after 7 days
// otherwise. A void never refunds the source.
func NewVoidRequest(cur realm, route, keys string, forged bool, incident string) Request {
	route = mustRoute(route)
	mustIncident(incident)
	list := mustKeys(keys)
	// Whether a guardian named every packet is read when the decision is
	// recorded.
	named := func() bool {
		for _, k := range list {
			if !NamedSuspect(route, k) {
				return false
			}
		}
		return true
	}
	how := "withheld"
	if forged {
		how = "forged"
	}
	text := "void as " + how + " on route " + route + " (incident " + incident + "): " + strings.Join(list, ",")
	rp := &routeParams{op: govop.OpVoid}
	text = rp.stampUnit(govop.New(govop.Route, route, govop.Keys, strings.Join(list, ","), govop.Forged, strconv.FormatBool(forged), govop.Incident, incident), text)
	sc := routeScope(route)
	return propose(cur, "void", text, func(cur realm, made, t int64) {
		decideRoute(cur, "void", text, rp, made, t, !named(), sc)
	})
}

// NewRestoreRequest restores withheld claims after 7 days (ADR pr6375 §7.9:
// a withheld void can be restored). A restoration loosens: it resumes the
// claims' payouts, so it waits like every loosening and a guardian hold
// defers it. A forged void and a voided sweep entry are
// final; transfer re-checks every key when the decision applies.
func NewRestoreRequest(cur realm, route, keys string) Request {
	route = mustRoute(route)
	list := mustKeys(keys)
	text := "restore on route " + route + ": " + strings.Join(list, ",")
	return routeRequest(cur, govop.OpRestore, "restore", text, govop.New(govop.Route, route, govop.Keys, strings.Join(list, ",")), true)
}

// NewCreditRequest credits a packet by vote after 7 days (ADR pr6375 §7.9):
// only a packet received on the route with a success acknowledgement, for
// its whole payable amount (a haircut goes through NewReduceRequest), never
// above the free lock, deduplicated against every claim of the packet, and
// never to a realm of the bridge (mustPayee).
func NewCreditRequest(cur realm, route, key, denom, to, amount string) Request {
	route = mustRoute(route)
	if _, _, ok := govop.ParsePacketKey(key); !ok {
		panic("ibcgov: not a packet key: " + key)
	}
	if !isDenom(denom) {
		panic("ibcgov: a credit names a denom and a positive amount")
	}
	mustAmount("a credit's amount", amount, false)
	a := mustPayee(to)
	text := "credit " + amount + " " + denom + " to " + string(a) + " for packet " + key + " on route " + route
	return routeRequest(cur, govop.OpCredit, "credit", text,
		govop.New(govop.Route, route, govop.Key, key, govop.Denom, denom, govop.To, string(a), govop.Amount, amount), true)
}

// NewSweepRequest pays sweep entries of one denom to an address after 7
// days, never to a realm of the bridge (mustPayee).
func NewSweepRequest(cur realm, route, keys, to string) Request {
	route = mustRoute(route)
	list := mustKeys(keys)
	a := mustPayee(to)
	return routeRequest(cur, govop.OpSweep, "sweep", "pay sweep entries on route "+route+" to "+string(a)+": "+strings.Join(list, ","),
		govop.New(govop.Route, route, govop.Keys, strings.Join(list, ","), govop.To, string(a)), true)
}

// Reconciliation causes a recorded loss may name (ADR pr6375 §7.12).
var lossCauses = map[string]bool{
	"forged-delivery": true, // a delivery the honest source never sent
	"collision":       true, // a forged receipt occupied an honest packet's sequence
}

// NewRecordLossRequest records a loss a reconciliation recognized, after 7
// days: chain "gno" or "ethereum", cause one of forged-delivery, collision.
// A packet has one loss, whatever the path that books it: a receive
// represented on gno.land (a claim or a sweep entry) books its loss by a void
// as forged or a forged-receive settlement, so a "gno" loss of it is refused,
// and a second loss of any packet is refused (controls.Route.RecordLoss).
func NewRecordLossRequest(cur realm, route, key, denom, amount, chain, incident, cause string) Request {
	route = mustRoute(route)
	mustIncident(incident)
	if !lossCauses[cause] {
		panic("ibcgov: a loss cause is forged-delivery or collision (a refund paid for a delivered packet is settled with NewSettleRequest action 4)")
	}
	if chain != "gno" && chain != "ethereum" {
		panic("ibcgov: a loss happens on gno or ethereum")
	}
	if _, _, ok := govop.ParsePacketKey(key); !ok || !isDenom(denom) {
		panic("ibcgov: a loss names a packet key, a denom and a positive amount")
	}
	mustAmount("a loss's amount", amount, false)
	text := "loss of " + amount + " " + denom + " on " + chain + " for packet " + key + " on route " + route + " (" + cause + ", incident " + incident + ")"
	return routeRequest(cur, govop.OpLoss, "record loss", text,
		govop.New(govop.Route, route, govop.Key, key, govop.Denom, denom, govop.Amount, amount, govop.Chain, chain, govop.Incident, incident, govop.Cause, cause), true)
}

// NewRecapitalizeRequest authorizes a recapitalization of route's escrow of
// denom by amount after 7 days; anyone then pays it with
// transfer.Recapitalize(route, id).
func NewRecapitalizeRequest(cur realm, route, denom, amount, incident string) Request {
	route = mustRoute(route)
	mustIncident(incident)
	if !isDenom(denom) {
		panic("ibcgov: a recapitalization names a denom and a positive amount")
	}
	mustAmount("a recapitalization's amount", amount, false)
	return routeRequest(cur, govop.OpRecapitalize, "recapitalize", "recapitalize "+amount+" "+denom+" on route "+route+" (incident "+incident+")",
		govop.New(govop.Route, route, govop.Denom, denom, govop.Amount, amount, govop.Incident, incident), true)
}

// NewRevokeRecapRequest revokes the unpaid recapitalization authorization id
// of route, at once (a removal): its funding fell through, and its part of
// the incident's losses is free for another restoring decision. A reduction
// decided later revokes conflicting authorizations by itself; an accepted
// deficit does not (a recapitalization may still restore it).
func NewRevokeRecapRequest(cur realm, route string, id int64) Request {
	route = mustRoute(route)
	if id <= 0 {
		panic("ibcgov: no unpaid recapitalization " + itoa(id) + " on route " + route)
	}
	return routeRequest(cur, govop.OpRevokeRecap, "revoke recap", "revoke recapitalization "+itoa(id)+" on route "+route,
		govop.New(govop.Route, route, govop.ID, itoa(id)), false)
}

// NewReduceRequest cuts an open or withheld claim, or an unpaid owed sweep
// entry, by amount against an incident after 7 days (a published liability
// reduction; refunds are never reduced).
func NewReduceRequest(cur realm, route, key, amount, incident string) Request {
	route = mustRoute(route)
	mustIncident(incident)
	if _, _, ok := govop.ParsePacketKey(key); !ok {
		panic("ibcgov: a reduction names a packet key and a positive amount")
	}
	mustAmount("a reduction's amount", amount, false)
	return routeRequest(cur, govop.OpReduce, "reduce", "reduce the liability of "+key+" on route "+route+" by "+amount+" (incident "+incident+")",
		govop.New(govop.Route, route, govop.Key, key, govop.Amount, amount, govop.Incident, incident), true)
}

// NewAcceptDeficitRequest records an accepted deficit after 7 days: the route
// reopens with amount of its losses unrecovered, as the trust statement says.
func NewAcceptDeficitRequest(cur realm, route, denom, amount, incident string) Request {
	route = mustRoute(route)
	mustIncident(incident)
	if !isDenom(denom) {
		panic("ibcgov: an accepted deficit names a denom and a positive amount")
	}
	mustAmount("an accepted deficit's amount", amount, false)
	return routeRequest(cur, govop.OpAccept, "accept deficit", "accept a deficit of "+amount+" "+denom+" on route "+route+" (incident "+incident+")",
		govop.New(govop.Route, route, govop.Denom, denom, govop.Amount, amount, govop.Incident, incident), true)
}

// NewSettleRequest applies a reconciliation's outcomes to the sends of
// client, a client a replacement retired from route, after 7 days (ADR pr6375
// §7.12, the gno analogue of Ethereum's kind 12): items is a comma-separated
// list of "sequence:action:amount", action 1 a genuine refund: pay its whole
// remainder (amount equals what the send carried minus what was refunded: a
// refund is never cut short; 0 for one paid in full, which only settles the
// record), 2 reject a queued refund none of which was paid (amount 0), 3
// settled as delivered, no refund paid (amount 0), 4 a forged refund: the
// unpaid remainder rejected and what was paid (amount, equal to it) recorded
// as a loss, 5 a forged receive (sequence an inbound sequence of the retired
// client; amount, what its receive paid out, recorded as a loss once); at
// most 64 items. Actions 1 to 4 must match the outcome proven through the
// replacement client (transfer.ProveOutcome). Each send is settled exactly once; a queued refund leaves the queue
// under any action.
func NewSettleRequest(cur realm, route, client, items, incident string) Request {
	route = mustRoute(route)
	mustIncident(incident)
	list := splitList(items)
	if len(list) == 0 || len(list) > govop.MaxKeys {
		panic("ibcgov: name 1 to " + strconv.Itoa(govop.MaxKeys) + " settlement items")
	}
	// A sequence is named once per direction: action 5 names an inbound
	// sequence, the others an outbound one, separate spaces.
	seen := map[string]bool{}
	for _, it := range list {
		parts := strings.Split(it, ":")
		if len(parts) != 3 {
			panic("ibcgov: a settlement item is sequence:action:amount, not " + it)
		}
		seq, err1 := strconv.ParseUint(parts[0], 10, 64)
		action, err2 := strconv.ParseUint(parts[1], 10, 8)
		amount := parts[2]
		if err1 != nil || err2 != nil || !govop.IsAmount(amount) || strconv.FormatUint(seq, 10) != parts[0] || strconv.FormatUint(action, 10) != parts[1] ||
			seq == 0 || seen[settleItemKey(seq, action)] || action < 1 || action > 5 {
			panic("ibcgov: not a settlement item, or a sequence named twice in its direction: " + it)
		}
		if ((action == 4 || action == 5) && amount == "0") || ((action == 2 || action == 3) && amount != "0") {
			panic("ibcgov: a forged refund or receive names a positive amount, a rejection or a delivery none: " + it)
		}
		seen[settleItemKey(seq, action)] = true
	}
	joined := strings.Join(list, ",")
	text := "settle sends of " + client + " on route " + route + " (incident " + incident + "): " + joined
	return routeRequest(cur, govop.OpSettle, "settle", text,
		govop.New(govop.Route, route, govop.Client, client, govop.Items, joined, govop.Incident, incident), true)
}

// settleItemKey is a settlement item's packet identity: its sequence in its
// direction (action 5 an inbound sequence, actions 1 to 4 an outbound one).
func settleItemKey(seq, action uint64) string {
	if action == 5 {
		return "in|" + strconv.FormatUint(seq, 10)
	}
	return "out|" + strconv.FormatUint(seq, 10)
}

// NewReplaceRouteRequest replaces route's Ethereum client by newClientID after
// 7 days (ADR pr6375 §7.12, R18, the gno.land side): the transfer app re-points
// the route to the new client in constant work (escrow, vouchers and controls
// stay keyed by the route key; denoms on the wire carry the new client id),
// the core retires the old client, for transfers only while the governance
// epoch runs over it or may still move through it (an expected transition,
// see OnRecvPacket): it is retired for good once IBCAdmin's epoch notices
// have moved the epoch past it. newClientID is an Active
// Ethereum client with its counterparty (the new router client) registered,
// authenticating the route's identity (the same chain, router and commitments
// slot: RouteIdentity), checked again when the decision executes.
// The route closes with the replacement: the reconciliation's settlements
// (NewSettleRequest) and restoring decisions follow, then
// NewReopenRouteRequest reopens it. suspectFrom is the gno.land height from
// which acknowledgements and timeouts processed through the old client are
// suspect (ADR pr6375 §7.12): every send of it processed at or after that
// height must be settled before the reopening. As on Ethereum, it replaces
// the route's current client whether the route is open or closed: each
// replacement is an incident of its own, covering the client it retires,
// the earlier incidents' records and obligations untouched, a reopening
// under way aborted. Their proofs then go through the route's current
// client. The interval never starts before the previous replacement.
func NewReplaceRouteRequest(cur realm, route, newClientID string, suspectFrom int64) Request {
	route = mustRoute(route)
	if suspectFrom < 0 || suspectFrom > chainHeight() {
		panic("ibcgov: the suspect interval starts at a past gno.land height (0 for every record)")
	}
	if refusal := checkRouteClient(newClientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	if refusal := checkIdentity(route, newClientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	if refusal := checkBoundForReplace(enrolledGov(route)); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	if refusal := checkClaim(newClientID, route); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	old := view().Client(route)
	text := "replace the client of route " + route + ": " + old + " by " + newClientID + ", suspect from gno.land height " + itoa(suspectFrom)
	rp := &routeParams{op: govop.OpReplace, replace: old}
	text = rp.stampUnit(govop.New(govop.Route, route, govop.Client, newClientID, govop.Height, itoa(suspectFrom)), text)
	sc := routeScope(route, newClientID)
	return propose(cur, "replace route", text, func(cur realm, made, t int64) {
		decideRoute(cur, "replace route", text, rp, made, t, true, sc)
	})
}

// NewReopenRouteRequest reopens a route a replacement closed, after 7 days
// (ADR pr6375 §5.4, §7.12, the gno analogue of Ethereum's kind 13): transfer
// refuses it while any send record of a retired client of the route is
// still open (its commitment outstanding or its refund queued, not settled by
// NewSettleRequest), and records every loss not recapitalized or reduced as
// an accepted deficit.
func NewReopenRouteRequest(cur realm, route string) Request {
	route = mustRoute(route)
	return routeRequest(cur, govop.OpReopen, "reopen route", "reopen route "+route, govop.New(govop.Route, route), true)
}

// knownOps are the transfer-app operations this realm has a builder for,
// each with its own checks: the generic builder refuses them.
var knownOps = map[string]bool{
	govop.OpEnroll: true, govop.OpDenom: true, govop.OpCollector: true, govop.OpRefuse: true, govop.OpUnrefuse: true,
	govop.OpVoid: true, govop.OpRestore: true, govop.OpCredit: true, govop.OpSweep: true, govop.OpLoss: true,
	govop.OpRecapitalize: true, govop.OpRevokeRecap: true, govop.OpReduce: true, govop.OpAccept: true,
	govop.OpSettle: true, govop.OpReplace: true, govop.OpReopen: true,
}

// NewTransferOpRequest decides a transfer-app operation this realm has no
// builder for, after 7 days (ADR pr6375 §5.5, "One generic operation on each
// side"): a later implementation's operation, such as a change of a denom's
// precision. op is its name (1 to 32 of a-z, 0-9, ' ', '-' and '_', none of the
// operations with a builder of their own); fields its parameters, one
// "name=value" per line (names unique, of a-z, A-Z and 0-9; "route" and
// "unit" are this builder's). route, when not "", is the route it concerns:
// a route key or one of its clients, recorded as the "route" field, and the
// decision is route-scoped; "" makes it global. The installed implementation
// validates it when it is built (a refusal panics) and recorded (a refusal
// spends it), gives the unit stamp of its amounts, and applies it with
// GovApply, refusing an operation it does not know. Any guardian flag that
// should defer it is the implementation's to read (Flagged). It always waits
// 7 days.
func NewTransferOpRequest(cur realm, route, op, fields string) Request {
	if !isOpName(op) {
		panic("ibcgov: an operation name is 1 to 32 of a-z, 0-9, ' ', '-' and '_', not " + strconv.Quote(op))
	}
	if knownOps[op] {
		panic("ibcgov: operation " + strconv.Quote(op) + " has a builder of its own")
	}
	var p govop.Params
	if route != "" {
		route = mustRoute(route)
		p = p.With(govop.Route, route)
	}
	var names []string
	for _, line := range strings.Split(fields, "\n") {
		if line == "" {
			continue
		}
		name, value, ok := strings.Cut(line, "=")
		if !ok || !isFieldName(name) || name == govop.Route || name == govop.Unit {
			panic("ibcgov: a field is name=value, its name of a-z, A-Z and 0-9 and neither route nor unit: " + strconv.Quote(line))
		}
		if _, dup := p.Get(name); dup {
			panic("ibcgov: field " + name + " named twice")
		}
		p = p.With(name, value)
		// A value is free-form: shown inert in the proposal and the
		// decision's text, recorded as given.
		names = append(names, name+"="+jsonmd.Text(value))
	}
	text := "transfer operation " + strconv.Quote(op)
	if route != "" {
		text += " on route " + route
	}
	text += ": " + strings.Join(names, "; ")
	rp := &routeParams{op: op, generic: true}
	text = rp.stampUnit(p, text)
	sc := globalScope()
	if route != "" {
		sc = routeScope(route)
	}
	return propose(cur, "transfer op", text, func(cur realm, made, t int64) {
		decideRoute(cur, "transfer op", text, rp, made, t, true, sc)
	})
}

func isOpName(s string) bool {
	if s == "" || len(s) > 32 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if c := s[i]; !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != ' ' && c != '-' && c != '_' {
			return false
		}
	}
	return true
}

func isFieldName(s string) bool {
	if s == "" || len(s) > 32 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if c := s[i]; !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') && !(c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

// bindParams opens a route's governance epoch 1 over its client.
type bindParams struct{ route, client string }

func (p *bindParams) apply(cur realm, t int64) (string, string) {
	g := enrolledGov(p.route)
	if g == nil {
		return "", "no route " + p.route
	}
	if g.epoch != 0 {
		return "", "route " + p.route + "'s governance channel is bound already"
	}
	if refusal := checkBindClient(g, p.client); refusal != "" {
		return "", refusal
	}
	bindChannel(g, p.client)
	return "route " + p.route + "'s governance epoch 1 over " + p.client, ""
}

// checkBindClient is why client cannot carry route g's governance channel,
// "" if it can: an Active router client (an Ethereum or Arc client) with
// its counterparty registered, the route's original and current client. The
// channel always rides its
// route, so a replacement of the route, the way out of a client that
// freezes or expires, moves the channel's epoch with it.
func checkBindClient(g *routeGov, client string) string {
	switch {
	case !core.IsRouterClient(client):
		return client + " is not an Ethereum or Arc client"
	case core.IsClientRetiredFor(client, GovPort):
		return client + " is retired"
	case core.ClientStatus(client) != "Active":
		return client + " is not Active"
	case core.CounterpartyClientID(client) == "":
		return client + " has no counterparty registered"
	}
	rd := transfer.Routes()
	if rd == nil {
		return client + " is no route's client: no transfer controls"
	}
	// The route's original client, the pair the counterparty's epoch 1
	// uses: no replacement precedes the binding (checkBoundForReplace).
	if client != g.key || rd.RouteOf(client) != g.key || rd.Client(g.key) != client {
		return client + " is not the original client of route " + g.key
	}
	return ""
}

// NewBindGovernanceRequest binds route's governance channel to its
// router client clientID after 7 days (enrolling a route loosens): it opens
// the route's epoch 1, whose decisions go to the route's IBCAdmin over
// clientID. clientID must be the route's original and current client, and
// Active, when it is made and again when it executes. Once per route: later
// epochs open with a replacement of that route. Each route binds its own
// channel, independently of the others (ADR 0007 §4).
func NewBindGovernanceRequest(cur realm, route, clientID string) Request {
	g := mustEnrolledGov(route)
	if g.epoch != 0 {
		panic("ibcgov: route " + g.key + "'s governance channel is bound already")
	}
	if refusal := checkBindClient(g, clientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	text := "bind route " + g.key + "'s governance channel to " + clientID + " (epoch 1)"
	p := &bindParams{route: g.key, client: clientID}
	sc := routeScope(g.key)
	return propose(cur, "bind governance", text, func(cur realm, made, t int64) {
		decide(cur, "bind governance", text, p, made, t, true, sc)
	})
}
