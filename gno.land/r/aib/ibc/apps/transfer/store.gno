package transfer

import (
	"chain"
	"chain/banker"
	"strconv"
	"strings"

	"gno.land/p/aib/ibc/ics20/v0"
	"gno.land/p/nt/bptree/v0"
	"gno.land/p/nt/grc20/v0"
	"gno.land/p/nt/seqid/v0"
	"gno.land/p/nt/ufmt/v0"
	"gno.land/r/nt/grc20reg/v0"
)

// The state of the transfer app lives in this realm forever (see ADR 0002):
// the escrow accounting, the known denominations, the voucher tokens with
// their mint/burn ledgers, and the sends Transfer authorizes for
// OnSendPacket. The implementation realm reads and writes it through the
// Store interface. Every mutator and every value move takes the proxy's own
// live realm value and asserts it (assertProxyRealm): the implementation is
// always invoked non-crossing by this realm, so the value it forwards is this
// realm's cur, and nobody else can present one. The value moves stay here
// because this realm is the home of the voucher tokens and the holder of the
// escrow, and because each of them keeps the escrow accounting in step with
// the balances.

// Store is the proxy-owned state and the value-moving services, as seen by an
// implementation.
type Store interface {
	// Denominations known to this chain (minted vouchers), keyed by IBC denom.
	HasDenom(ibcDenom string) bool
	Denom(ibcDenom string) (ics20.Denom, bool)
	SetDenom(_ int, rlm realm, d ics20.Denom)
	// Denoms is a read-only view; values are ics20.Denom.
	Denoms() bptree.ITree

	// Escrow accounting per (client, denom). AddEscrow records coins that
	// already landed at this realm (a native transfer); the GRC20 and
	// release paths below keep the accounting in step with the moves.
	AddEscrow(_ int, rlm realm, clientID string, c chain.Coin)
	CheckEscrow(clientID string, c chain.Coin) error
	// IterateEscrow walks the accounting, clients in key order and their
	// denoms in key order, until fn returns true.
	IterateEscrow(fn func(clientID string, c chain.Coin) bool)
	// Escrowed is the amount of denom accounted to clientID (a client id, or
	// the route key of a controlled route), 0 if none.
	Escrowed(clientID, denom string) int64
	// EscrowTotals is a read-only view of the amount escrowed per denom
	// across all clients (denom:chain.Coin), and EscrowClients one of the
	// amount escrowed per client for denom (clientID:chain.Coin). Unlike
	// IterateEscrow they can be paged, so listings stay bounded however many
	// clients escrow.
	EscrowTotals() bptree.ITree
	EscrowClients(denom string) bptree.ITree

	// EscrowGRC20 moves c from `from` to this realm (TransferFrom, so the
	// owner must have approved this realm) and records it under clientID.
	EscrowGRC20(_ int, rlm realm, clientID, denomKey string, from address, c chain.Coin) error
	// TransferGRC20From moves amount of the GRC20 denomKey from `from` to `to`
	// directly (TransferFrom, so the owner must have approved this realm),
	// with no escrow accounting: a payment that never rests here, such as a
	// route fee paid by the sender to the collector. from and to must
	// differ (the token refuses a transfer to oneself).
	TransferGRC20From(_ int, rlm realm, denomKey string, from, to address, amount int64) error
	// UnescrowGRC20 and UnescrowNative release c to receiver out of what
	// clientID escrowed: check, move, then debit.
	UnescrowGRC20(_ int, rlm realm, clientID, receiver string, c chain.Coin) error
	UnescrowNative(_ int, rlm realm, clientID, receiver string, c chain.Coin) error

	// Vouchers: the tokens and their ledgers never leave this realm.
	VoucherToken(ibcDenom string) *grc20.Token
	// Vouchers is a read-only view; values are *grc20.Token.
	Vouchers() bptree.ITree
	// GetOrCreateVoucher is the voucher of denom named key, created with
	// decimals if it did not exist (ADR pr6375 §5.5). A voucher is named by
	// its key, apart from its denom, so a denom can have a second voucher in
	// another unit: the first voucher of a denom is keyed by the denom's IBC
	// denom, a later one by the IBC denom, "-" and a suffix (VoucherKeyOf).
	// Every voucher entry point names the voucher by its key. An existing
	// voucher keeps the denom and the decimals it was created with: passing
	// others panics, an implementation's mistake caught here (a grc20
	// token's decimals never change).
	GetOrCreateVoucher(_ int, rlm realm, denom ics20.Denom, key string, decimals int) *grc20.Token
	MintVoucher(_ int, rlm realm, ibcDenom string, to address, amount int64) error
	BurnVoucher(_ int, rlm realm, ibcDenom string, from address, amount int64) error

	// The sends Transfer authorizes for OnSendPacket. Transfer clears them on
	// every exit path (see transfer.gno); the Consume* readers clear their
	// slot as well.
	SetPendingNativeEscrow(_ int, rlm realm, c chain.Coin)
	PendingNativeEscrow() (chain.Coin, bool)
	SetPendingVoucherSend(_ int, rlm realm, sender, sourceClient, denom string, amount int64)
	ConsumePendingVoucherSend(_ int, rlm realm) (PendingSend, bool)
	SetPendingGRC20Send(_ int, rlm realm, sender, sourceClient, denom string, amount int64)
	ConsumePendingGRC20Send(_ int, rlm realm) (PendingSend, bool)

	// Extension state: values an implementation keeps in this realm under a
	// key, beside the frozen state above (the Ethereum route controls of
	// ADR pr6375 §7). InitExt stores ctor() under key once, calling ctor here
	// so the value is allocated in this realm: ctor must be a /p/-declared
	// top-level function (as for core.Store.AddClient). Ext returns the
	// stored value, mutable, to the implementation only. ExtView returns its
	// read-only view (the value's ReadOnly() result), which anyone may read.
	InitExt(_ int, rlm realm, key string, ctor func() any)
	Ext(_ int, rlm realm, key string) any
	ExtView(key string) any
}

