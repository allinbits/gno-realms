package transfer

import (
	"chain"
	"strconv"
	"strings"
	"testing"

	"gno.land/p/aib/authority/v0"
	"gno.land/p/aib/ibc/ics20/v0"
	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/bptree/v0"
	"gno.land/p/nt/grc20/v0"
	"gno.land/p/nt/uassert/v0"
)

const (
	upgradeTestImplPath  = implPathPrefix + "vtest"
	upgradeTestImplPath2 = implPathPrefix + "vtest2"
	upgradeTestImplPath3 = implPathPrefix + "vtest3"
)

// upgradeTestLogic is a stand-in implementation declared in this package to
// exercise the lifecycle plumbing; see r/aib/ibc/core/proxy_test.gno.
type upgradeTestLogic struct {
	store       Store
	version     string
	installs    int
	prevPath    string
	prevVersion string
	sendCalls   int
}

func newUpgradeTestLogic(s Store) Logic  { return &upgradeTestLogic{store: s, version: "vtest"} }
func newUpgradeTestLogic2(s Store) Logic { return &upgradeTestLogic{store: s, version: "vtest2"} }

func (l *upgradeTestLogic) Version() string { return l.version }

func (l *upgradeTestLogic) OnInstall(_ int, rlm realm, prevPath, prevVersion string) {
	l.installs++
	l.prevPath, l.prevVersion = prevPath, prevVersion
}

func (l *upgradeTestLogic) Render(path string) string {
	return "rendered by " + l.version + ": " + path
}

func (l *upgradeTestLogic) Transfer(_ int, rlm realm, sent []chain.Coin, clientID, receiver, denom, amount string, timeoutTimestamp uint64, memo string) (types.MsgSendPacket, uint64) {
	panic("upgradeTestLogic.Transfer: not implemented")
}

func (l *upgradeTestLogic) OnSendPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) error {
	l.sendCalls++
	return nil
}

func (l *upgradeTestLogic) OnRecvPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) types.RecvPacketResult {
	panic("upgradeTestLogic.OnRecvPacket: not implemented")
}

func (l *upgradeTestLogic) OnTimeoutPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) error {
	panic("upgradeTestLogic.OnTimeoutPacket: not implemented")
}

func (l *upgradeTestLogic) OnAcknowledgementPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, acknowledgement []byte, payload types.Payload) error {
	panic("upgradeTestLogic.OnAcknowledgementPacket: not implemented")
}

// resetUpgradeState restores an empty store, no implementation and the
// authority of init, as at genesis.
func resetUpgradeState() {
	denoms = bptree.NewBPTree32()
	totalEscrow = bptree.NewBPTree32()
	escrowByDenom = bptree.NewBPTree32()
	escrowTotals = bptree.NewBPTree32()
	voucherTokens = bptree.NewBPTree32()
	clearPendingSends()
	impl = nil
	implPath = ""
	implVersion = ""
	implCtors = bptree.NewBPTree32()
	implManifests = bptree.NewBPTree32()
	implAddrs = bptree.NewBPTree32()
	auth = authority.NewWithMembers(chain.PackageAddress(authority.GovDAOPath), chain.PackageAddress(IBCGovPath))
	blocked = bptree.NewBPTree32()
	ext = bptree.NewBPTree32()
}

// registerAs registers ctor as if from the implementation realm at path; its
// manifest declares what a build reports (test logic only).
func registerAs(cur realm, path string, ctor func(Store) Logic) {
	l := ctor(store)
	_, keeps := l.(ControlsLogic)
	testing.SetRealm(testing.NewCodeRealm(path))
	RegisterImpl(cross(cur), ctor, l.Version(), nil, keeps)
}

func TestRegisterImplRejectsForeignRealm(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	uassert.AbortsContains(t, cur, "is not under "+implPathPrefix, func() {
		registerAs(cur, "gno.land/r/evil/dao", newUpgradeTestLogic)
	})
	uassert.Equal(t, "", ImplPath())
}

func TestRegisterImplBootstrapsFirstOnly(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	registerAs(cur, upgradeTestImplPath, newUpgradeTestLogic)
	uassert.Equal(t, upgradeTestImplPath, ImplPath())
	uassert.Equal(t, "vtest", ImplVersion())
	registerAs(cur, upgradeTestImplPath2, newUpgradeTestLogic2)
	uassert.Equal(t, upgradeTestImplPath, ImplPath())
	uassert.Equal(t, 2, len(RegisteredImplPaths()))
}

func TestUpdateImplRequiresAuthority(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	registerAs(cur, upgradeTestImplPath, newUpgradeTestLogic)
	registerAs(cur, upgradeTestImplPath2, newUpgradeTestLogic2)
	uassert.AbortsContains(t, cur, "update_impl: only "+IBCGovPath+" decides this", func() {
		UpdateImpl(cross(cur), upgradeTestImplPath2)
	})
	testing.SetRealm(testing.NewCodeRealm(IBCGovPath))
	uassert.AbortsContains(t, cur, "no implementation registered at", func() {
		UpdateImpl(cross(cur), implPathPrefix+"nowhere")
	})
	uassert.Equal(t, upgradeTestImplPath, ImplPath())
}

// TestUpdateImplSwapsDispatchAndSharesStore: the newly activated
// implementation is handed the same proxy-owned store, and rollback is a plain
// UpdateImpl.
func TestUpdateImplSwapsDispatchAndSharesStore(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	registerAs(cur, upgradeTestImplPath, newUpgradeTestLogic)
	d := ics20.NewDenom("uatom", ics20.NewHop(PortID, "07-tendermint-1"))
	setDenom(d)

	registerAs(cur, upgradeTestImplPath2, newUpgradeTestLogic2)
	testing.SetRealm(testing.NewCodeRealm(IBCGovPath))
	UpdateImpl(cross(cur), upgradeTestImplPath2)
	uassert.Equal(t, "vtest2", ImplVersion())

	tl := impl.(*upgradeTestLogic)
	uassert.Equal(t, upgradeTestImplPath, tl.prevPath)
	uassert.True(t, tl.store.HasDenom(d.IBCDenom()))

	// The callbacks' forwarding through the core-caller gate is covered by
	// every packet filetest.

	testing.SetRealm(testing.NewCodeRealm(IBCGovPath))
	UpdateImpl(cross(cur), upgradeTestImplPath)
	uassert.Equal(t, upgradeTestImplPath, ImplPath())
	uassert.True(t, hasDenom(d.IBCDenom()))
}

func TestRenderDelegation(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	uassert.True(t, strings.HasPrefix(Render(""), "# IBC transfer"))
	registerAs(cur, upgradeTestImplPath, newUpgradeTestLogic)
	uassert.Equal(t, "rendered by vtest: ", Render(""))
	uassert.Equal(t, "rendered by vtest: vouchers?page=2", Render("vouchers?page=2"))
}

func TestReadOnlyViewsAndGates(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	d := ics20.NewDenom("uatom", ics20.NewHop(PortID, "07-tendermint-1"))
	store.SetDenom(0, cur, d)
	view := store.Denoms()
	uassert.Equal(t, 1, view.Size())
	uassert.Equal(t, d.IBCDenom(), view.Get(d.IBCDenom()).(ics20.Denom).IBCDenom())
	uassert.PanicsContains(t, cur, "read-only tree", func() { view.Set("k", 1) })

	// The voucher view hands out tokens, never the voucher entry with its ledger.
	tok := store.GetOrCreateVoucher(0, cur, d, d.IBCDenom(), 0)
	uassert.Equal(t, tok.GetSymbol(), store.Vouchers().Get(d.IBCDenom()).(*grc20.Token).GetSymbol())
	uassert.Equal(t, 1, store.Vouchers().Size())

	// A stale realm value is refused by the gated services.
	stale := captureRealm(cross(cur))
	uassert.PanicsContains(t, cur, "access denied", func() { store.SetDenom(0, stale, d) })
	uassert.PanicsContains(t, cur, "access denied", func() { store.MintVoucher(0, stale, d.IBCDenom(), cur.Address(), 1) })
	uassert.PanicsContains(t, cur, "access denied", func() { EmitTransfer(0, stale, "", "", "", "", "") })
}