// ReadOnlyer is implemented by extension values: ReadOnly returns a view
// that exposes no mutator, which ExtView hands to anyone.
type ReadOnlyer interface {
	ReadOnly() any
}

// PendingSend records the token send that Transfer authorized for
// OnSendPacket: the EOA that signed, the client, the denom path and the
// amount the packet must carry.
type PendingSend struct {
	Sender       string
	SourceClient string
	Denom        string
	Amount       int64
}

var (
	denoms      *bptree.BPTree // ibcDenom:ics20.Denom
	totalEscrow *bptree.BPTree // clientID:*bptree.BPTree(denom:chain.Coin)
	// escrowByDenom and escrowTotals index totalEscrow by denom (see
	// indexEscrow), for the paged listings of EscrowTotals and EscrowClients.
	escrowByDenom *bptree.BPTree // denom:*bptree.BPTree(clientID:chain.Coin)
	escrowTotals  *bptree.BPTree // denom:chain.Coin
	voucherTokens *bptree.BPTree // ibcDenom:*voucher

	// nextVoucherID allocates a unique grc20 token id for each voucher, and
	// with it the voucher's symbol (see VoucherSymbol).
	nextVoucherID seqid.ID

	// Gno persists package-level vars to the realm store at end of tx. These
	// pending values are cleared before Transfer returns (its defer) so a
	// leftover never bleeds into a later tx.
	//
	// pendingNativeEscrow is set by the native branch of Transfer and read by
	// OnSendPacket. It bridges the user-call boundary check, which is only
	// possible in Transfer where PreviousRealm() is the EOA, to the escrow
	// accounting done in OnSendPacket.
	pendingNativeEscrow *chain.Coin
	// ext holds the implementations' extension state (see Store.InitExt).
	ext = bptree.NewBPTree32() // key -> value

	// pendingVoucherSend and pendingGRC20Send are set by the voucher and
	// GRC20 branches of Transfer after the direct user-call guard passes.
	// OnSendPacket consumes them before burning or escrowing user-owned
	// tokens, preventing direct core.SendPacket bypasses and binding the
	// packet to the asset the user explicitly requested.
	pendingVoucherSend *PendingSend
	pendingGRC20Send   *PendingSend
)

// voucher holds a voucher token and its private ledger for mint/burn.
type voucher struct {
	token  *grc20.Token
	ledger *grc20.PrivateLedger
	symbol string // its grc20 symbol and registry key's symbol, allocated once
	denom  string // the IBC denom it is a voucher of
}

func init() {
	denoms = bptree.NewBPTree32()
	totalEscrow = bptree.NewBPTree32()
	escrowByDenom = bptree.NewBPTree32()
	escrowTotals = bptree.NewBPTree32()
	voucherTokens = bptree.NewBPTree32()
}

// transferStore implements Store over the package-level state.
type transferStore struct{}

var (
	_     Store = transferStore{}
	store Store = transferStore{}
)

func (transferStore) HasDenom(ibcDenom string) bool { return hasDenom(ibcDenom) }

func (transferStore) Denom(ibcDenom string) (ics20.Denom, bool) { return getDenom(ibcDenom) }

func (transferStore) SetDenom(_ int, rlm realm, d ics20.Denom) {
	assertProxyRealm(0, rlm)
	setDenom(d)
}

func (transferStore) Denoms() bptree.ITree { return readOnlyTree{t: denoms} }

func (transferStore) AddEscrow(_ int, rlm realm, clientID string, c chain.Coin) {
	assertProxyRealm(0, rlm)
	addEscrowForClient(clientID, c)
}

func (transferStore) CheckEscrow(clientID string, c chain.Coin) error {
	return checkEscrowForClient(clientID, c)
}

func (transferStore) IterateEscrow(fn func(clientID string, c chain.Coin) bool) {
	totalEscrow.IterateByOffset(0, totalEscrow.Size(), func(clientID string, v any) bool {
		t := v.(*bptree.BPTree)
		stop := false
		t.IterateByOffset(0, t.Size(), func(_ string, cv any) bool {
			stop = fn(clientID, cv.(chain.Coin))
			return stop
		})
		return stop
	})
}

func (transferStore) Escrowed(clientID, denom string) int64 {
	t := getEscrowForClient(clientID)
	if t == nil {
		return 0
	}
	x := t.Get(denom)
	if x == nil {
		return 0
	}
	return x.(chain.Coin).Amount
}

func (transferStore) InitExt(_ int, rlm realm, key string, ctor func() any) {
	assertProxyRealm(0, rlm)
	if ext.Has(key) {
		return
	}
	if ctor == nil {
		panic("InitExt: nil constructor")
	}
	v := ctor()
	if _, ok := v.(ReadOnlyer); !ok {
		panic("InitExt: the value has no read-only view")
	}
	ext.Set(key, v)
}

func (transferStore) Ext(_ int, rlm realm, key string) any {
	assertProxyRealm(0, rlm)
	return ext.Get(key)
}

func (transferStore) ExtView(key string) any {
	v := ext.Get(key)
	if v == nil {
		return nil
	}
	return v.(ReadOnlyer).ReadOnly()
}

func (transferStore) EscrowTotals() bptree.ITree { return readOnlyTree{t: escrowTotals} }

func (transferStore) EscrowClients(denom string) bptree.ITree {
	if v := escrowByDenom.Get(denom); v != nil {
		return readOnlyTree{t: v.(*bptree.BPTree)}
	}
	return readOnlyTree{t: bptree.NewBPTree32()}
}

func (transferStore) EscrowGRC20(_ int, rlm realm, clientID, denomKey string, from address, c chain.Coin) error {
	assertProxyRealm(0, rlm)
	token := grc20reg.Get(denomKey)
	if token == nil {
		return ufmt.Errorf("GRC20 token %s not found in grc20reg", denomKey)
	}
	teller := token.RealmTeller(0, rlm)
	if err := teller.TransferFrom(0, rlm, from, rlm.Address(), c.Amount); err != nil {
		return ufmt.Errorf("escrow GRC20 %s error: %v", denomKey, err)
	}
	addEscrowForClient(clientID, c)
	return nil
}