func captureRealm(cur realm) realm { return cur }

// Bridge membership is a keyed lookup of the registered implementations'
// addresses, superseded ones kept (design review r12 #1): with 200
// candidates registered, every one is found, and an unregistered address is
// not, without enumerating the registry.
func TestImplAddressIndex(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()
	for i := 0; i < 200; i++ {
		registerAs(cur, implPathPrefix+"v"+strconv.Itoa(1000+i), newUpgradeTestLogic)
	}
	for i := 0; i < 200; i++ {
		p := implPathPrefix + "v" + strconv.Itoa(1000+i)
		uassert.True(t, IsImplAddress(chain.PackageAddress(p)), p)
		uassert.True(t, IsRegisteredImpl(p), p)
	}
	uassert.False(t, IsImplAddress(chain.PackageAddress(implPathPrefix+"v9999")))
	uassert.False(t, IsRegisteredImpl(implPathPrefix+"v9999"))
	uassert.Equal(t, 200, len(RegisteredImplPaths()))
}

// A voucher's grc20 name is its base denom as a display field within grc20's
// bounds: a base denom longer than grc20.MaxNameLen is cut on a character
// boundary and marked "...", a control character is shown as "?", so no
// counterparty denom makes its first receive panic (Codex review of #85).
// The full base denom stays in the denom record and the renders.
func TestVoucherNameBounded(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	name := func(base string) string {
		d := ics20.NewDenom(base, ics20.NewHop(PortID, "07-tendermint-1"))
		return store.GetOrCreateVoucher(0, cur, d, d.IBCDenom(), 0).GetName()
	}
	fits := strings.Repeat("a", grc20.MaxNameLen)
	uassert.Equal(t, fits, name(fits))
	uassert.Equal(t, strings.Repeat("b", grc20.MaxNameLen-3)+"...", name(strings.Repeat("b", grc20.MaxNameLen+1)))
	// 60 bytes then three 2-byte runes: the cut never splits one.
	uassert.Equal(t, strings.Repeat("c", 60)+"...", name(strings.Repeat("c", 60)+"ééé"))
	uassert.Equal(t, "u?atom?", name("u\x01atom\x7f"))
}

// A voucher keeps the decimals it was created with (ADR pr6375 §5.5): asking
// for it again with the same decimals returns it, with others panics and
// leaves it unchanged.
func TestVoucherDecimalsFixed(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	weth := ics20.NewDenom("0xweth", ics20.NewHop(PortID, "ethereum-1"))
	d := weth.IBCDenom()
	tok := store.GetOrCreateVoucher(0, cur, weth, d, 6)
	uassert.Equal(t, 6, tok.GetDecimals())
	uassert.Equal(t, tok.GetSymbol(), store.GetOrCreateVoucher(0, cur, weth, d, 6).GetSymbol())
	uassert.PanicsContains(t, cur, "has 6 decimals, not 7", func() { store.GetOrCreateVoucher(0, cur, weth, d, 7) })
	uassert.Equal(t, 6, store.VoucherToken(d).GetDecimals())
	other := ics20.NewDenom("0xother", ics20.NewHop(PortID, "ethereum-1"))
	uassert.PanicsContains(t, cur, "negative decimals", func() { store.GetOrCreateVoucher(0, cur, other, other.IBCDenom(), -1) })
}

// A denom can have a second voucher in another unit (ADR pr6375 §5.5): its
// key is the IBC denom, "-" and a suffix; its decimals are its own, checked
// per voucher, and every voucher entry point names it by its key.
func TestSecondVoucherOfADenom(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	weth := ics20.NewDenom("0xweth", ics20.NewHop(PortID, "ethereum-1"))
	d := weth.IBCDenom()
	first := store.GetOrCreateVoucher(0, cur, weth, d, 6)
	key := VoucherKeyOf(d, "18dp")
	uassert.Equal(t, d+"-18dp", key)
	second := store.GetOrCreateVoucher(0, cur, weth, key, 18)
	uassert.Equal(t, 6, first.GetDecimals())
	uassert.Equal(t, 18, second.GetDecimals())
	uassert.NotEqual(t, first.GetSymbol(), second.GetSymbol())
	uassert.Equal(t, d, VoucherDenom(d))
	uassert.Equal(t, d, VoucherDenom(key))
	uassert.Equal(t, "", VoucherDenom(d+"-none"))
	uassert.PanicsContains(t, cur, "has 18 decimals, not 6", func() { store.GetOrCreateVoucher(0, cur, weth, key, 6) })

	// Minting and balances go by the key: the two vouchers are two tokens.
	holder := chain.PackageAddress("gno.land/r/test/holder")
	uassert.NoError(t, store.MintVoucher(0, cur, key, holder, 5))
	uassert.Equal(t, "5", VoucherBalanceOf(key, holder))
	uassert.Equal(t, "0", VoucherBalanceOf(d, holder))

	// A key names a voucher of its own denom only, in the slug's alphabet.
	other := ics20.NewDenom("0xother", ics20.NewHop(PortID, "ethereum-1"))
	uassert.PanicsContains(t, cur, "is not", func() { store.GetOrCreateVoucher(0, cur, other, key, 6) })
	for _, bad := range []string{d + "-", d + "-UP", d + "-a.b", d + "-a/b", d + "-" + strings.Repeat("a", 17), "ibc/X", d + "x"} {
		uassert.PanicsContains(t, cur, "is not", func() { store.GetOrCreateVoucher(0, cur, weth, bad, 6) })
	}
	uassert.Equal(t, d+"-"+strings.Repeat("a", 16), VoucherKeyOf(d, strings.Repeat("a", 16)))
	uassert.Equal(t, "", VoucherKeyOf(d, "UP"))
}

// layoutTestLogic stands for a later controls implementation that keeps its
// state under another layout: no "controls" extension at all.
type layoutTestLogic struct {
	*upgradeTestLogic
}

func newLayoutTestLogic(s Store) Logic {
	return &layoutTestLogic{&upgradeTestLogic{store: s, version: "vtest"}}
}

func (l *layoutTestLogic) Claim(_ int, rlm realm, clientID, denom string, n int) int        { return 0 }
func (l *layoutTestLogic) ClaimRefunds(_ int, rlm realm, clientID, denom string, n int) int { return 0 }
func (l *layoutTestLogic) ProveOutcome(_ int, rlm realm, packet types.Packet, proofHeight types.Height, receiptProof, ackProof []byte) {
}
func (l *layoutTestLogic) ContinueReopen(_ int, rlm realm, route string) bool            { return true }
func (l *layoutTestLogic) PrepareReplacement(_ int, rlm realm, route string, n int) bool { return true }
func (l *layoutTestLogic) Recapitalize(_ int, rlm realm, sent []chain.Coin, route string, id int64) {
}
func (l *layoutTestLogic) GovApply(_ int, rlm realm, op string, params []byte) string { return "" }
func (l *layoutTestLogic) GovCheck(op string, params []byte) (string, bool, string) {
	return "", false, ""
}
func (l *layoutTestLogic) Routes() RouteView { return layoutRoutes{} }

// layoutRoutes is one route, "route-1", now over "client-2", which replaced
// "client-1".
type layoutRoutes struct{}

func (layoutRoutes) RouteOf(c string) string {
	if c == "client-2" {
		return "route-1"
	}
	return ""
}

func (layoutRoutes) RetiredRouteOf(c string) string {
	if c == "client-1" {
		return "route-1"
	}
	return ""
}

func (layoutRoutes) Client(route string) string {
	if route == "route-1" {
		return "client-2"
	}
	return ""
}
func (layoutRoutes) Replaced(route string) []string             { return []string{"client-1"} }
func (layoutRoutes) HasRoutes() bool                            { return true }
func (layoutRoutes) TokenShift(route, token string) (int, bool) { return 0, false }

func (layoutRoutes) IsFeeCollector(a address) bool {
	return a == chain.PackageAddress(upgradeTestImplPath3)
}