func (transferStore) TransferGRC20From(_ int, rlm realm, denomKey string, from, to address, amount int64) error {
	assertProxyRealm(0, rlm)
	token := grc20reg.Get(denomKey)
	if token == nil {
		return ufmt.Errorf("GRC20 token %s not found in grc20reg", denomKey)
	}
	if err := token.RealmTeller(0, rlm).TransferFrom(0, rlm, from, to, amount); err != nil {
		return ufmt.Errorf("transfer GRC20 %s error: %v", denomKey, err)
	}
	return nil
}

func (transferStore) UnescrowGRC20(_ int, rlm realm, clientID, receiver string, c chain.Coin) error {
	assertProxyRealm(0, rlm)
	return unescrowGRC20(0, rlm, clientID, receiver, c)
}

func (transferStore) UnescrowNative(_ int, rlm realm, clientID, receiver string, c chain.Coin) error {
	assertProxyRealm(0, rlm)
	return unescrowNative(0, rlm, clientID, receiver, c)
}

func (transferStore) VoucherToken(ibcDenom string) *grc20.Token {
	inst := getVoucher(ibcDenom)
	if inst == nil {
		return nil
	}
	return inst.token
}

func (transferStore) Vouchers() bptree.ITree {
	return readOnlyTree{t: voucherTokens, mapValue: func(v any) any { return v.(*voucher).token }}
}

func (transferStore) GetOrCreateVoucher(_ int, rlm realm, denom ics20.Denom, key string, decimals int) *grc20.Token {
	assertProxyRealm(0, rlm)
	return getOrCreateVoucher(0, rlm, denom, key, decimals).token
}

func (transferStore) MintVoucher(_ int, rlm realm, ibcDenom string, to address, amount int64) error {
	assertProxyRealm(0, rlm)
	inst := getVoucher(ibcDenom)
	if inst == nil {
		return ufmt.Errorf("voucher token not found for denom %s", ibcDenom)
	}
	return inst.ledger.Mint(to, amount)
}

func (transferStore) BurnVoucher(_ int, rlm realm, ibcDenom string, from address, amount int64) error {
	assertProxyRealm(0, rlm)
	inst := getVoucher(ibcDenom)
	if inst == nil {
		return ufmt.Errorf("voucher token not found for denom %s", ibcDenom)
	}
	return inst.ledger.Burn(from, amount)
}

func (transferStore) SetPendingNativeEscrow(_ int, rlm realm, c chain.Coin) {
	assertProxyRealm(0, rlm)
	pendingNativeEscrow = &c
}

func (transferStore) PendingNativeEscrow() (chain.Coin, bool) {
	if pendingNativeEscrow == nil {
		return chain.Coin{}, false
	}
	return *pendingNativeEscrow, true
}

func (transferStore) SetPendingVoucherSend(_ int, rlm realm, sender, sourceClient, denom string, amount int64) {
	assertProxyRealm(0, rlm)
	pendingVoucherSend = &PendingSend{Sender: sender, SourceClient: sourceClient, Denom: denom, Amount: amount}
}

func (transferStore) ConsumePendingVoucherSend(_ int, rlm realm) (PendingSend, bool) {
	assertProxyRealm(0, rlm)
	if pendingVoucherSend == nil {
		return PendingSend{}, false
	}
	ps := *pendingVoucherSend
	pendingVoucherSend = nil
	return ps, true
}

func (transferStore) SetPendingGRC20Send(_ int, rlm realm, sender, sourceClient, denom string, amount int64) {
	assertProxyRealm(0, rlm)
	pendingGRC20Send = &PendingSend{Sender: sender, SourceClient: sourceClient, Denom: denom, Amount: amount}
}

func (transferStore) ConsumePendingGRC20Send(_ int, rlm realm) (PendingSend, bool) {
	assertProxyRealm(0, rlm)
	if pendingGRC20Send == nil {
		return PendingSend{}, false
	}
	ps := *pendingGRC20Send
	pendingGRC20Send = nil
	return ps, true
}

// clearPendingSends drops whatever Transfer authorized for the current call.
func clearPendingSends() {
	pendingNativeEscrow = nil
	pendingVoucherSend = nil
	pendingGRC20Send = nil
}

// readOnlyTree is the view of a proxy-owned B+ tree handed to the
// implementation for rendering. Handing the tree itself would hand a write
// capability (a /p/ method on a foreign receiver runs with the receiver's
// storage authority), and the voucher tree holds the mint/burn ledgers, so
// mapValue substitutes the token for the voucher entry. The view implements
// bptree.ITree, which jsonpage paginates, and panics on the mutators.
type readOnlyTree struct {
	t        *bptree.BPTree
	mapValue func(any) any
}

var _ bptree.ITree = readOnlyTree{}

func (r readOnlyTree) value(v any) any {
	if v == nil || r.mapValue == nil {
		return v
	}
	return r.mapValue(v)
}

func (r readOnlyTree) wrap(cb bptree.IterCbFn) bptree.IterCbFn {
	return func(k string, v any) bool { return cb(k, r.value(v)) }
}

func (r readOnlyTree) Size() int           { return r.t.Size() }
func (r readOnlyTree) Has(key string) bool { return r.t.Has(key) }
func (r readOnlyTree) Get(key string) any  { return r.value(r.t.Get(key)) }
func (r readOnlyTree) GetByIndex(i int) (string, any) {
	k, v := r.t.GetByIndex(i)
	return k, r.value(v)
}
func (r readOnlyTree) Iterate(start, end string, cb bptree.IterCbFn) bool {
	return r.t.Iterate(start, end, r.wrap(cb))
}
func (r readOnlyTree) ReverseIterate(start, end string, cb bptree.IterCbFn) bool {
	return r.t.ReverseIterate(start, end, r.wrap(cb))
}
func (r readOnlyTree) IterateByOffset(offset, count int, cb bptree.IterCbFn) bool {
	return r.t.IterateByOffset(offset, count, r.wrap(cb))
}
func (r readOnlyTree) ReverseIterateByOffset(offset, count int, cb bptree.IterCbFn) bool {
	return r.t.ReverseIterateByOffset(offset, count, r.wrap(cb))
}
func (readOnlyTree) Set(string, any) bool      { panic("transfer: read-only tree") }
func (readOnlyTree) Remove(string) (any, bool) { panic("transfer: read-only tree") }

// escrowForClient returns the per-client denom->coin tree, creating it on first
// access. Escrow is accounted per (client, denom) so a malicious client cannot
// release funds escrowed under a different client (see shared-escrow drain).
func escrowForClient(clientID string) *bptree.BPTree {
	t := getEscrowForClient(clientID)
	if t == nil {
		t = bptree.NewBPTree32()
		totalEscrow.Set(clientID, t)
	}
	return t
}

// getEscrowForClient returns the per-client tree without creating it. Returns
// nil if clientID has never escrowed anything. Used by read-only paths
// (checkEscrowForClient, rendering) so a query for an unknown client doesn't
// allocate an empty entry in totalEscrow.
func getEscrowForClient(clientID string) *bptree.BPTree {
	v := totalEscrow.Get(clientID)
	if v == nil {
		return nil
	}
	return v.(*bptree.BPTree)
}

// addEscrowForClient records coins escrowed under clientID. Used when this chain
// sends tokens over clientID (OnSendPacket); the matching release can only come
// back through the same client.
func addEscrowForClient(clientID string, c chain.Coin) {
	t := escrowForClient(clientID)
	balance := c
	if x := t.Get(c.Denom); x != nil {
		balance = x.(chain.Coin).Add(c)
	}
	t.Set(c.Denom, balance)
	indexEscrow(clientID, balance, c.Amount)
}