// The governance realm's route topology is the installed implementation's
// answer, whatever its layout: the proxy does not read an extension of its
// own (ADR pr6375 §5.5), and the continuity check reads the same answer.
func TestRoutesAskTheImplementation(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	uassert.True(t, Routes() == nil, "no implementation, no routes")
	registerAs(cur, upgradeTestImplPath, newUpgradeTestLogic)
	uassert.True(t, Routes() == nil, "an implementation without the controls has no routes")

	registerAs(cur, upgradeTestImplPath2, newLayoutTestLogic)
	testing.SetRealm(testing.NewCodeRealm(IBCGovPath))
	UpdateImpl(cross(cur), upgradeTestImplPath2)
	uassert.True(t, ExtView("controls") == nil, "the stand-in keeps no controls extension")
	rv := Routes()
	uassert.True(t, rv != nil)
	uassert.Equal(t, "route-1", rv.RouteOf("client-2"))
	uassert.Equal(t, "route-1", rv.RetiredRouteOf("client-1"))
	uassert.Equal(t, "client-2", rv.Client("route-1"))
	// Its routes hold the controls in place: a version without them is
	// refused.
	uassert.True(t, strings.Contains(controlsContinuity(false), "cannot replace them once a route has them"))
	// Its fee collectors too: the address of one is never registered as an
	// implementation, by this proxy or the core's (which asks this app).
	collector := chain.PackageAddress(upgradeTestImplPath3)
	uassert.True(t, isFeeCollector(collector))
	uassert.True(t, (&App{}).IsFeeCollector(collector))
	uassert.False(t, isFeeCollector(chain.PackageAddress(upgradeTestImplPath)))
	uassert.AbortsContains(t, cur, "is a route's fee collector", func() {
		registerAs(cur, upgradeTestImplPath3, newUpgradeTestLogic)
	})
	testing.SetRealm(testing.NewCodeRealm(implPathPrefix + "vtest4"))
	uassert.AbortsContains(t, cur, "wrapped "+upgradeTestImplPath3+" is a route's fee collector", func() {
		RegisterImpl(cross(cur), newUpgradeTestLogic, "vtest", nil, false, upgradeTestImplPath3)
	})
}

// holderTestLogic stands for a later implementation with a holder
// operation.
type holderTestLogic struct {
	*upgradeTestLogic
	holder address
}

func newHolderTestLogic(s Store) Logic {
	return &holderTestLogic{upgradeTestLogic: &upgradeTestLogic{store: s, version: "vtest2"}}
}

func (l *holderTestLogic) HolderOp(_ int, rlm realm, holder address, op, params string) string {
	if op != "convert" {
		panic("unknown holder operation " + op)
	}
	l.holder = holder
	return "converted " + params
}

// The proxy's holder entry point (ADR pr6375 §5.5) runs the active
// implementation's operation with the caller as the holder; an
// implementation without holder operations refuses every one, and the proxy
// refuses a blocked holder.
func TestHolderOp(cur realm, t *testing.T) {
	resetUpgradeState()
	defer resetUpgradeState()

	user := chain.PackageAddress("gno.land/r/test/holder")
	registerAs(cur, upgradeTestImplPath, newUpgradeTestLogic)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/test/holder"))
	uassert.AbortsContains(t, cur, `runs no holder operation "convert"`, func() { HolderOp(cross(cur), "convert", "x") })

	registerAs(cur, upgradeTestImplPath2, newHolderTestLogic)
	testing.SetRealm(testing.NewCodeRealm(IBCGovPath))
	UpdateImpl(cross(cur), upgradeTestImplPath2)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/test/holder"))
	uassert.Equal(t, "converted 5", HolderOp(cross(cur), "convert", "5"))
	uassert.Equal(t, user, impl.(*holderTestLogic).holder)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/test/holder"))
	uassert.AbortsContains(t, cur, "unknown holder operation other", func() { HolderOp(cross(cur), "other", "") })

	blocked.Set(string(user), true)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/test/holder"))
	uassert.AbortsContains(t, cur, "is blocked", func() { HolderOp(cross(cur), "convert", "5") })
}