// checkEscrowForClient verifies clientID locked enough of c.Denom, without
// mutating the accounting. Read-only so callers can move tokens between the
// check and the debit (see unescrowGRC20/unescrowNative).
func checkEscrowForClient(clientID string, c chain.Coin) error {
	t := getEscrowForClient(clientID)
	if t == nil {
		return ufmt.Errorf("insufficient escrow for client %s denom %s: have 0, want %d", clientID, c.Denom, c.Amount)
	}
	x := t.Get(c.Denom)
	if x == nil {
		return ufmt.Errorf("insufficient escrow for client %s denom %s: have 0, want %d", clientID, c.Denom, c.Amount)
	}
	have := x.(chain.Coin)
	if have.Amount < c.Amount {
		return ufmt.Errorf("insufficient escrow for client %s denom %s: have %d, want %d", clientID, c.Denom, have.Amount, c.Amount)
	}
	return nil
}

// debitEscrowForClient subtracts c from clientID's balance. Assumes
// checkEscrowForClient already passed.
func debitEscrowForClient(clientID string, c chain.Coin) {
	t := escrowForClient(clientID)
	x := t.Get(c.Denom)
	have := x.(chain.Coin)
	balance := chain.NewCoin(c.Denom, have.Amount-c.Amount)
	t.Set(c.Denom, balance)
	indexEscrow(clientID, balance, -c.Amount)
}

// indexEscrow mirrors clientID's new balance of a denom into escrowByDenom,
// and adds delta to the denom's total in escrowTotals. Every change to the
// per-client accounting goes through it.
func indexEscrow(clientID string, balance chain.Coin, delta int64) {
	var byClient *bptree.BPTree
	if v := escrowByDenom.Get(balance.Denom); v != nil {
		byClient = v.(*bptree.BPTree)
	} else {
		byClient = bptree.NewBPTree32()
		escrowByDenom.Set(balance.Denom, byClient)
	}
	byClient.Set(clientID, balance)
	total := delta
	if v := escrowTotals.Get(balance.Denom); v != nil {
		total += v.(chain.Coin).Amount
	}
	escrowTotals.Set(balance.Denom, chain.NewCoin(balance.Denom, total))
}

// unescrowGRC20 returns escrowed GRC20 tokens to receiver. The check runs
// before the transfer (per-client drain defense), the debit only after a
// successful transfer: OnRecvPacket returning Failure does not roll back realm
// store writes (IBCApp contract), so debiting first would lock the funds on a
// transfer failure.
func unescrowGRC20(_ int, rlm realm, clientID, receiver string, coin chain.Coin) error {
	denomKey := ResolveGRC20Alias(coin.Denom)
	token := grc20reg.Get(denomKey)
	if token == nil {
		return ufmt.Errorf("GRC20 token %s not found in grc20reg", denomKey)
	}
	if err := checkEscrowForClient(clientID, coin); err != nil {
		return err
	}
	teller := token.RealmTeller(0, rlm)
	if err := teller.Transfer(0, rlm, address(receiver), coin.Amount); err != nil {
		return ufmt.Errorf("unescrow GRC20 %s error: %v", denomKey, err)
	}
	debitEscrowForClient(clientID, coin)
	return nil
}

// unescrowNative returns escrowed native coins to receiver. Same
// check-before-mutate ordering as unescrowGRC20: banker.SendCoins has no error
// return, but keeping the debit after the send avoids a lost-debit if that ever
// changes. Per-client isolation is enforced by checkEscrowForClient's
// accounting, not the banker, since the realm holds a single physical escrow
// account (no per-client addresses in Gno).
func unescrowNative(_ int, rlm realm, clientID, receiver string, coin chain.Coin) error {
	if err := checkEscrowForClient(clientID, coin); err != nil {
		return err
	}
	var (
		// TODO no app/clientID specific escrow address ?
		from   = rlm.Address()
		to     = address(receiver)
		amount = chain.NewCoins(coin)
		banker = banker.NewBanker(banker.BankerTypeRealmSend, rlm)
	)
	banker.SendCoins(from, to, amount)
	debitEscrowForClient(clientID, coin)
	return nil
}

func hasDenom(voucherDenom string) bool {
	return denoms.Has(voucherDenom)
}

func setDenom(denom ics20.Denom) {
	denoms.Set(denom.IBCDenom(), denom)
}

func getDenom(ibcDenom string) (ics20.Denom, bool) {
	d := denoms.Get(ibcDenom)
	if d == nil {
		return ics20.Denom{}, false
	}
	return d.(ics20.Denom), true
}

// VoucherSymbol returns the grc20 token symbol of the voucher of an IBC
// denom, "" if it has none yet. A voucher's symbol is allocated from a
// monotonic counter when the voucher is created ("IBC-" and the voucher's id
// in base 36, upper case: IBC-1, IBC-2, ..., within grc20's MaxSymbolLen),
// so no two vouchers ever share one, whatever their hashes; the full IBC
// hash stays the voucher's identity (its denom, and the grc20reg slug).
// grc20reg keys tokens by rlmpath.symbol, so callers locate a voucher via
// grc20reg.Get(<this realm's pkgpath> + "." + VoucherSymbol(ibcDenom)).
func VoucherSymbol(ibcDenom string) string {
	v := voucherTokens.Get(ibcDenom)
	if v == nil {
		return ""
	}
	return v.(*voucher).symbol
}

// voucherSymbolOf is the symbol of the voucher with grc20 id id.
func voucherSymbolOf(id uint64) string {
	sym := "IBC-" + strings.ToUpper(strconv.FormatUint(id, 36))
	if len(sym) > grc20.MaxSymbolLen {
		panic("transfer: voucher symbols are exhausted")
	}
	return sym
}

// getOrCreateVoucher returns the existing voucher instance for the given IBC
// denom, or creates a new one and registers it in grc20reg for DeFi
// discoverability. Non-crossing helper; rlm is needed to issue the cross
// call into grc20reg.Register from this realm's frame.
//
// The token's name is the base denom as a display field (voucherName), its
// symbol is allocated from the voucher ids (see VoucherSymbol), and its
// grc20reg slug is the full hash: the registry key rlmpath.symbol is unique
// per voucher, so no denom, whatever its hash, can take another's key.
func getOrCreateVoucher(_ int, rlm realm, denom ics20.Denom, key string, decimals int) *voucher {
	ibcDenom := denom.IBCDenom()
	if !isVoucherKeyOf(key, ibcDenom) {
		panic(ufmt.Sprintf("voucher key %s is not %s or %s-<1 to 16 of a-z0-9>", key, ibcDenom, ibcDenom))
	}
	if decimals < 0 {
		panic(ufmt.Sprintf("voucher %s: negative decimals", key))
	}
	if v := voucherTokens.Get(key); v != nil {
		inst := v.(*voucher)
		if inst.token.GetDecimals() != decimals {
			panic(ufmt.Sprintf("voucher %s has %d decimals, not %d", key, inst.token.GetDecimals(), decimals))
		}
		return inst
	}
	id := nextVoucherID.Next()
	sym := voucherSymbolOf(uint64(id))
	token, ledger := grc20.NewToken(voucherName(denom.Base), sym, decimals, id, rlm)
	inst := &voucher{token: token, ledger: ledger, symbol: sym, denom: ibcDenom}
	voucherTokens.Set(key, inst)
	grc20reg.Register(cross(rlm), token, key[len("ibc/"):])
	return inst
}

// maxVoucherSuffix bounds the suffix of a later voucher's key.
const maxVoucherSuffix = 16

// isVoucherKeyOf reports whether key names a voucher of the IBC denom
// ibcDenom: ibcDenom itself (its first voucher), or ibcDenom, "-" and 1 to
// 16 of a-z and 0-9 (a later one), which grc20reg takes as a slug.
func isVoucherKeyOf(key, ibcDenom string) bool {
	if key == ibcDenom {
		return true
	}
	suffix, ok := strings.CutPrefix(key, ibcDenom+"-")
	if !ok || suffix == "" || len(suffix) > maxVoucherSuffix {
		return false
	}
	for i := 0; i < len(suffix); i++ {
		if c := suffix[i]; !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

// VoucherKeyOf is the key of a voucher of the IBC denom ibcDenom: ibcDenom
// for suffix "" (its first voucher), ibcDenom-suffix otherwise; "" if suffix
// is not 1 to 16 of a-z0-9.
func VoucherKeyOf(ibcDenom, suffix string) string {
	if suffix == "" {
		return ibcDenom
	}
	if key := ibcDenom + "-" + suffix; isVoucherKeyOf(key, ibcDenom) {
		return key
	}
	return ""
}

// VoucherDenom is the IBC denom the voucher named key is a voucher of, ""
// if there is no such voucher.
func VoucherDenom(key string) string {
	if v := getVoucher(key); v != nil {
		return v.denom
	}
	return ""
}

// voucherName is a base denom as a grc20 token name, a display field: a
// control character (grc20 refuses one) shown as "?", and a name longer than
// grc20.MaxNameLen cut on a character boundary and marked "...". A base
// denom is the counterparty's and accepted as received (ics20 checks only
// that it is not blank), so neither may make a first receive panic; the full
// denom stays in the denom record and the renders.
func voucherName(base string) string {
	var b strings.Builder
	for _, c := range base {
		if c < 0x20 || c == 0x7f {
			c = '?'
		}
		b.WriteRune(c)
	}
	name := b.String()
	if len(name) <= grc20.MaxNameLen {
		return name
	}
	cut := 0
	for i := range name {
		if i > grc20.MaxNameLen-len("...") {
			break
		}
		cut = i
	}
	return name[:cut] + "..."
}

// getVoucher returns the voucher instance for the given IBC denom, or nil if not
// found.
func getVoucher(ibcDenom string) *voucher {
	v := voucherTokens.Get(ibcDenom)
	if v == nil {
		return nil
	}
	return v.(*voucher)
}

// VoucherBalanceOf returns the balance of a voucher token for a given
// address, as a decimal string in the voucher's base units; "0" if the token
// does not exist.
func VoucherBalanceOf(ibcDenom string, addr address) string {
	inst := getVoucher(ibcDenom)
	if inst == nil {
		return "0"
	}
	return strconv.FormatInt(inst.token.BalanceOf(addr), 10)
}

// DenomPath is the trace of the IBC denom ibcDenom as this chain keys it
// ("transfer/<route key>/<base>" for a route's voucher), and whether the
// denom was allocated (a first receive allocates it). ibcgov reads it to
// tell whose voucher a denom is (ADR 0007, foreign vouchers).
func DenomPath(ibcDenom string) (string, bool) {
	d, ok := getDenom(ibcDenom)
	if !ok {
		return "", false
	}
	return d.Path(), true
}

// IsVoucherKey reports whether denom is in the namespace of the vouchers
// this realm creates, as a grc20reg key or its alias, allocated or not:
// every voucher is registered under this realm's path.
func IsVoucherKey(denom string) bool {
	return strings.HasPrefix(denom, voucherRegPrefix) || strings.HasPrefix(denom, GRC20Alias(voucherRegPrefix))
}

// voucherRegPrefix opens every grc20reg key of a voucher.
const voucherRegPrefix = PkgPath + "."

// GRC20Alias returns a slash-free alias for a GRC20 denom (grc20reg key)
// by replacing "/" with ":". This is safe because grc20reg slugs are
// alphanumeric (enforced by grc20reg.Register), so colons never appear in
// grc20reg keys, making the replacement reversible.
// Examples:
//
//	"gno.land/r/demo/foo"      → "gno.land:r:demo:foo"
//	"gno.land/r/demo/foo.FOO"  → "gno.land:r:demo:foo.FOO"
func GRC20Alias(grc20regKey string) string {
	return strings.ReplaceAll(grc20regKey, "/", ":")
}

// ResolveGRC20Alias converts a GRC20 alias back to the grc20reg key
// by replacing ":" with "/".
func ResolveGRC20Alias(alias string) string {
	return strings.ReplaceAll(alias, ":", "/")
}

// IsGRC20Alias returns true if the denom is a GRC20 alias.
// GRC20 aliases always start with "gno.land:" (the colon form of "gno.land/").
func IsGRC20Alias(denom string) bool {
	return strings.HasPrefix(denom, "gno.land:")
}
