package ibcgov

import (
	"bytes"
	"chain"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"strconv"
	"strings"

	"gno.land/p/aib/encoding/abi/v0"
	"gno.land/p/aib/encoding/ethaddr/v0"
	"gno.land/p/aib/ibc/app/v0"
	"gno.land/p/aib/ibc/ics20/govop/v0"
	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/ufmt/v0"
	"gno.land/r/aib/ibc/apps/transfer"
	"gno.land/r/aib/ibc/core"
)

// The governance channel to Ethereum (ADR pr6375 §5.4, R11): this realm is the
// IBC app on port gov of the gno core, and sends every Ethereum-bound decision
// to IBCAdmin as one packet over the governance epoch's client:
//
//	payload: source port "gov" (this realm's port on the gno core),
//	         destination port "ibcgov" (IBCAdmin's on the Ethereum router),
//	         version "ibcgov-1", encoding "application/x-ibcgov"
//	value:   version u8 (= 1) ‖ epoch u32 ‖ seq u64 ‖ kind u8 ‖ params
//
// big-endian, at most 1024 bytes, params the Solidity ABI encoding of the
// kind's tuple (abi.encode of its fields; see the New…Request builders). seq
// is the epoch's own contiguous sequence of Ethereum-bound decisions, from 1,
// separate from the ledger's numbers; a number is bound to its bytes in the
// transaction that records the decision and dispatches it, so no number is
// ever skipped, reused or sent with other bytes. Epochs start at 1 when the
// channel is bound to its client and rise only with a route replacement.
//
// Anyone can call the core's SendPacket for port gov, so OnSendPacket accepts
// a send only against the one-time dispatch authorization this realm created
// for it, bound to the client, the epoch, the seq and the payload's hash, and
// consumes it. Every callback accepts the core as its only caller.
//
// IBCAdmin answers with an app acknowledgement
// epoch u32 ‖ seq u64 ‖ status u8 ‖ redispatch u8 (status 1 recorded,
// 2 buffered, 3 duplicate, 4 conflict, 5 spent, 6 cancelled, 7 duplicate
// of a recorded decision), or an error
// acknowledgement (out of its window, a stale epoch, a forgery). A timeout,
// an error acknowledgement of the current epoch, a malformed acknowledgement
// or redispatch = 1 ask for the decision to be sent again; anyone may call
// Redispatch, which sends the same seq with identical bytes in a fresh
// packet, after any answer but a conflict or a cancellation (see
// Redispatch), a success included. A packet of a past epoch is never sent
// again. Status 6 is final: a number one of this realm's kind 1s cancelled
// stays cancelled, and one no kind 1 of this realm named is burned (a forged
// cancel), which anyone may Rebind to the epoch's next numbers.
//
// The epoch moves in two phases (ADR pr6375 §7.12, "Governance epoch switch,
// two-phase and authenticated"). A route replacement here retires the old
// client for the transfer port only: the epoch stays over it, so a decision
// in flight, the kind 10 among them, can still be re-sent. When IBCAdmin
// executes the matching kind 10 (or the emergency recovery), it sends an
// epoch notice from its port over the new client to this realm's port:
//
//	payload: source port "ibcgov" (IBCAdmin's), destination port "gov",
//	         version "ibcgov-1", encoding "application/x-ibcgov"
//	value:   version u8 (= 1) ‖ epoch u32 ‖ newClient
//
// big-endian, newClient the router's client id the notice comes from (the
// kind 10's new client), the rest of the bytes. It is the only packet this
// realm receives. Ethereum raises its epoch by one per kind 10 or emergency
// recovery it executes, and sends a notice over each step's new client. This
// realm records the transitions it expects, in router client ids, each
// bound to the local gno client governance approved to carry the epoch over
// the new router client (expected, kept apart from the transfer aliases): a
// kind 10 when it is dispatched, an emergency recovery by
// NewExpectRecoveryRequest; a client may have up to maxExpected expected
// successors, as only one of competing kind 10s can execute. A notice of
// epoch current + k (k from 1 to maxNoticeSteps) is accepted only when the
// k-th step of a path of expected transitions from the epoch client's
// counterparty leads to its source and is bound to exactly the local client
// it arrives on, its proof verified by the core through that client (Active,
// its counterparty the notice's source): the epoch then moves there, past any
// step in between, and the old epoch's client is retired for the gov port
// (for good once its route replacement has executed here too); the path's
// intermediate clients are kept, off the graph. A gno client on
// an expected path from the epoch's is never retired for the gov port
// before. The
// app acknowledgement is epoch u32 ‖ seq u64 (0) ‖ status u8 ‖ redispatch u8
// (0): status 1 when it switches, 3 for the notice of the epoch already
// switched to. Anything else is refused with an error acknowledgement.

const (
	// GovPort is this realm's port on the gno core: the packets' source port.
	GovPort = "gov"
	// GovDestPort is IBCAdmin's port on the Ethereum router: the packets'
	// destination port. ADR pr6375 §5.4 names it "gov" on both sides, but
	// eureka v3.0.2's router refuses a custom port id shorter than four
	// characters, so IBCAdmin registers "ibcgov" (gno-eth-ibc IBCAdmin.PORT).
	GovDestPort = "ibcgov"
	GovVersion  = "ibcgov-1"
	GovEncoding = "application/x-ibcgov"

	EnvelopeVersion = uint8(1)
	envelopeHeader  = 14
	// MaxEnvelope bounds an envelope. ADR pr6375 §5.4 says 512 bytes, but a
	// kind 6 carrying gno.land's two-item merkle prefix ("main",
	// "/pv/vm:gno.land/r/aib/ibc/core:") encodes to 558 bytes, so both sides
	// bound it at 1024 (gno-eth-ibc IBCAdminStorage.MAX_ENVELOPE).
	MaxEnvelope = 1024

	// GovPacketTimeout is how far ahead a governance packet times out, in
	// seconds (the core accepts up to 24 hours).
	GovPacketTimeout = int64(6 * 3600)

	ackLen = 14
)

// App acknowledgement statuses.
const (
	StatusRecorded  = uint8(1)
	StatusBuffered  = uint8(2)
	StatusDuplicate = uint8(3)
	StatusConflict  = uint8(4)
	StatusSpent     = uint8(5)
	// StatusCancelled is a decision IBCAdmin recorded as cancelled, at its
	// recording or answering a re-delivery of it: a tombstone named its
	// number. Final: nothing is executed at that number, and nothing is sent
	// there again. A number no kind 1 of this realm cancelled was burned by
	// a cancel this realm never sent (Rebind).
	StatusCancelled = uint8(6)
	// StatusDuplicateRecorded is a duplicate of a decision IBCAdmin has
	// recorded (its number at or below its last recorded one, not
	// cancelled): like 3, it changes nothing there, but it tells that
	// IBCAdmin's head reached the number, which a duplicate of a buffered
	// one (3) does not.
	StatusDuplicateRecorded = uint8(7)
)

// The Ethereum-bound decision kinds (ADR pr6375 §5.4).
const (
	KindCancel          = uint8(1)
	KindUnpause         = uint8(2)
	KindSeats           = uint8(3)
	KindLimits          = uint8(4)
	KindVoucher         = uint8(5)
	KindClient          = uint8(6)
	KindUpgrade         = uint8(7)
	KindRole            = uint8(8)
	KindHandOver        = uint8(9)
	KindRouteReplace    = uint8(10)
	KindRouteSettings   = uint8(11)
	KindSettle          = uint8(12)
	KindReopen          = uint8(13)
	KindDisableRecovery = uint8(14)
	maxSettleItems      = 8          // what a 1024-byte envelope holds with a 64-byte client id
	maxCancelRanges     = 14         // what a 1024-byte envelope holds: 78 + 64 bytes a range
	adminRoleID         = uint64(0)  // AccessManager's ADMIN_ROLE: never granted or revoked by kind 8
	publicRoleID        = ^uint64(0) // AccessManager's PUBLIC_ROLE
	maxEthSeatsPerCall  = 6
	maxEthGuardianSeats = 2
)

// NoticeVersion is the version byte that opens an epoch notice; noticeHeader
// is the length of its fixed part, the version and the epoch.
const (
	NoticeVersion = uint8(1)
	noticeHeader  = 5
)

// EpochNotice is the canonical epoch notice of IBCAdmin (see above).
func EpochNotice(e uint32, newClient string) []byte {
	out := make([]byte, noticeHeader, noticeHeader+len(newClient))
	out[0] = NoticeVersion
	binary.BigEndian.PutUint32(out[1:5], e)
	return append(out, newClient...)
}

// ParseEpochNotice reads an epoch notice; ok is false when it is too short,
// of another version, or names no client.
func ParseEpochNotice(b []byte) (e uint32, newClient string, ok bool) {
	if len(b) <= noticeHeader || b[0] != NoticeVersion {
		return 0, "", false
	}
	return binary.BigEndian.Uint32(b[1:5]), string(b[noticeHeader:]), true
}

// epochRec is a governance epoch: the gno client its packets go over, the
// last seq bound in it, and its known head: the highest seq IBCAdmin
// acknowledged recording (status 1, 5, 6 or 7: it records in order, so its
// last recorded number reached it). A head left behind by out-of-order
// delivery (numbers buffered, then recorded by a drain, which acknowledges
// nothing) is moved on by re-sending them: each is answered 7.
type epochRec struct {
	client string
	last   uint64
	head   uint64
}

// GovWindow is IBCAdmin's window (its WINDOW): it buffers a decision at most
// that far past its last recorded number, and tombstones a cancel's targets
// only up to that horizon. This realm binds no Ethereum-bound decision but a
// cancel more than GovWindow past the known head (checkAhead), so every
// number a cancel names lies within IBCAdmin's horizon when the cancel
// arrives, whenever that is.
const GovWindow = 64

// checkAhead is why the next number of g's epoch cannot be bound to a kind
// other than a cancel, or "": it would lie more than GovWindow past the
// known head. A cancel is exempt: IBCAdmin binds a cancel beyond its window
// to its hash, and tombstones only up to its horizon anyway.
func checkAhead(g *routeGov, kind uint8) string {
	rec := epochRecOf(g, g.epoch)
	if rec == nil || kind == KindCancel || rec.last < rec.head+GovWindow {
		return ""
	}
	return "Ethereum has recorded up to " + u64s(rec.head) + " in epoch " + strconv.FormatUint(uint64(g.epoch), 10) +
		"; at most " + strconv.Itoa(GovWindow) + " decisions ahead of it: retry once acknowledgements catch up"
}

// KnownHead is the highest seq of route's epoch e IBCAdmin acknowledged
// recording.
func KnownHead(route string, e uint32) uint64 {
	if g := chanOf(route); g != nil {
		if r := epochRecOf(g, e); r != nil {
			return r.head
		}
	}
	return 0
}

// dispatch is one Ethereum-bound decision's packet: its bytes, immutable once
// bound, and what the channel answered.
type dispatch struct {
	epoch      uint32
	seq        uint64
	kind       uint8
	body       []byte
	decision   int64
	status     uint8  // the last app acknowledgement's status, 0 before any
	redispatch bool   // the channel asked for it to be sent again (Redispatch takes it after any answer but a conflict or a cancellation)
	inFlight   bool   // a packet is out and not yet acknowledged or timed out
	transport  uint64 // the core sequence of the last packet sent
	retransmit bool   // a governed, single-use authorization to re-send it after a conflict, once cancelled here, or after a status 6 (NewRetransmitRequest)
	sends      int
	event      string // the last thing that happened, in words
	// burned: acknowledged cancelled (status 6) while no kind 1 this realm
	// dispatched in its epoch named it, so a cancel this realm never sent
	// did. Rebind gives it the epoch's next number (reboundTo), and the
	// copy records where it came from (reboundFrom). See rebind.gno.
	burned      bool
	reboundTo   uint64
	reboundFrom uint64
	grantAt     uint64 // the epoch's last seq when retransmit was granted: a kind 1 bound after it voids the grant
}

type authorization struct {
	client string
	epoch  uint32
	seq    uint64
	hash   [32]byte
}

// pendingAuth is the one dispatch authorization in flight: set and consumed
// within one call (send), so it belongs to no route between transactions.
var pendingAuth *authorization

const (
	// maxNoticeSteps bounds k, the epochs a notice moves through at once:
	// the graph's own bound, as a path of expected transitions never has
	// more steps than the graph has transitions. Ethereum executes
	// transitions with no cap of its own on how many come between two
	// notices gno receives, so no shorter bound is assumed of it.
	maxNoticeSteps = maxLive
	// maxExpected bounds a router client's expected successors.
	maxExpected = 4
	// maxLive bounds the transitions kept, pending, active and tombstoned,
	// together: a new transition that would pass it is refused (a dispatch,
	// a recovery expectation), and an epoch switch drops every transition
	// and tombstone no longer reachable from the new epoch's client. So
	// every walk of the graph reads at most maxLive edges, exactly, with no
	// "too many to tell" case. 64 holds a chain of 64 steps, or 16 steps of
	// 4 competing successors, more than any incident needs.
	maxLive = 64
)

// expEdge is an expected transition from an old router client: the router
// client replacing it, and the local gno client governance approved to
// carry the epoch over it (tracking that router client), the only one a
// notice for it is accepted over.
//
// A transition is an intent from the moment its kind 10 is dispatched (or
// its recovery expectation recorded): it counts against the old client's
// successors and keeps its clients open for governance at once, and grants
// notice authority (active) only once its 7-day, hold-deferred expectation
// decision applies. A refused, spent or cancelled expectation releases it.
type expEdge struct {
	to, local string
	active    bool
	gen       uint64 // this intent's generation: its owners are indexed under it (ownerKey)
	owners    int    // how many expectation decisions own it, pending: an intent lives while one does
}

// The owners of every intent, by (transition, generation, decision): each
// ownership check and release is one keyed lookup, whatever the number of
// decisions recorded for one transition. A generation is given to an intent
// when it is created, so an owner of an intent an epoch switch dropped
// never owns a later one of the same transition. Each decision removes its
// own entry when it resolves (applied, refused, spent or cancelled).
func ownerKey(old, next, local string, gen uint64, owner int64) string {
	return old + "|" + next + "|" + local + "|" + u64s(gen) + "|" + itoa(owner)
}

func expectedOf(g *routeGov, old string) []expEdge {
	if v := g.expected.Get(old); v != nil {
		return v.([]expEdge)
	}
	return nil
}

// checkLocal is why the gno client local cannot carry the governance epoch
// over the router client remote, or "": it must be an Active router client
// (an Ethereum or Arc client, core.IsRouterClient),
// not retired, its counterparty remote, authenticating the identity of the
// route the governance channel rides. Its identity alone proves nothing (a
// fabricated checkpoint can copy it): the decision names the client, and
// only that client is accepted.
func checkLocal(g *routeGov, local, remote string) string {
	want := g.govIdentity
	got, _ := core.ClientRouteIdentity(local)
	switch {
	case !core.IsRouterClient(local):
		return local + " is not an Ethereum or Arc client"
	case core.IsClientRetiredFor(local, GovPort):
		return local + " is retired"
	case core.ClientStatus(local) != "Active":
		return local + " is not Active"
	case core.CounterpartyClientID(local) != remote:
		return local + "'s counterparty is not " + remote
	case want == "":
		return "the governance channel's route records no identity"
	case got != want:
		return local + " does not authenticate the governance route's identity"
	}
	return checkClaim(local, g.key)
}

// checkExpect is why the transition old → next over the gno client local
// cannot be expected, or "": its old router client must be reachable from
// the epoch client (through live transitions or tombstones), the local
// client must qualify (checkLocal), the transition must not be active
// already (a pending one gains an owner), and one not already live must fit
// the old client's successors (live ones only) and, unless it is
// tombstoned, the joint budget of maxLive.
func checkExpect(g *routeGov, old, next, local string) string {
	if g.epoch == 0 {
		return "route " + g.key + "'s governance channel is not bound"
	}
	remotes, _ := retained(g)
	if !remotes[old] {
		return "router client " + old + " is not reachable from the governance epoch's client: Ethereum is past it" + gnoClientHint(old)
	}
	if refusal := checkLocal(g, local, next); refusal != "" {
		return refusal
	}
	succ := expectedOf(g, old)
	for _, x := range succ {
		if x.to == next && x.local == local {
			// An active transition is approved already: a second kind 10 or a
			// recovery expectation for it has nothing left to approve, and an
			// expectation decision recorded on it could only be spent (its
			// intent is never pending). A packet lost after the approval is
			// Redispatch's to resend.
			if x.active {
				return "transition " + old + " → " + next + " over " + local + " is expected already"
			}
			return ""
		}
	}
	if len(succ) >= maxExpected {
		return "router client " + old + " has " + strconv.Itoa(maxExpected) + " expected successors already, intents included"
	}
	// A tombstoned transition approved again moves back into the graph:
	// the joint count does not change, nor does the graph's shape.
	if g.tombstones.Has(tombKey(old, next, local)) {
		return ""
	}
	// The graph stays acyclic, live transitions and tombstones together:
	// Ethereum never returns to a router client it left (a kind 10 or a
	// recovery always creates a new one), so a cycle is never a real
	// history, and every path of the graph is simple.
	if next == old || reaches(g, next, old) {
		return "router client " + next + " reaches " + old + " already: the transition would close a cycle"
	}
	if g.liveEdges+g.tombstones.Size() >= maxLive {
		return "the governance graph holds " + strconv.Itoa(maxLive) + " transitions already, intents and tombstones included: an epoch switch frees those it leaves behind, and a purge frees a tombstone"
	}
	return ""
}

// tomb is a removed or released transition kept for retention: its local
// client, and every transition still recorded beyond its new router client.
type tomb struct{ old, to, local string }

func tombKey(old, next, local string) string { return old + "|" + next + "|" + local }

// entomb records the transition old → next over local, just dropped from
// the graph, as a tombstone: it takes the place the live transition had in
// the joint budget, so it needs no room.
func entomb(g *routeGov, old, next, local string) {
	k := tombKey(old, next, local)
	if g.tombstones.Has(k) {
		return
	}
	g.tombstones.Set(k, &tomb{old: old, to: next, local: local})
	chain.Emit("GovTombstone", "route", g.key, "from", old, "to", next, "client", local)
}

// tombsOf is the tombstones leaving router client old.
func tombsOf(g *routeGov, old string) []*tomb {
	var out []*tomb
	g.tombstones.Iterate(old+"|", old+"}", func(_ string, v any) bool { // '}' follows '|'
		out = append(out, v.(*tomb))
		return false
	})
	return out
}

// Tombstones is how many removed or released transitions of route still
// retain their local clients for governance.
func Tombstones(route string) int {
	if g := chanOf(route); g != nil {
		return g.tombstones.Size()
	}
	return 0
}

func setEdges(g *routeGov, old string, edges []expEdge) {
	if len(edges) == 0 {
		g.expected.Remove(old)
		return
	}
	g.expected.Set(old, edges)
}

// intend records the transition old → next over local as an intent owned by
// the expectation decision owner (adding the owner to it when it is
// recorded already), and returns the intent's generation, which the
// decision keeps; its caller checked it (checkExpect).
func intend(g *routeGov, old, next, local string, owner int64) uint64 {
	succ := append([]expEdge{}, expectedOf(g, old)...)
	for i := range succ {
		if succ[i].to == next && succ[i].local == local {
			succ[i].owners++
			setEdges(g, old, succ)
			g.owned.Set(ownerKey(old, next, local, succ[i].gen, owner), true)
			return succ[i].gen
		}
	}
	g.intents++
	setEdges(g, old, append(succ, expEdge{to: next, local: local, gen: g.intents, owners: 1}))
	g.owned.Set(ownerKey(old, next, local, g.intents, owner), true)
	g.liveEdges++
	g.tombstones.Remove(tombKey(old, next, local)) // the graph retains it again
	chain.Emit("GovIntent", "route", g.key, "from", old, "to", next, "client", local, "decision", itoa(owner))
	return g.intents
}

// expect makes the transition old → next over local active, recording it
// first if need be; its caller checked it (checkExpect).
func expect(g *routeGov, old, next, local string) {
	succ := append([]expEdge{}, expectedOf(g, old)...)
	found := false
	for i := range succ {
		if succ[i].to == next && succ[i].local == local {
			succ[i].active, succ[i].owners, found = true, 0, true
		}
	}
	if !found {
		succ = append(succ, expEdge{to: next, local: local, active: true})
		g.liveEdges++
	}
	setEdges(g, old, succ)
	g.tombstones.Remove(tombKey(old, next, local))
	g.approvedLocal.Set(local, true)
	chain.Emit("GovExpect", "route", g.key, "from", old, "to", next, "client", local)
}

// ownsIntent reports whether the intent old → next over local of
// generation gen is still pending and owned by the decision owner: an epoch
// switch that left it behind, or a release, dropped it otherwise. A keyed
// lookup, among at most maxExpected successors.
func ownsIntent(g *routeGov, old, next, local string, gen uint64, owner int64) bool {
	for _, x := range expectedOf(g, old) {
		if x.to == next && x.local == local && !x.active && x.gen == gen {
			return g.owned.Has(ownerKey(old, next, local, gen, owner))
		}
	}
	return false
}

// disown removes owner's entry, whatever became of the intent.
func disown(g *routeGov, old, next, local string, gen uint64, owner int64) {
	g.owned.Remove(ownerKey(old, next, local, gen, owner))
}

// release drops owner from the intent old → next over local: the intent
// goes with its last owner, unless it is active, leaving a tombstone in its
// place that keeps its local client retained for governance.
func release(g *routeGov, old, next, local string, gen uint64, owner int64) {
	if !g.owned.Has(ownerKey(old, next, local, gen, owner)) {
		return // not an owner (any more): nothing to release
	}
	disown(g, old, next, local, gen, owner)
	succ := append([]expEdge{}, expectedOf(g, old)...)
	for i := range succ {
		x := succ[i]
		if x.to != next || x.local != local || x.active || x.gen != gen {
			continue
		}
		if x.owners > 1 {
			succ[i].owners--
			setEdges(g, old, succ)
			return
		}
		setEdges(g, old, append(succ[:i:i], succ[i+1:]...))
		g.liveEdges--
		entomb(g, old, next, local)
		return
	}
}

// retained is every router client the epoch client's router counterparty
// reaches, itself included, and every local client retained for
// governance, through live transitions (pending or active) and tombstones
// alike: the graph an epoch switch keeps and retention protects. Each router
// client is expanded once, so the walk reads every transition and tombstone
// at most once: at most maxLive in all.
func retained(g *routeGov) (remotes, locals map[string]bool) {
	if g.epoch == 0 {
		return nil, nil
	}
	start := core.CounterpartyClientID(epochClient(g))
	remotes, locals = map[string]bool{start: true}, map[string]bool{}
	front := []string{start}
	for len(front) > 0 {
		var next []string
		visit := func(to, local string) {
			locals[local] = true
			if !remotes[to] {
				remotes[to] = true
				next = append(next, to)
			}
		}
		for _, c := range front {
			for _, x := range expectedOf(g, c) {
				visit(x.to, x.local)
			}
			for _, t := range tombsOf(g, c) {
				visit(t.to, t.local)
			}
		}
		front = next
	}
	return remotes, locals
}

// reaches reports whether router client from reaches target through live
// transitions and tombstones: each router client expanded once, at most
// maxLive edges read.
func reaches(g *routeGov, from, target string) bool {
	seen := map[string]bool{from: true}
	front := []string{from}
	for len(front) > 0 {
		var next []string
		for _, c := range front {
			tos := []string{}
			for _, x := range expectedOf(g, c) {
				tos = append(tos, x.to)
			}
			for _, t := range tombsOf(g, c) {
				tos = append(tos, t.to)
			}
			for _, to := range tos {
				if to == target {
					return true
				}
				if !seen[to] {
					seen[to] = true
					next = append(next, to)
				}
			}
		}
		front = next
	}
	return false
}

// pruneUnreachable drops every transition and tombstone whose old router
// client the epoch client's counterparty no longer reaches through either
// (an epoch switch left it behind, superseded): bounded by maxLive.
func pruneUnreachable(g *routeGov) {
	seen, _ := retained(g)
	var drop []string
	g.expected.Iterate("", "", func(old string, v any) bool {
		if !seen[old] {
			drop = append(drop, old)
		}
		return false
	})
	for _, old := range drop {
		g.liveEdges -= len(expectedOf(g, old))
		g.expected.Remove(old)
	}
	var dropTombs []string
	g.tombstones.Iterate("", "", func(k string, v any) bool {
		if !seen[v.(*tomb).old] {
			dropTombs = append(dropTombs, k)
		}
		return false
	})
	for _, k := range dropTombs {
		g.tombstones.Remove(k)
	}
}

// onExpectedPath reports whether the gno client c carries the governance
// epoch or is the local client of a transition, pending, active or
// tombstoned (removed or released, not yet superseded), reachable from it
// at any distance through either (any path in the graph is within a
// notice's maxNoticeSteps): such a client is never retired for the gov port, so a
// notice over it can still arrive and the epoch's decisions still be
// re-sent. Exact: the graph holds at most maxLive transitions.
func onExpectedPath(g *routeGov, c string) bool {
	if g.epoch == 0 {
		return false
	}
	if c == epochClient(g) {
		return true
	}
	_, locals := retained(g)
	return locals[c]
}

// awaitGov notes a gno client retired for transfers only, to retire for good
// once the epoch has moved off every expected path through it.
func awaitGov(g *routeGov, c string) { g.awaitingGov.Set(c, true) }

func epochKey(e uint32) string {
	s := strconv.FormatUint(uint64(e), 10)
	return strings.Repeat("0", 10-len(s)) + s
}

func dispatchKey(e uint32, seq uint64) string {
	s := u64s(seq)
	return epochKey(e) + "/" + strings.Repeat("0", 20-len(s)) + s
}

func epochRecOf(g *routeGov, e uint32) *epochRec {
	v := g.epochs.Get(epochKey(e))
	if v == nil {
		return nil
	}
	return v.(*epochRec)
}

func dispatchOf(g *routeGov, e uint32, seq uint64) *dispatch {
	v := g.dispatches.Get(dispatchKey(e, seq))
	if v == nil {
		return nil
	}
	return v.(*dispatch)
}

// Envelope is the canonical envelope of a governance packet.
func Envelope(e uint32, seq uint64, kind uint8, params []byte) []byte {
	out := make([]byte, envelopeHeader, envelopeHeader+len(params))
	out[0] = EnvelopeVersion
	binary.BigEndian.PutUint32(out[1:5], e)
	binary.BigEndian.PutUint64(out[5:13], seq)
	out[13] = kind
	return append(out, params...)
}

// ParseEnvelope reads an envelope's prefix; ok is false when it is too short
// or of another version.
func ParseEnvelope(b []byte) (e uint32, seq uint64, kind uint8, params []byte, ok bool) {
	if len(b) < envelopeHeader || b[0] != EnvelopeVersion {
		return 0, 0, 0, nil, false
	}
	return binary.BigEndian.Uint32(b[1:5]), binary.BigEndian.Uint64(b[5:13]), b[13], b[envelopeHeader:], true
}

// chanOf is the record of the enrolled route route names (a route key or a
// client of its transfer route), nil if none: what the channel's readers
// take.
func chanOf(route string) *routeGov { return enrolledGov(routeKeyOf(route)) }

// Epoch is route's current governance epoch (0 until bound), and
// EpochClient its gno client.
func Epoch(route string) uint32 {
	if g := chanOf(route); g != nil {
		return g.epoch
	}
	return 0
}

func EpochClient(route string) string {
	if g := chanOf(route); g != nil {
		return epochClient(g)
	}
	return ""
}

func epochClient(g *routeGov) string {
	if r := epochRecOf(g, g.epoch); r != nil {
		return r.client
	}
	return ""
}

// LastSeq is the last seq bound in route's epoch e.
func LastSeq(route string, e uint32) uint64 {
	if g := chanOf(route); g != nil {
		return lastSeq(g, e)
	}
	return 0
}

func lastSeq(g *routeGov, e uint32) uint64 {
	if r := epochRecOf(g, e); r != nil {
		return r.last
	}
	return 0
}

// routeDispatch is route's dispatch (e, seq), nil if none.
func routeDispatch(route string, e uint32, seq uint64) *dispatch {
	if g := chanOf(route); g != nil {
		return dispatchOf(g, e, seq)
	}
	return nil
}

// DispatchBody is the envelope bound to route's (e, seq), copied, or nil.
func DispatchBody(route string, e uint32, seq uint64) []byte {
	if d := routeDispatch(route, e, seq); d != nil {
		return append([]byte{}, d.body...)
	}
	return nil
}

// DispatchState says what the channel answered for (e, seq): the last app
// acknowledgement status (0 if none), whether it may be re-dispatched, whether
// a packet is in flight, how many times it was sent and the last event.
func DispatchState(route string, e uint32, seq uint64) (status uint8, redispatch, inFlight bool, sends int, event string) {
	d := routeDispatch(route, e, seq)
	if d == nil {
		return 0, false, false, 0, ""
	}
	return d.status, d.redispatch, d.inFlight, d.sends, d.event
}

// DispatchTransport is the core sequence of the last packet sent for (e,
// seq), 0 if none.
func DispatchTransport(route string, e uint32, seq uint64) uint64 {
	if d := routeDispatch(route, e, seq); d != nil {
		return d.transport
	}
	return 0
}

// bindChannel opens epoch 1 over client.
func bindChannel(g *routeGov, client string) {
	g.govIdentity = g.identity
	setEpoch(g, 1, client)
}

// setEpoch opens epoch e over client (IBCAdmin's epoch notice): the earlier
// epochs' unacknowledged decisions are never sent again.
func setEpoch(g *routeGov, e uint32, client string) {
	g.epoch = e
	g.epochs.Set(epochKey(g.epoch), &epochRec{client: client})
	g.routerHistory.Set(core.CounterpartyClientID(client), true)
	chain.Emit("GovEpoch", "route", g.key, "epoch", strconv.FormatUint(uint64(g.epoch), 10), "client", client)
}

// bind binds the next seq of the current epoch to kind and params and sends
// it. It returns the seq.
func bind(cur realm, g *routeGov, decision int64, kind uint8, params []byte) (uint64, string) {
	rec := epochRecOf(g, g.epoch)
	if rec == nil {
		return 0, "route " + g.key + "'s governance channel is not bound"
	}
	// Every failure the core's send would raise is refused here, so the
	// decision is spent rather than aborted and left pending.
	switch {
	case core.Paused():
		return 0, "the core is paused: no governance packet can be sent"
	case core.IsAppPaused(GovPort):
		return 0, "the gov app is paused on the core"
	case core.IsClientRetiredFor(rec.client, GovPort):
		return 0, "the epoch's client " + rec.client + " is retired"
	case core.ClientStatus(rec.client) != "Active":
		return 0, "the epoch's client " + rec.client + " is " + core.ClientStatus(rec.client) + ", not Active"
	case core.CounterpartyClientID(rec.client) == "":
		return 0, "the epoch's client " + rec.client + " has no counterparty"
	}
	if latest, ok := core.ClientLatestTimestamp(rec.client); !ok || latest >= uint64(now()+GovPacketTimeout) {
		return 0, "the epoch's client " + rec.client + " is ahead of the packet's timeout"
	}
	if refusal := checkAhead(g, kind); refusal != "" {
		return 0, refusal
	}
	seq := rec.last + 1
	body := Envelope(g.epoch, seq, kind, params)
	if len(body) > MaxEnvelope {
		return 0, "the envelope is " + strconv.Itoa(len(body)) + " bytes, above " + strconv.Itoa(MaxEnvelope)
	}
	rec.last = seq
	d := &dispatch{epoch: g.epoch, seq: seq, kind: kind, body: body, decision: decision}
	g.dispatches.Set(dispatchKey(g.epoch, seq), d)
	indexDispatch(g, d)
	send(cur, g, d)
	return seq, ""
}

// send sends d's bytes over its epoch's client, under a one-time dispatch
// authorization OnSendPacket consumes.
func send(cur realm, g *routeGov, d *dispatch) {
	rec := epochRecOf(g, d.epoch)
	pendingAuth = &authorization{client: rec.client, epoch: d.epoch, seq: d.seq, hash: sha256.Sum256(d.body)}
	transportSeq := core.SendPacket(cross(cur), types.MsgSendPacket{
		SourceClient:     rec.client,
		TimeoutTimestamp: uint64(now() + GovPacketTimeout),
		Payloads: []types.Payload{{
			SourcePort:      GovPort,
			DestinationPort: GovDestPort,
			Version:         GovVersion,
			Encoding:        GovEncoding,
			Value:           append([]byte{}, d.body...),
		}},
	})
	if pendingAuth != nil {
		panic("ibcgov: the dispatch authorization was not consumed")
	}
	d.inFlight, d.redispatch, d.transport = true, false, transportSeq
	d.sends++
	d.event = "sent as packet " + u64s(transportSeq)
	chain.Emit("GovPacketSent", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq),
		"kind", strconv.Itoa(int(d.kind)), "client", rec.client, "sequence", u64s(transportSeq))
}

// Redispatch sends decision (e, seq) of the current epoch again, in a fresh
// transport packet with identical bytes, whenever no packet of it is in
// flight, whatever the channel answered before: a timeout, an error or
// malformed acknowledgement, redispatch = 1, and a success too (recorded,
// buffered, duplicate, spent), since a success acknowledgement may have
// been forged by a compromised Ethereum-side verifier while the decision
// never reached IBCAdmin. IBCAdmin deduplicates by seq and hash: the same
// bytes at a seq it holds are a duplicate (status 3, redispatch 0), a no-op.
// Anyone may call it. A past epoch's decisions are never sent again.
//
// Three answers need a governed authorization for each re-send
// (NewRetransmitRequest), which this call uses up:
//
//   - a conflict acknowledged without redispatch = 1: IBCAdmin re-flags
//     itself on every conflict, so a free re-send would let anyone keep it
//     deferred;
//   - a decision a kind 1 of this realm names, whatever it was answered:
//     IBCAdmin ignores a tombstone more than its window (64) past its last
//     recorded number, so if it never held the decision when the cancel
//     arrived (a success acknowledgement can be forged), a delivery would
//     record and execute a withdrawn decision. A cancelled decision IBCAdmin
//     holds never needs a re-send; one it does not hold needs one to fill
//     its number, which governance authorizes after reading
//     IBCAdmin.isTombstoned(e, seq), and it is then recorded cancelled;
//   - a decision acknowledged cancelled (status 6), burned or cancelled by
//     this realm: final otherwise, since IBCAdmin records it cancelled. A
//     forged 6 on a decision that never reached IBCAdmin would leave its
//     number unfillable (Rebind takes another), so governance, after reading
//     IBCAdmin's state for the number, authorizes one re-send of its
//     bytes; the status is cleared and the answer to that send decides it
//     afresh.
//
// A decision acknowledged holding (recorded, buffered, duplicate, spent)
// and not named by a kind 1 of this realm is re-sent freely: that is how
// gno.land learns of a cancellation no acknowledgement reported (a buffered
// decision a later delivery or a drain recorded cancelled, a pending one a
// tombstone cancelled at execution), answered 6 as a duplicate.
func Redispatch(cur realm, route string, e uint32, seq uint64) {
	g := mustEnrolledGov(route)
	d := dispatchOf(g, e, seq)
	if d == nil {
		panic("ibcgov: no dispatched decision " + strconv.FormatUint(uint64(e), 10) + "/" + u64s(seq))
	}
	if e != g.epoch {
		panic("ibcgov: epoch " + strconv.FormatUint(uint64(e), 10) + " is past: its decisions are never sent again")
	}
	granted := grantStands(g, d)
	if d.status == StatusCancelled && !granted {
		what := "cancelled on Ethereum"
		if d.burned {
			what = "burned: Rebind gives it a new number"
		}
		panic("ibcgov: decision " + u64s(seq) + " is " + what + ", not sent again without a governed authorization (" + d.event + ")")
	}
	gated := needsRetransmit(g, d)
	if d.inFlight {
		panic("ibcgov: decision " + u64s(seq) + " is not re-dispatchable (" + d.event + ")")
	}
	if gated && !granted {
		panic("ibcgov: decision " + u64s(seq) + " is not re-dispatchable without a governed authorization (" + d.event + ")")
	}
	if gated {
		d.retransmit = false // used once: another re-send needs another decision
	}
	if d.status == StatusCancelled {
		// Governance found the 6 untrue, or wants the number filled: the
		// answer to this send decides it. A copy Rebind made stays; it is
		// governance's to cancel.
		d.status, d.burned = 0, false
	}
	send(cur, g, d)
}

// needsRetransmit reports whether a re-send of d needs a governed
// authorization (see Redispatch): a conflict without redispatch = 1, a
// number one of this realm's kind 1s names, or a status 6.
func needsRetransmit(g *routeGov, d *dispatch) bool {
	return (d.status == StatusConflict && !d.redispatch) || d.status == StatusCancelled || cancelledHere(g, d.epoch, d.seq)
}

// ---------------------------------------------------------------- the app

// App is the IBC app registered on port gov of the gno core.
type App struct{}

var _ app.IBCApp = &App{}

// assertCoreCaller panics unless the IBC core invokes the callback: the
// methods are exported and any realm can hold an *App.
func assertCoreCaller(cur realm) {
	if p := cur.Previous().PkgPath(); p != CorePath {
		panic("ibcgov: the gov callbacks are the IBC core's, not " + who(0, cur.Previous()))
	}
}

// OnSendPacket accepts a send on port gov only against the dispatch
// authorization this realm created for it, and consumes the authorization.
func (a *App) OnSendPacket(cur realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) error {
	assertCoreCaller(cur)
	auth := pendingAuth
	pendingAuth = nil
	if auth == nil {
		return ufmt.Errorf("ibcgov: governance packets are sent by ibcgov's decisions only")
	}
	if payload.SourcePort != GovPort || payload.DestinationPort != GovDestPort || payload.Version != GovVersion || payload.Encoding != GovEncoding {
		return ufmt.Errorf("ibcgov: not a governance payload")
	}
	if sourceClient != auth.client {
		return ufmt.Errorf("ibcgov: authorized for client %s, not %s", auth.client, sourceClient)
	}
	if sha256.Sum256(payload.Value) != auth.hash {
		return ufmt.Errorf("ibcgov: the payload differs from the authorized one")
	}
	e, seq, _, _, ok := ParseEnvelope(payload.Value)
	if !ok || e != auth.epoch || seq != auth.seq {
		return ufmt.Errorf("ibcgov: the envelope differs from the authorized one")
	}
	return nil
}

// OnRecvPacket takes IBCAdmin's epoch notice, the only packet this realm
// receives (see above), and refuses every other: an error acknowledgement.
func (a *App) OnRecvPacket(cur realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) types.RecvPacketResult {
	assertCoreCaller(cur)
	// The route is the local client's (ADR 0007 §2): a notice over a client
	// of no enrolled route is refused, as an unknown client was.
	route := ""
	g := routeOfClient(destinationClient)
	var e uint32
	var status uint8
	refusal := destinationClient + " is no client of an enrolled route"
	if g != nil && g.enrolled {
		route = g.key
		e, status, refusal = takeNotice(cur, g, sourceClient, destinationClient, payload)
	}
	if refusal != "" {
		chain.Emit("GovNotice", "route", route, "client", destinationClient, "status", "refused", "reason", refusal)
		return types.RecvPacketResult{Status: types.PacketStatus_Failure}
	}
	ack := make([]byte, ackLen)
	binary.BigEndian.PutUint32(ack[0:4], e)
	ack[12] = status
	return types.RecvPacketResult{Status: types.PacketStatus_Success, Acknowledgement: ack}
}

// takeNotice applies an epoch notice received over client from the router's
// client source, or says why it refuses it.
func takeNotice(cur realm, g *routeGov, source, client string, payload types.Payload) (uint32, uint8, string) {
	if payload.SourcePort != GovDestPort || payload.DestinationPort != GovPort || payload.Version != GovVersion || payload.Encoding != GovEncoding {
		return 0, 0, "not an epoch notice payload"
	}
	e, named, ok := ParseEpochNotice(payload.Value)
	switch {
	case !ok:
		return 0, 0, "a malformed epoch notice"
	case named != source:
		return 0, 0, "the notice names " + named + ", not " + source + ", the client it came from"
	case g.epoch != 0 && e == g.epoch && client == epochClient(g):
		return e, StatusDuplicate, "" // the switch happened already: acknowledged again
	}
	if g.epoch == 0 || e <= g.epoch || e-g.epoch > maxNoticeSteps {
		return 0, 0, "the notice is of epoch " + strconv.FormatUint(uint64(e), 10) + ", not one of the next " + strconv.Itoa(maxNoticeSteps) + " after " + strconv.FormatUint(uint64(g.epoch), 10)
	}
	// Epoch current + k goes over a client reached from the epoch's through
	// exactly k expected transitions: Ethereum raised its epoch once per
	// kind 10 or recovery it executed, and sent a notice over each step's
	// new client. A later notice moves the epoch past the steps in between,
	// whose notices may never come (a client that failed meanwhile). The
	// next step (k = 1) is checked here, among at most maxExpected edges; a
	// later one is recorded as proven, and applied by anyone who names its
	// path (ApplyEpochNotice), checked in O(k): no search of the expected
	// graph, however it branches, ever refuses an authentic notice.
	k := int(e - g.epoch)
	if k > 1 {
		if !g.approvedLocal.Has(client) {
			return 0, 0, client + " is no client approved to carry a governance epoch"
		}
		g.proven.Set(provenKey(e, client), &provenNotice{source: source, gen: core.ClientTrustGeneration(client)})
		chain.Emit("GovNotice", "route", g.key, "client", client, "epoch", strconv.FormatUint(uint64(e), 10), "status", "proven")
		return 0, 0, "epoch " + strconv.FormatUint(uint64(e), 10) + " is " + strconv.Itoa(k) + " steps on: recorded as proven, applied by ApplyEpochNotice with its path"
	}
	found := false
	for _, x := range expectedOf(g, core.CounterpartyClientID(epochClient(g))) {
		if x.active && x.to == source && x.local == client {
			found = true
		}
	}
	if !found {
		return 0, 0, "epoch " + strconv.FormatUint(uint64(e), 10) + " is expected over no transition to " + source + " carried by " + client + " from " + core.CounterpartyClientID(epochClient(g))
	}
	switchEpoch(cur, g, e, client, nil)
	return e, StatusRecorded, ""
}

// switchEpoch opens epoch e over client and retires for governance the old
// epoch's client, for good when its route replacement executed here (it is
// retired for transfers already), otherwise for the gov port, its
// replacement retiring the rest. That is the only client a switch retires:
// the path's intermediate clients (supplied by whoever applied the notice,
// not proven to be Ethereum's) and every other client its pruning
// disconnects (on a branch it left behind, a cancelled recovery's say) is
// taken out of awaitingGov and kept off the graph, its gov port open and
// inert, as a purge keeps the clients it disconnects, since Ethereum may
// still reach it another way (expected again, its notice applies). Its work
// is bounded: two walks of the graph.
func switchEpoch(cur realm, g *routeGov, e uint32, client string, passed []string) {
	old := epochClient(g)
	_, before := retained(g)
	setEpoch(g, e, client)
	pruneUnreachable(g)
	_, after := retained(g)
	for c := range before {
		if !after[c] && g.awaitingGov.Has(c) {
			g.awaitingGov.Remove(c)
		}
	}
	// Only the old epoch client: the notice of a later epoch proves
	// Ethereum has moved past it. The path's intermediate clients are named
	// by whoever applied the notice, not proven passed (another path to the
	// same client may be the one Ethereum took), so they are kept off the
	// graph like every client the pruning disconnects. Never the client
	// just adopted (the path is simple; this guards it).
	if old != client {
		retireForGov(cur, old)
		g.awaitingGov.Remove(old)
	}
	for _, c := range passed {
		g.awaitingGov.Remove(c)
	}
}

// PruneGovRetirements retires for governance up to n (1 to 64) of the gno
// clients a route replacement retired for transfers while they were on an
// expected path of the governance epoch, once they no longer are: anyone may
// call it. A safety net only: nothing leaves a client here once no path
// reaches it (a removal or a release leaves a tombstone that keeps it
// reachable; a switch and a purge take the clients they disconnect out of
// awaitingGov), and a switch retires the old epoch client itself, so a
// prune retires nothing a switch did not. A client on a path, or one whose paths cannot be told within the
// search's bounds, is kept for a later call. Each call visits n clients from
// where the last one stopped, wrapping round at the end, so a client kept
// never holds back those after it. It returns how many it retired.
func PruneGovRetirements(cur realm, route string, n int) int {
	if n < 1 || n > 64 {
		panic("ibcgov: prune 1 to 64 clients a call")
	}
	g := mustEnrolledGov(route)
	// onExpectedPath, with the epoch client and the retained graph read
	// once: the walk changes neither.
	ec := epochClient(g)
	_, locals := retained(g)
	var done []string
	seen := 0
	last := ""
	stopped := g.awaitingGov.Iterate(after(g.govPruneAfter), "", func(c string, _ any) bool {
		if seen == n {
			return true
		}
		seen++
		last = c
		if g.epoch == 0 || c != ec && !locals[c] {
			done = append(done, c)
		}
		return false
	})
	if !stopped {
		last = "" // the walk reached the end: the next starts over
	}
	g.govPruneAfter = last
	for _, c := range done {
		g.awaitingGov.Remove(c)
		retireForGov(cur, c)
	}
	return len(done)
}

// AwaitingGovRetirement is how many clients of route wait for
// PruneGovRetirements.
func AwaitingGovRetirement(route string) int {
	if g := chanOf(route); g != nil {
		return g.awaitingGov.Size()
	}
	return 0
}

// provenNotice is an epoch notice the core proved over a local client: the
// router client it came from, and the local client's trust generation then.
type provenNotice struct {
	source string
	gen    uint64
}

func provenKey(e uint32, client string) string { return epochKey(e) + "|" + client }

// applicable reports whether the notice of epoch e recorded as proven
// over client from the router client source may still be applied: its
// epoch past the current and within maxNoticeSteps, and the client still
// vouching for it (Active, not retired for the gov port, at the trust
// generation it was proven under), as ApplyEpochNotice requires; the path
// it needs is checked by the caller.
func applicable(g *routeGov, e uint32, client, source string) bool {
	if e <= g.epoch || e-g.epoch > maxNoticeSteps {
		return false
	}
	v := g.proven.Get(provenKey(e, client))
	if v == nil {
		return false
	}
	pn := v.(*provenNotice)
	return pn.source == source && core.ClientStatus(client) == "Active" && !core.IsClientRetiredFor(client, GovPort) && core.ClientTrustGeneration(client) == pn.gen
}

// pinnedBy is a client over which a notice recorded as proven may still be
// applied along a path that uses the transition from → to over local, or
// "": a path of active transitions, or (all, for a purge) one that may also
// take live and tombstoned transitions an approval could make active. ApplyEpochNotice needs a path of exactly e - current active
// transitions from the epoch client's router counterparty, ending at the
// notice's source over its client, so only a transition on such a path is
// pinned: one at step i of it leaves from a router client reached in exactly
// i - 1 steps, and either is the last step (to the source, over the notice's
// client) or leads on, in exactly the steps left, to that last step. The
// graph is acyclic (checkExpect), so every such walk of exact length is a
// simple path, the only kind ApplyEpochNotice accepts. Every
// recorded notice is read, not only the highest per client. Bounded: the
// graph holds at most maxLive edges and a path at most maxNoticeSteps
// steps, so each walk is at most 64 layers of 64 edges, and each notice
// looked up is a distinct (epoch, client) pair, deduplicated first.
func pinnedBy(g *routeGov, from, to, local string, all bool) string {
	// The transitions a path may take: active ones only, or (all) every
	// live one and every tombstone, which an approval could make active.
	// Read once a router client: the graph does not change during the call.
	memo := map[string][]expEdge{}
	outs := func(c string) []expEdge {
		if out, ok := memo[c]; ok {
			return out
		}
		var out []expEdge
		for _, x := range expectedOf(g, c) {
			if x.active || all {
				out = append(out, x)
			}
		}
		if all {
			for _, t := range tombsOf(g, c) {
				out = append(out, expEdge{to: t.to, local: t.local})
			}
		}
		memo[c] = out
		return out
	}
	// The steps i - 1 (0 to 63) in which from is reached exactly.
	var at []int
	front := map[string]bool{core.CounterpartyClientID(epochClient(g)): true}
	for d := 0; d < maxNoticeSteps && len(front) > 0; d++ {
		if front[from] {
			at = append(at, d)
		}
		next := map[string]bool{}
		for c := range front {
			for _, x := range outs(c) {
				next[x.to] = true
			}
		}
		front = next
	}
	if len(at) == 0 {
		return ""
	}
	type want struct {
		e              uint32
		client, source string
	}
	seen := map[want]bool{}
	var wants []want
	add := func(steps int, client, source string) {
		if steps > maxNoticeSteps {
			return
		}
		w := want{g.epoch + uint32(steps), client, source}
		if !seen[w] {
			seen[w] = true
			wants = append(wants, w)
		}
	}
	// The transition itself as the last step: k = d + 1.
	for _, d := range at {
		add(d+1, local, to)
	}
	// The last steps reached from to, j steps after the transition: k = d +
	// 1 + j + 1.
	front = map[string]bool{to: true}
	for j := 0; at[0]+j+2 <= maxNoticeSteps && len(front) > 0; j++ {
		next := map[string]bool{}
		for c := range front {
			for _, x := range outs(c) {
				next[x.to] = true
				for _, d := range at {
					add(d+j+2, x.local, x.to)
				}
			}
		}
		front = next
	}
	for _, w := range wants {
		if applicable(g, w.e, w.client, w.source) {
			return w.client
		}
	}
	return ""
}

// ApplyEpochNotice applies an epoch notice of epoch e that the core proved
// over client (OnRecvPacket recorded it, being more than one step on), along
// path, the k = e - current expected transitions from the epoch client's
// router counterparty, as comma-separated "routerClient/localClient" pairs
// ending with the notice's source and client: each must be a recorded
// expected transition with its local binding. Anyone may call it; it is
// checked in O(k), k at most maxNoticeSteps, 64 (ADR pr6375 §7.12). The
// route is client's (ADR 0007 §2): every step of path is that route's.
func ApplyEpochNotice(cur realm, e uint32, client, path string) {
	g := routeOfClient(client)
	if g == nil || !g.enrolled {
		panic("ibcgov: " + client + " is no client of an enrolled route")
	}
	v := g.proven.Get(provenKey(e, client))
	if v == nil {
		panic("ibcgov: no epoch notice of epoch " + strconv.FormatUint(uint64(e), 10) + " was proven over " + client)
	}
	pn := v.(*provenNotice)
	source := pn.source
	// The proof holds while the client that verified it does: Active, not
	// retired, and at the trust generation it was proven under (no freeze,
	// recovery, upgrade or migration since). Otherwise a freshly proven
	// notice is needed.
	switch {
	case core.ClientStatus(client) != "Active":
		panic("ibcgov: " + client + " is " + core.ClientStatus(client) + ": relay the notice again once it is Active")
	case core.IsClientRetiredFor(client, GovPort):
		panic("ibcgov: " + client + " is retired")
	case core.ClientTrustGeneration(client) != pn.gen:
		panic("ibcgov: " + client + "'s trust generation changed since the notice was proven: relay it again")
	}
	if g.epoch == 0 || e <= g.epoch || e-g.epoch > maxNoticeSteps {
		panic("ibcgov: epoch " + strconv.FormatUint(uint64(e), 10) + " is not one of the next " + strconv.Itoa(maxNoticeSteps) + " after " + strconv.FormatUint(uint64(g.epoch), 10))
	}
	steps := splitList(path)
	if len(steps) != int(e-g.epoch) {
		panic("ibcgov: the path names " + strconv.Itoa(len(steps)) + " transitions, not " + strconv.FormatUint(uint64(e-g.epoch), 10))
	}
	prev := core.CounterpartyClientID(epochClient(g))
	var to, local string
	var passed []string
	// A simple path: no router client or local client twice, the epoch's
	// own included (the graph admits no cycle, so this only guards it).
	seenRouter := map[string]bool{prev: true}
	seenLocal := map[string]bool{epochClient(g): true}
	for i, st := range steps {
		j := strings.Index(st, "/")
		if j < 0 {
			panic("ibcgov: a step is routerClient/localClient, not " + st)
		}
		to, local = st[:j], st[j+1:]
		if seenRouter[to] || seenLocal[local] {
			panic("ibcgov: step " + strconv.Itoa(i+1) + " repeats a client of the path: " + st)
		}
		seenRouter[to], seenLocal[local] = true, true
		found := false
		for _, x := range expectedOf(g, prev) {
			if x.active && x.to == to && x.local == local {
				found = true
			}
		}
		if !found {
			panic("ibcgov: step " + strconv.Itoa(i+1) + ", " + prev + " -> " + to + " over " + local + ", is no expected transition")
		}
		if i < len(steps)-1 {
			passed = append(passed, local)
		}
		prev = to
	}
	if to != source || local != client {
		panic("ibcgov: the path ends at " + to + " over " + local + ", not the notice's " + source + " over " + client)
	}
	g.proven.Remove(provenKey(e, client))
	switchEpoch(cur, g, e, client, passed)
	chain.Emit("GovNotice", "route", g.key, "client", client, "epoch", strconv.FormatUint(uint64(e), 10), "status", "applied")
}

// retireForGov retires the gno client c for governance: for good if a route
// replacement retired it for transfers, otherwise for the gov port.
func retireForGov(cur realm, c string) {
	rd := transfer.Routes()
	switch {
	case core.IsClientRetired(c):
	case rd != nil && rd.RetiredRouteOf(c) != "":
		core.RetireClient(cross(cur), c)
	case !core.IsClientRetiredFor(c, GovPort):
		core.RetireClientPort(cross(cur), c, GovPort)
	}
}

// ownDispatch is the dispatch a packet's payload carries, if it is ours.
func ownDispatch(g *routeGov, payload types.Payload) *dispatch {
	e, seq, _, _, ok := ParseEnvelope(payload.Value)
	if !ok {
		return nil
	}
	d := dispatchOf(g, e, seq)
	if d == nil || !bytes.Equal(d.body, payload.Value) {
		return nil
	}
	return d
}

// OnAcknowledgementPacket reads IBCAdmin's answer. It never fails: an
// acknowledgement this realm cannot use leaves the decision re-dispatchable,
// and re-sending identical bytes is always safe.
func (a *App) OnAcknowledgementPacket(cur realm, sourceClient, destinationClient string, sequence uint64, acknowledgement []byte, payload types.Payload) error {
	assertCoreCaller(cur)
	// The route is the sending client's (ADR 0007 §2).
	g := routeOfClient(sourceClient)
	if g == nil {
		return nil
	}
	d := ownDispatch(g, payload)
	if d == nil {
		return nil
	}
	if d.transport == sequence {
		d.inFlight = false
	}
	current := d.epoch == g.epoch
	if bytes.Equal(acknowledgement, types.UniversalErrorAcknowledgement()) {
		d.redispatch = current
		d.event = "error acknowledgement"
		if !current {
			d.event += " of a past epoch"
		}
		chain.Emit("GovAck", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq), "status", "error")
		return nil
	}
	e, seq, status, redispatch, ok := ParseAck(acknowledgement)
	if !ok || e != d.epoch || seq != d.seq {
		d.redispatch = current
		d.event = "malformed acknowledgement"
		chain.Emit("GovAck", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq), "status", "malformed")
		return nil
	}
	// Recorded, spent, cancelled or a duplicate of a recorded decision:
	// IBCAdmin's last recorded number reached seq (buffered and a duplicate
	// of a buffered one say nothing of it).
	if status == StatusRecorded || status == StatusSpent || status == StatusCancelled || status == StatusDuplicateRecorded {
		if rec := epochRecOf(g, d.epoch); rec != nil && seq > rec.head {
			rec.head = seq
		}
	}
	// A cancellation is final: no later answer changes it (nothing is sent
	// again, Redispatch refuses it; a stray answer only notes itself).
	if d.status == StatusCancelled {
		d.redispatch = false
		d.event = "acknowledged: " + statusWord(status) + " after the cancellation, which stands"
		chain.Emit("GovAck", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq), "status", statusWord(status))
		return nil
	}
	// Cancelled on Ethereum: by a kind 1 of this realm, or burned, by one
	// this realm never sent (a forged packet), for Rebind. It may follow
	// any earlier answer: a decision acknowledged recorded or buffered is
	// cancelled later (at execution, or when a drain records it), which
	// only a re-send reports.
	if status == StatusCancelled {
		d.status, d.redispatch = status, false
		d.burned = !cancelledHere(g, d.epoch, d.seq)
		word := "cancelled"
		d.event = "acknowledged: cancelled by a cancel of this realm"
		if d.burned {
			word = "burned"
			d.event = "acknowledged: cancelled, burned (no cancel of this realm names it): Rebind"
		}
		chain.Emit("GovAck", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq), "status", word)
		return nil
	}
	// A duplicate answering a re-send of a decision already acknowledged
	// otherwise changes nothing: the earlier status stands.
	// A duplicate of a recorded decision: one acknowledged recorded, spent
	// or in conflict keeps that status, as for 3; one only buffered,
	// duplicate or unanswered so far now reads recorded.
	if status == StatusDuplicateRecorded {
		d.redispatch = current && redispatch
		switch d.status {
		case StatusRecorded, StatusSpent, StatusConflict:
			d.event = "acknowledged: duplicate of a decision " + statusWord(d.status) + ", recorded there"
		default:
			d.status = StatusRecorded
			d.event = "acknowledged: recorded (a duplicate of a recorded decision)"
		}
		chain.Emit("GovAck", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq), "status", statusWord(status))
		return nil
	}
	if status == StatusDuplicate && d.status != 0 && d.status != StatusDuplicate {
		d.redispatch = current && redispatch
		d.event = "acknowledged: duplicate of a decision " + statusWord(d.status)
		chain.Emit("GovAck", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq), "status", statusWord(status))
		return nil
	}
	d.status = status
	// redispatch = 1 means: send the same bytes again, whatever the status
	// (a cancel beyond IBCAdmin's window is acknowledged buffered with it).
	d.redispatch = current && redispatch
	d.event = "acknowledged: " + statusWord(d.status)
	if redispatch {
		d.event += ", redispatch"
	}
	chain.Emit("GovAck", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq), "status", statusWord(d.status))
	return nil
}

// OnTimeoutPacket makes a decision of the current epoch re-dispatchable.
func (a *App) OnTimeoutPacket(cur realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) error {
	assertCoreCaller(cur)
	g := routeOfClient(sourceClient)
	if g == nil {
		return nil
	}
	d := ownDispatch(g, payload)
	if d == nil {
		return nil
	}
	if d.transport == sequence {
		d.inFlight = false
	}
	d.redispatch = d.epoch == g.epoch && d.status != StatusCancelled
	d.event = "timed out"
	chain.Emit("GovTimeout", "route", g.key, "epoch", strconv.FormatUint(uint64(d.epoch), 10), "seq", u64s(d.seq))
	return nil
}

// ParseAck reads IBCAdmin's app acknowledgement
// epoch u32 ‖ seq u64 ‖ status u8 ‖ redispatch u8 (big-endian, 14 bytes);
// ok is false for any other length, a status outside 1–7 or a redispatch byte
// other than 0 or 1.
func ParseAck(b []byte) (e uint32, seq uint64, status uint8, redispatch bool, ok bool) {
	if len(b) != ackLen || b[12] < StatusRecorded || b[12] > StatusDuplicateRecorded || b[13] > 1 {
		return 0, 0, 0, false, false
	}
	return binary.BigEndian.Uint32(b[0:4]), binary.BigEndian.Uint64(b[4:12]), b[12], b[13] == 1, true
}

func statusWord(s uint8) string {
	switch s {
	case StatusRecorded:
		return "recorded"
	case StatusBuffered:
		return "buffered"
	case StatusDuplicate:
		return "duplicate"
	case StatusConflict:
		return "conflict"
	case StatusSpent:
		return "spent"
	case StatusCancelled:
		return "cancelled"
	case StatusDuplicateRecorded:
		return "duplicate of a recorded decision"
	}
	return "none"
}

// --------------------------------------------------- Ethereum-bound kinds

// ethParams is an Ethereum-bound decision: dispatched at once, its delay
// runs in IBCAdmin (ADR pr6375 §6.6).
type ethParams struct {
	route  string // the route whose IBCAdmin it goes to
	kind   uint8
	params []byte
	epoch  uint32 // a cancel: the epoch whose numbers it names (0: any)
	// the router client the decision names, and the scope it must be in
	// (checkRouterClient), checked again here: an epoch switch between a
	// request and its recording moves the route's router client
	client string
	scope  int
	// the router clients the decision names on Ethereum (a kind 10's old
	// and new, a kind 6 op 1's new), entered in routerHistory when it is
	// dispatched
	names []string
	// a kind 10: the transition it makes Ethereum expect, recorded here
	// when it is dispatched (router client ids), and the local gno client
	// approved to carry the epoch over the new one
	from, to, local string
	// a kind 6 op 1: the gno client it pairs, which must authenticate the
	// route's identity when it is dispatched
	auth string
}

func (p *ethParams) apply(cur realm, t int64) (string, string) {
	g := enrolledGov(p.route)
	if g == nil {
		return "", "no route " + p.route
	}
	if p.epoch != 0 && p.epoch != g.epoch {
		return "", "the cancel names numbers of epoch " + strconv.FormatUint(uint64(p.epoch), 10) + ", which is past"
	}
	if refusal := checkRouterClient(g, p.client, p.scope); refusal != "" {
		return "", refusal
	}
	if p.auth != "" {
		if refusal := checkAuthenticates(g, p.auth); refusal != "" {
			return "", refusal
		}
	}
	if p.to != "" {
		if refusal := checkExpect(g, p.from, p.to, p.local); refusal != "" {
			return "", refusal
		}
	}
	seq, refusal := bind(cur, g, ledger.Last(), p.kind, p.params)
	if refusal != "" {
		return "", refusal
	}
	for _, id := range p.names {
		g.routerHistory.Set(id, true)
	}
	note := "dispatched as epoch " + strconv.FormatUint(uint64(g.epoch), 10) + " seq " + u64s(seq)
	if p.to != "" {
		// The packet goes at once; approving the local client to carry the
		// epoch loosens, so the expectation is a decision of its own that
		// waits 7 days and that a hold defers, as for an emergency recovery
		// (NewExpectRecoveryRequest). A notice over it before then is
		// refused, and IBCAdmin sends it again.
		text := "expect route " + g.key + "'s governance epoch to move from " + p.from + " to " + p.to + ", carried here by " + p.local + " (kind 10)"
		ep := &expectParams{route: g.key, from: p.from, to: p.to, local: p.local}
		d := decide(cur, "expect transition", text, ep, t, t, true, routeScope(g.key, p.local))
		if d.Spent {
			return note + "; its expectation was spent at once (" + d.Note + ")", ""
		}
		ep.owner = d.ID
		ep.gen = intend(g, p.from, p.to, p.local, d.ID)
		note += "; its transition is expected from decision " + itoa(d.ID)
	}
	return note, ""
}

func ethRequest(cur realm, g *routeGov, name string, kind uint8, text string, params []byte) Request {
	return ethRequestIn(cur, g, name, kind, text, params, 0)
}

func ethRequestIn(cur realm, g *routeGov, name string, kind uint8, text string, params []byte, bound uint32) Request {
	return ethRequestP(cur, g, name, text, &ethParams{kind: kind, params: params, epoch: bound})
}

// ethRouteParams is the parameters of a decision naming the router client
// clientID in scope, checked now (a refusal panics) and again when the
// decision is recorded; the builder adds the encoded params.
func ethRouteParams(g *routeGov, kind uint8, clientID string, scope int) *ethParams {
	mustEthClientID(clientID)
	if refusal := checkRouterClient(g, clientID, scope); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	return &ethParams{kind: kind, client: clientID, scope: scope}
}

// ethRequestP is route g's Ethereum-bound request: dispatched over g's
// governance channel, to g's IBCAdmin only. claims are the gno clients it
// names for the route (a kind 6 op 1's counterparty).
func ethRequestP(cur realm, g *routeGov, name, text string, p *ethParams, claims ...string) Request {
	p.route = g.key
	kind, params := p.kind, p.params
	if epochRecOf(g, g.epoch) == nil {
		panic("ibcgov: route " + g.key + "'s governance channel is not bound")
	}
	if envelopeHeader+len(params) > MaxEnvelope {
		panic("ibcgov: the envelope would be " + strconv.Itoa(envelopeHeader+len(params)) + " bytes, above " + strconv.Itoa(MaxEnvelope))
	}
	// Checked again when it is recorded (bind), which spends it then.
	if refusal := checkAhead(g, kind); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	text = "route " + g.key + ", ethereum kind " + strconv.Itoa(int(kind)) + " (" + name + "): " + text
	sc := routeScope(g.key, claims...)
	return propose(cur, "eth "+name, text, func(cur realm, made, t int64) {
		decide(cur, "eth "+name, text, p, made, t, false, sc)
	})
}

func mustEthAddr(s string) [20]byte {
	a, err := ethaddr.Parse(s)
	if err != nil {
		panic("ibcgov: " + err.Error())
	}
	return [20]byte(a)
}

// mustEthClientID is a client id of the Ethereum router: one it generated
// ("client-N") or a custom id (types.IsValidRouterClientID), not an SDK id.
func mustEthClientID(s string) string {
	if !types.IsValidRouterClientID(s) {
		panic("ibcgov: not an Ethereum router client id: " + s)
	}
	return s
}

// The scope a decision's router client id must be in. A clientId on the
// wire is the Ethereum router's, never this chain's (ADR pr6375 §5.4), and
// this chain knows the pairing: the counterparty the core registered for
// each of its Ethereum clients. A decision naming this chain's own client
// of the route, which the router's grammar admits, would be recorded on
// Ethereum under a route key nothing uses, so every id is checked against
// the pairing, when the request is built and when it is recorded.
const (
	noRouterClient = iota
	// currentRouterClient is the router's current client of the route:
	// the epoch client's counterparty, which the binding and every epoch
	// notice since established. Ethereum keys the route by it, and an
	// epoch switch abandons the decisions of the epoch before, so no other
	// id names the route (kinds 2, 4, 5, 11, 13).
	currentRouterClient
	// routeRouterClient is a router client of the route, current or
	// retired: what a kind 12 settles. Every one this chain has a record
	// of: those governance named (routerHistory), and the counterparties
	// of the transfer route's current and replaced clients here. Ethereum
	// refuses one it has not retired, which this chain cannot always tell,
	// as its own replacement and the notice of Ethereum's may lag either
	// way, and a notice proves the client it came from, not the path to
	// it.
	routeRouterClient
	// knownRouterClient is any router client this realm pairs with a
	// governed client of this chain: the route's (a client a kind 6 op 1
	// added among them, from its dispatch), and every successor an
	// expected transition or tombstone names (kind 6 op 2).
	knownRouterClient
)

// epochRouterClient is the Ethereum router's current client of the route
// the governance channel serves.
func epochRouterClient(g *routeGov) string { return core.CounterpartyClientID(epochClient(g)) }

// routeRouterClients is every router client of the route this chain has a
// record of (routeRouterClient): the governance epoch's history, then the
// counterparties of the transfer route's current and replaced clients.
func routeRouterClients(g *routeGov) []string {
	var ids []string
	g.routerHistory.Iterate("", "", func(id string, _ any) bool {
		ids = append(ids, id)
		return false
	})
	// The route's own transfer clients only: another route's router
	// clients may carry the same ids (ADR 0007 §2).
	rd := view()
	for _, c := range append([]string{rd.Client(g.key)}, rd.Replaced(g.key)...) {
		if cp := core.CounterpartyClientID(c); cp != "" && !contains(ids, cp) {
			ids = append(ids, cp)
		}
	}
	return ids
}

// knownRouterClients is every router client this realm pairs with a
// governed client of this chain (knownRouterClient).
func knownRouterClients(g *routeGov) []string {
	ids := routeRouterClients(g)
	remotes, _ := retained(g)
	for id := range remotes {
		if !contains(ids, id) {
			ids = append(ids, id)
		}
	}
	return ids
}

// checkRouterClient is why clientID cannot name a router client in scope,
// or "": a client of this chain named in its place is told the router
// client it is paired with, the id that was meant.
func checkRouterClient(g *routeGov, clientID string, scope int) string {
	if scope == noRouterClient {
		return ""
	}
	if g.epoch == 0 {
		return "route " + g.key + "'s governance channel is not bound"
	}
	var ids []string
	var what string
	switch scope {
	case currentRouterClient:
		ids, what = []string{epochRouterClient(g)}, "the Ethereum router's current client of the route, "
	case routeRouterClient:
		ids, what = routeRouterClients(g), "an Ethereum router client of the route, current or retired: "
	default:
		ids, what = knownRouterClients(g), "an Ethereum router client this realm pairs with a client of this chain: "
	}
	if contains(ids, clientID) {
		return ""
	}
	return clientID + " is not " + what + strings.Join(ids, ", ") + gnoClientHint(clientID)
}

// gnoClientHint names, after a refusal of id as a router client id, the
// router client it is paired with when it is a client of this chain: the
// mistake these checks catch is naming this chain's client of the route
// where the router's goes.
func gnoClientHint(id string) string {
	if core.ClientType(id) == "" {
		return ""
	}
	if cp := core.CounterpartyClientID(id); cp != "" {
		return "; " + id + " is this chain's client, paired with " + cp
	}
	return "; " + id + " is this chain's client, with no counterparty registered"
}

// mustCustomEthClientID is a router client id that governance adds (kind 6
// op 1, and kind 10's new client): eureka's router takes only a valid custom
// id there (IBCIdentifiers.validateCustomIBCIdentifier: 4 to 128 characters
// of its alphabet, not starting with "client-" or "channel-"), so any other
// decision would only be spent on Ethereum.
func mustCustomEthClientID(s string) string {
	if !types.IsValidCustomClientID(s) {
		panic("ibcgov: a router client id added by governance is a custom id: 4 to 128 characters of a-z A-Z 0-9 . _ + - # [ ] < >, not starting with client- or channel-: " + s)
	}
	return s
}

func mustHash(s string) [32]byte {
	b, err := hex.DecodeString(strings.TrimPrefix(s, "0x"))
	if err != nil || len(b) != 32 {
		panic("ibcgov: not a 32-byte hash in hex: " + s)
	}
	var h [32]byte
	copy(h[:], b)
	return h
}

func mustHexBytes(s string) []byte {
	b, err := hex.DecodeString(strings.TrimPrefix(s, "0x"))
	if err != nil {
		panic("ibcgov: not hex: " + s)
	}
	return b
}

// mustUint256 reads an amount of an Ethereum-bound decision, in Ethereum's
// base units: a canonical decimal (govop.IsAmount: no sign, no leading zero,
// at most 78 digits), as every ibcgov builder takes amounts (ADR pr6375
// §5.5), and at most 2^256 - 1.
func mustUint256(name, s string) abi.Value {
	if !govop.IsAmount(s) {
		panic("ibcgov: " + name + ": " + strconv.Quote(s) + " is not a canonical decimal")
	}
	v, err := abi.Uint256Decimal(s)
	if err != nil {
		panic("ibcgov: " + name + ": " + err.Error())
	}
	return v
}

func ethAddrText(a [20]byte) string { return ethaddr.Address(a).String() }

// NewEthCancelRequest (kind 1) cancels Ethereum-bound decisions of the
// current epoch: ranges is a comma-separated list of "from-to" (inclusive,
// at most 14, what the 1024-byte envelope holds), each within the numbers
// already dispatched. IBCAdmin applies
// it at recording, whatever its own seq. It is spent if a route replacement
// opens another epoch before it is recorded.
func NewEthCancelRequest(cur realm, route, ranges string) Request {
	g := mustEnrolledGov(route)
	items := splitList(ranges)
	if len(items) == 0 || len(items) > maxCancelRanges {
		panic("ibcgov: name 1 to " + strconv.Itoa(maxCancelRanges) + " ranges: no more fit the 1024-byte envelope")
	}
	last := lastSeq(g, g.epoch)
	var vals []abi.Value
	for _, it := range items {
		i := strings.Index(it, "-")
		from, to := it, it
		if i >= 0 {
			from, to = it[:i], it[i+1:]
		}
		f, err1 := strconv.ParseUint(from, 10, 64)
		hi, err2 := strconv.ParseUint(to, 10, 64)
		if err1 != nil || err2 != nil || f < 1 || hi < f || hi > last {
			panic("ibcgov: not a range of dispatched numbers (1-" + u64s(last) + "): " + it)
		}
		vals = append(vals, abi.Tuple(abi.Uint64(f), abi.Uint64(hi)))
	}
	return ethRequestIn(cur, g, "cancel", KindCancel, "cancel "+strings.Join(items, ",")+" of epoch "+strconv.FormatUint(uint64(g.epoch), 10),
		abi.Encode(abi.Array(vals...)), g.epoch)
}

// NewEthUnpauseRequest (kind 2) unpauses an object on Ethereum after 24 hours
// there: object 1 is the transfer route, named by its router client
// clientID (currentRouterClient), object 2 IBCAdmin itself (clientID
// empty).
func NewEthUnpauseRequest(cur realm, route string, object int, clientID string) Request {
	g := mustEnrolledGov(route)
	var p *ethParams
	switch object {
	case 1:
		p = ethRouteParams(g, KindUnpause, clientID, currentRouterClient)
	case 2:
		if clientID != "" {
			panic("ibcgov: object 2 (IBCAdmin) names no client")
		}
		p = &ethParams{kind: KindUnpause}
	default:
		panic("ibcgov: object 1 (a transfer route) or 2 (IBCAdmin)")
	}
	p.params = abi.Encode(abi.Uint64(uint64(object)), abi.String(clientID))
	return ethRequestP(cur, g, "unpause", "unpause object "+strconv.Itoa(object)+" "+clientID, p)
}

// NewEthSeatsRequest (kind 3) sets IBCAdmin's seats: changes is a
// comma-separated list of "seat:0xaddress" (seats 0–3 guardians, 4–5 watch
// keys; the zero address vacates), at most two guardian seats.
func NewEthSeatsRequest(cur realm, route, changes string) Request {
	g := mustEnrolledGov(route)
	items := splitList(changes)
	if len(items) == 0 || len(items) > maxEthSeatsPerCall {
		panic("ibcgov: name 1 to 6 seat changes")
	}
	seen := map[int]bool{}
	guardians := 0
	var vals []abi.Value
	var parts []string
	for _, it := range items {
		i := strings.Index(it, ":")
		if i < 0 {
			panic("ibcgov: a seat change is seat:address")
		}
		n, err := strconv.Atoi(it[:i])
		if err != nil || n < 0 || n >= SeatCount || seen[n] {
			panic("ibcgov: not a seat, or named twice: " + it[:i])
		}
		seen[n] = true
		if n < GuardianSeats {
			guardians++
		}
		a := mustEthAddr(strings.TrimSpace(it[i+1:]))
		vals = append(vals, abi.Tuple(abi.Uint64(uint64(n)), abi.Address(a)))
		parts = append(parts, strconv.Itoa(n)+"="+ethAddrText(a))
	}
	if guardians > maxEthGuardianSeats {
		panic("ibcgov: a decision changes at most two guardian seats")
	}
	return ethRequest(cur, g, "seats", KindSeats, "set seats "+strings.Join(parts, ","), abi.Encode(abi.Array(vals...)))
}

// NewEthLimitsRequest (kind 4) sets a token's limits on the route, named by
// its router client clientID (currentRouterClient): per-message maximum,
// day cap, refund cap, and for Ethereum-native tokens the send maximum and
// minimum (0 unset), in base units as decimal digits. The kind 4 also
// carries the token's shift, its unit on gno.land (ADR pr6375 §5.5), which
// this builder takes from the route's denom for the token
// (transfer.Routes().TokenShift), so Ethereum's transfer app refuses a send
// that is not a whole unit here: configure the denom on gno.land first. The
// first build fixes a denom's unit at its first configuration. IBCAdmin
// applies a pure tightening at recording (a coarser unit is one), anything
// else after 7 days.
func NewEthLimitsRequest(cur realm, route, clientID, token, maxPerMessage, dayCap, refundCap, sendMax, sendMin string) Request {
	g := mustEnrolledGov(route)
	p := ethRouteParams(g, KindLimits, clientID, currentRouterClient)
	tok := mustEthAddr(token)
	shift, ok := view().TokenShift(g.key, ethaddr.Address(tok).Lower())
	if !ok {
		panic("ibcgov: route " + g.key + " configures no denom for " + ethAddrText(tok) + " on gno.land: configure it first (its unit is the limits' shift)")
	}
	p.params = abi.Encode(abi.String(clientID), abi.Address(tok),
		mustUint256("maxPerMessage", maxPerMessage), mustUint256("dayCap", dayCap), mustUint256("refundCap", refundCap),
		mustUint256("sendMax", sendMax), mustUint256("sendMin", sendMin), abi.Uint64(uint64(shift)))
	text := "limits of " + ethAddrText(tok) + " on " + clientID + ": maxPerMessage=" + maxPerMessage + " dayCap=" + dayCap +
		" refundCap=" + refundCap + " sendMax=" + sendMax + " sendMin=" + sendMin + " shift=" + strconv.Itoa(shift)
	return ethRequestP(cur, g, "limits", text, p)
}

// NewEthVoucherRequest (kind 5) registers the GnoVoucher of a gno denom on
// the route, named by its router client clientID (currentRouterClient),
// pinned to its code hash (setCustomERC20). baseDenom is the denom as the
// transfer app puts it on the wire (isGnoWireDenom): a native denom, or a
// GRC20 alias; a realm-issued coin ("/gno.land/r/...:x") never travels and
// is refused.
func NewEthVoucherRequest(cur realm, route, clientID, baseDenom, voucher, codeHash string) Request {
	g := mustEnrolledGov(route)
	p := ethRouteParams(g, KindVoucher, clientID, currentRouterClient)
	if !isGnoWireDenom(baseDenom) {
		panic("ibcgov: not a gno.land denom the transfer app sends: " + baseDenom)
	}
	v, h := mustEthAddr(voucher), mustHash(codeHash)
	p.params = abi.Encode(abi.String(clientID), abi.String(baseDenom), abi.Address(v), abi.Bytes32(h))
	text := "voucher of " + baseDenom + " on " + clientID + ": " + ethAddrText(v) + " code hash " + hex.EncodeToString(h[:])
	return ethRequestP(cur, g, "voucher", text, p)
}

// NewEthClientRequest (kind 6) adds (op 1) or migrates (op 2) a router light
// client: clientID is the router's client id, counterpartyClientID the gno
// client it tracks (op 1), merklePrefix a comma-separated list of hex items,
// lightClient the contract and codeHash its code hash. Op 1 adds the custom
// id that the gno client is paired with (its registered counterparty); op
// 2 names a router client this realm pairs with a governed client
// (knownRouterClient).
func NewEthClientRequest(cur realm, route string, op int, clientID, counterpartyClientID, merklePrefix, lightClient, codeHash string) Request {
	g := mustEnrolledGov(route)
	var p *ethParams
	switch op {
	case 1:
		mustCustomEthClientID(clientID)
		if core.ClientType(counterpartyClientID) == "" {
			panic("ibcgov: the counterparty " + counterpartyClientID + " is not a gno client")
		}
		if cp := core.CounterpartyClientID(counterpartyClientID); cp != clientID {
			if cp == "" {
				cp = "no router client yet"
			}
			panic("ibcgov: the gno client " + counterpartyClientID + " is paired with " + cp + ", not " + clientID)
		}
		// The gno client must be the route's: it authenticates the route's
		// identity, and belongs to no other route (ADR 0007 §2), checked
		// again when the decision is recorded.
		if refusal := checkAuthenticates(g, counterpartyClientID); refusal != "" {
			panic("ibcgov: " + refusal)
		}
		if refusal := checkClaim(counterpartyClientID, g.key); refusal != "" {
			panic("ibcgov: " + refusal)
		}
		p = &ethParams{kind: KindClient, names: []string{clientID}, auth: counterpartyClientID}
	case 2:
		p = ethRouteParams(g, KindClient, clientID, knownRouterClient)
		if counterpartyClientID != "" {
			mustEthClientID(counterpartyClientID)
		}
	default:
		panic("ibcgov: op 1 (add) or 2 (migrate)")
	}
	var prefix []abi.Value
	var prefixText []string
	for _, item := range strings.Split(merklePrefix, ",") {
		b := mustHexBytes(strings.TrimSpace(item))
		prefix = append(prefix, abi.Bytes(b))
		prefixText = append(prefixText, hex.EncodeToString(b))
	}
	lc, h := mustEthAddr(lightClient), mustHash(codeHash)
	p.params = abi.Encode(abi.Uint64(uint64(op)), abi.String(clientID), abi.String(counterpartyClientID), abi.Array(prefix...), abi.Address(lc), abi.Bytes32(h))
	text := "client op " + strconv.Itoa(op) + " " + clientID + " counterparty " + counterpartyClientID + " prefix [" +
		strings.Join(prefixText, ",") + "] light client " + ethAddrText(lc) + " code hash " + hex.EncodeToString(h[:])
	if op == 1 {
		return ethRequestP(cur, g, "client", text, p, counterpartyClientID)
	}
	return ethRequestP(cur, g, "client", text, p)
}

// checkAuthenticates is why the gno client c cannot be named for route g,
// or "": it must authenticate the route's identity.
func checkAuthenticates(g *routeGov, c string) string {
	if got, _ := core.ClientRouteIdentity(c); got == "" || got != g.identity {
		return c + " authenticates " + quoteIdentity(got) + ", not route " + g.key + "'s " + quoteIdentity(g.identity)
	}
	return ""
}

// NewEthUpgradeRequest (kind 7) upgrades a proxy to an implementation pinned
// to its code hash, with an optional call (hex, may be empty).
func NewEthUpgradeRequest(cur realm, route, proxy, implementation, codeHash, call string) Request {
	g := mustEnrolledGov(route)
	p, im, h := mustEthAddr(proxy), mustEthAddr(implementation), mustHash(codeHash)
	c := []byte{}
	if call != "" {
		c = mustHexBytes(call)
	}
	text := "upgrade " + ethAddrText(p) + " to " + ethAddrText(im) + " code hash " + hex.EncodeToString(h[:]) + " call " + hex.EncodeToString(c)
	return ethRequest(cur, g, "upgrade", KindUpgrade, text, abi.Encode(abi.Address(p), abi.Address(im), abi.Bytes32(h), abi.Bytes(c)))
}

// NewEthRoleRequest (kind 8) grants or revokes a non-admin AccessManager role
// (the relayer allow-list). ADMIN_ROLE (0) and PUBLIC_ROLE are refused.
func NewEthRoleRequest(cur realm, route string, grant bool, roleID uint64, account string) Request {
	g := mustEnrolledGov(route)
	if roleID == adminRoleID || roleID == publicRoleID {
		panic("ibcgov: kind 8 never names ADMIN_ROLE or PUBLIC_ROLE")
	}
	a := mustEthAddr(account)
	verb := "revoke"
	if grant {
		verb = "grant"
	}
	return ethRequest(cur, g, "role", KindRole, verb+" role "+u64s(roleID)+" to "+ethAddrText(a),
		abi.Encode(abi.Bool(grant), abi.Uint64(roleID), abi.Address(a)))
}

// NewEthHandOverRequest (kind 9) swaps IBCAdmin's executor to exec, pinned to
// its code hash. It only moves the executor pin: any migration is the new
// executor's own, done afterwards through its own decisions. The migration
// call field stays on the wire, always empty: Ethereum spends a kind 9 that
// carries one at recording.
func NewEthHandOverRequest(cur realm, route, exec, codeHash string) Request {
	g := mustEnrolledGov(route)
	e, h := mustEthAddr(exec), mustHash(codeHash)
	text := "hand over to " + ethAddrText(e) + " code hash " + hex.EncodeToString(h[:])
	return ethRequest(cur, g, "hand-over", KindHandOver, text, abi.Encode(abi.Address(e), abi.Bytes32(h), abi.Bytes([]byte{})))
}

// NewEthRouteReplacementRequest (kind 10) retires and freezes the router
// client oldClientID, migrates its route to newClientID (a custom id added by
// kind 6 first) and opens IBCAdmin's next epoch over it. suspectFrom is the
// Ethereum block from which acknowledgements and timeouts processed through
// the old client are suspect (ADR pr6375 §5.4, §7.12): every send record
// processed at or after it must be settled by kind 12 before kind 13 reopens
// the route. localClientID is the gno.land Ethereum client approved to carry
// the governance epoch over newClientID once IBCAdmin's epoch notice
// arrives (Active, not retired, its counterparty newClientID, authenticating
// the governance route's identity, checked again when it is dispatched):
// the notice is accepted over that client only.
func NewEthRouteReplacementRequest(cur realm, route, oldClientID, newClientID string, suspectFrom uint64, localClientID string) Request {
	g := mustEnrolledGov(route)
	mustEthClientID(oldClientID)
	mustCustomEthClientID(newClientID)
	if oldClientID == newClientID {
		panic("ibcgov: the clients differ")
	}
	if refusal := checkExpect(g, oldClientID, newClientID, localClientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	return ethRequestP(cur, g, "route replacement", "replace route "+oldClientID+" by "+newClientID+" (carried here by "+localClientID+"), suspect from Ethereum block "+u64s(suspectFrom),
		&ethParams{kind: KindRouteReplace, params: abi.Encode(abi.String(oldClientID), abi.String(newClientID), abi.Uint64(suspectFrom)),
			names: []string{oldClientID, newClientID}, from: oldClientID, to: newClientID, local: localClientID})
}

// expectParams records an expected governance transition.
type expectParams struct {
	route           string
	from, to, local string
	owner           int64  // this expectation's decision, an owner of its intent
	gen             uint64 // the intent's generation it owns
}

func (p *expectParams) apply(cur realm, t int64) (string, string) {
	g := enrolledGov(p.route)
	if g == nil {
		return "", "no route " + p.route
	}
	// It applies only to its own intent, still pending: an epoch switch
	// that left the transition behind dropped it, and an approval of it is
	// then stale.
	if !ownsIntent(g, p.from, p.to, p.local, p.gen, p.owner) {
		disown(g, p.from, p.to, p.local, p.gen, p.owner)
		return "", "its intent is gone (an epoch switch left the transition behind, or it was released)"
	}
	if refusal := checkExpect(g, p.from, p.to, p.local); refusal != "" {
		release(g, p.from, p.to, p.local, p.gen, p.owner)
		return "", refusal
	}
	disown(g, p.from, p.to, p.local, p.gen, p.owner)
	expect(g, p.from, p.to, p.local)
	return "expect the governance epoch to move from " + p.from + " to " + p.to + " over " + p.local, ""
}

// removeParams removes an active expected transition.
type removeParams struct{ route, from, to, local string }

func (p *removeParams) apply(cur realm, t int64) (string, string) {
	g := enrolledGov(p.route)
	if g == nil {
		return "", "no route " + p.route
	}
	if refusal := checkRemove(g, p.from, p.to, p.local); refusal != "" {
		return "", refusal
	}
	entomb(g, p.from, p.to, p.local) // in its place: its client stays retained
	var kept []expEdge
	for _, x := range expectedOf(g, p.from) {
		if !(x.active && x.to == p.to && x.local == p.local) {
			kept = append(kept, x)
		}
	}
	setEdges(g, p.from, kept)
	g.liveEdges--
	chain.Emit("GovUnexpect", "route", g.key, "from", p.from, "to", p.to, "client", p.local)
	return "no longer expect the governance epoch to move from " + p.from + " to " + p.to + " over " + p.local, ""
}

// checkRemove is why the active transition from → to over local cannot be
// removed, or "": it must be active (a pending one goes with its
// expectations, cancelled), not lead to the epoch's own client, and lie on
// no path a notice recorded as proven may still be applied along (see
// pinnedBy: a notice its client no longer vouches for, or with no path of
// the length it needs through the transition, pins nothing). It needs no
// room: its tombstone takes its place in the joint budget.
func checkRemove(g *routeGov, from, to, local string) string {
	found := false
	for _, x := range expectedOf(g, from) {
		if x.active && x.to == to && x.local == local {
			found = true
		}
	}
	if !found {
		return "no active expected transition from " + from + " to " + to + " over " + local
	}
	if local == epochClient(g) {
		return local + " carries the governance epoch"
	}
	if c := pinnedBy(g, from, to, local, false); c != "" {
		return "a notice proven over " + c + " may need the transition: apply it or let it lapse first"
	}
	return ""
}

// retransmitParams authorizes one re-send of a conflicted dispatch.
type retransmitParams struct {
	route string
	e     uint32
	seq   uint64
}

// checkRetransmit is why dispatch (e, seq) cannot be authorized for a
// re-send after a conflict, once a kind 1 of this realm names it, or once
// it is acknowledged cancelled (status 6), or "".
func checkRetransmit(g *routeGov, e uint32, seq uint64) string {
	d := dispatchOf(g, e, seq)
	switch {
	case d == nil:
		return "no dispatched decision " + strconv.FormatUint(uint64(e), 10) + "/" + u64s(seq)
	case e != g.epoch:
		return "epoch " + strconv.FormatUint(uint64(e), 10) + " is past: its decisions are never sent again"
	case !needsRetransmit(g, d):
		return "decision " + u64s(seq) + " was not answered with a conflict that bars a re-send, nor cancelled, here or on Ethereum (" + d.event + ")"
	case grantStands(g, d):
		return "decision " + u64s(seq) + " is authorized for a re-send already"
	}
	return ""
}

func (p *retransmitParams) apply(cur realm, t int64) (string, string) {
	g := enrolledGov(p.route)
	if g == nil {
		return "", "no route " + p.route
	}
	if refusal := checkRetransmit(g, p.e, p.seq); refusal != "" {
		return "", refusal
	}
	d := dispatchOf(g, p.e, p.seq)
	d.retransmit, d.grantAt = true, lastSeq(g, p.e)
	d.event += "; one re-send authorized"
	return "authorize one re-send of epoch " + strconv.FormatUint(uint64(p.e), 10) + " seq " + u64s(p.seq) + ": anyone calls Redispatch", ""
}

// NewRetransmitRequest authorizes, at once, one re-send of dispatch (e,
// seq) of the current epoch whose re-send Redispatch otherwise refuses (ADR
// 0004: a deliberate addition to ADR pr6375 §5.4):
//
//   - one IBCAdmin answered with a conflict and no redispatch. Governance
//     decides it after checking on Ethereum that the conflict was
//     fabricated: IBCAdmin holds no decision at that seq, or holds these
//     very bytes, and emitted no Conflict for it;
//   - one a kind 1 of this realm names, whatever it was answered.
//     Governance decides it after checking on Ethereum that the number is
//     tombstoned (IBCAdmin.isTombstoned(e, seq)) or holds these very bytes:
//     a tombstone past IBCAdmin's horizon was ignored, and a delivery of a
//     decision IBCAdmin never held would record and execute it. The re-send
//     fills the number, recorded cancelled;
//   - one acknowledged cancelled (status 6), burned or cancelled here.
//     Governance decides it after reading IBCAdmin's state for the number:
//     a forged 6 on a decision that never reached IBCAdmin leaves the number
//     unfilled, and only its own bytes fill it. If Rebind copied it already,
//     the copy runs too unless governance cancels it.
//
// It is no loosening: the bytes are immutable and IBCAdmin deduplicates
// them, so the re-send records the decision if it was never delivered and
// is answered duplicate if it was. It is used up by one Redispatch; another
// needs another decision.
func NewRetransmitRequest(cur realm, route string, e uint32, seq uint64) Request {
	g := mustEnrolledGov(route)
	if refusal := checkRetransmit(g, e, seq); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	text := "authorize one re-send of route " + g.key + "'s governance dispatch, epoch " + strconv.FormatUint(uint64(e), 10) + " seq " + u64s(seq)
	sc := routeScope(g.key)
	return propose(cur, "retransmit", text, func(cur realm, made, t int64) {
		decide(cur, "retransmit", text, &retransmitParams{route: g.key, e: e, seq: seq}, made, t, false, sc)
	})
}

// purgeParams drops a tombstone.
type purgeParams struct{ route, from, to, local string }

// checkPurge is why the tombstone of the transition from → to over local
// cannot be purged, or "": it must exist, and lie on no path a notice
// recorded as proven may still be applied along once the transitions on it
// are approved again (pinnedBy through live and tombstoned transitions).
func checkPurge(g *routeGov, from, to, local string) string {
	if !g.tombstones.Has(tombKey(from, to, local)) {
		return "no tombstone of the transition from " + from + " to " + to + " over " + local
	}
	if c := pinnedBy(g, from, to, local, true); c != "" {
		return "a notice proven over " + c + " may need the transition: approve it again and apply the notice, or let it lapse first"
	}
	return ""
}

func (p *purgeParams) apply(cur realm, t int64) (string, string) {
	g := enrolledGov(p.route)
	if g == nil {
		return "", "no route " + p.route
	}
	if refusal := checkPurge(g, p.from, p.to, p.local); refusal != "" {
		return "", refusal
	}
	// A purge only frees capacity: it never makes a client retirable. The
	// clients it disconnects (no longer reachable, though no switch passed
	// them) leave awaitingGov, so no prune retires them: they stay as
	// clients kept off the graph, their gov port open and inert, retired for
	// governance only by a switch leaving them as its old epoch client. Bounded: two walks of at
	// most maxLive edges.
	_, before := retained(g)
	g.tombstones.Remove(tombKey(p.from, p.to, p.local))
	_, after := retained(g)
	for c := range before {
		if !after[c] && g.awaitingGov.Has(c) {
			g.awaitingGov.Remove(c)
		}
	}
	chain.Emit("GovPurge", "route", g.key, "from", p.from, "to", p.to, "client", p.local)
	return "purged the tombstone of the transition from " + p.from + " to " + p.to + " over " + p.local, ""
}

// NewPurgeTombstoneRequest drops, after 7 days (deferred by a hold), the
// tombstone a removed or released transition from the router client
// oldClientID to newClientID over the gno client localClientID left (ADR
// 0004: a deliberate addition), freeing its place in the joint budget of
// maxLive without an epoch switch. It frees capacity only: the local
// client, and those of the transitions beyond it, are no longer held by the
// graph, but none becomes retirable by it: they are kept off the graph,
// their gov port open and inert, until a switch passes them; if Ethereum did
// execute the transition, it must be expected again for its notice to apply.
// Refused, when built and when it applies, while a notice recorded as
// proven may still be applied along a path through it of the length it
// needs, its transitions approved again.
func NewPurgeTombstoneRequest(cur realm, route, oldClientID, newClientID, localClientID string) Request {
	g := mustEnrolledGov(route)
	if refusal := checkPurge(g, oldClientID, newClientID, localClientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	text := "purge the tombstone of route " + g.key + "'s transition from " + oldClientID + " to " + newClientID + " over " + localClientID
	sc := routeScope(g.key)
	return propose(cur, "purge tombstone", text, func(cur realm, made, t int64) {
		decide(cur, "purge tombstone", text, &purgeParams{route: g.key, from: oldClientID, to: newClientID, local: localClientID}, made, t, true, sc)
	})
}

// NewRemoveExpectationRequest removes, at once, the active expected
// transition from the router client oldClientID to newClientID over the gno
// client localClientID (ADR 0004: a deliberate addition to ADR pr6375
// §7.12). It tightens: it narrows what a notice may authorize, and frees its
// place among the old client's successors and the graph's 64, so
// governance can drop a transition Ethereum cancelled or never executed. A
// transition Ethereum did execute costs only liveness if removed: it is
// expected again through the 7-day expectation. Refused for the transition
// to the epoch's own client, and while a notice recorded as proven may still
// be applied along a path through it of exactly the steps the notice needs:
// a notice whose client is frozen, expired, recovered, converted or retired,
// whose epoch the current one reached, or with no such path through the
// transition, pins nothing.
func NewRemoveExpectationRequest(cur realm, route, oldClientID, newClientID, localClientID string) Request {
	g := mustEnrolledGov(route)
	if refusal := checkRemove(g, oldClientID, newClientID, localClientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	text := "remove route " + g.key + "'s expected transition from " + oldClientID + " to " + newClientID + " over " + localClientID
	sc := routeScope(g.key)
	return propose(cur, "remove expectation", text, func(cur realm, made, t int64) {
		decide(cur, "remove expectation", text, &removeParams{route: g.key, from: oldClientID, to: newClientID, local: localClientID}, made, t, false, sc)
	})
}

// NewExpectRecoveryRequest records, after 7 days, that Ethereum's emergency
// recovery is to move the governance epoch from the router client
// oldClientID to newClientID (ADR pr6375 §7.12): ibcgov dispatches no
// emergency recovery, so this decision is what lets the recovery's epoch
// notice be accepted, over localClientID only (checked as for a kind 10,
// and again when it executes). Approving a local verifier loosens, so it
// waits 7 days and a guardian hold defers it, within Ethereum's own 30-day
// recovery delay.
// An expectation never confirmed by a notice costs nothing; a router client
// has at most 4 expected successors.
func NewExpectRecoveryRequest(cur realm, route, oldClientID, newClientID, localClientID string) Request {
	g := mustEnrolledGov(route)
	mustEthClientID(oldClientID)
	mustCustomEthClientID(newClientID)
	if oldClientID == newClientID {
		panic("ibcgov: the clients differ")
	}
	if refusal := checkExpect(g, oldClientID, newClientID, localClientID); refusal != "" {
		panic("ibcgov: " + refusal)
	}
	text := "expect route " + g.key + "'s emergency recovery of " + oldClientID + " by " + newClientID + ", carried here by " + localClientID
	sc := routeScope(g.key, localClientID)
	return propose(cur, "expect recovery", text, func(cur realm, made, t int64) {
		// Fresh parameters for every recording: a Request governed twice
		// makes two decisions, each owning its own place in the intent.
		p := &expectParams{route: g.key, from: oldClientID, to: newClientID, local: localClientID}
		if refusal := sc.check(); refusal != "" {
			spendAtRecording("expect recovery", text, p, made, t, refusal, sc)
			return
		}
		// An intent from the recording on: it holds the successor's place
		// and keeps its clients open for governance.
		// Refused when recorded (the graph changed since the request was
		// built): a spent decision, no intent, so an approved proposal is
		// used up rather than left to execute again once room frees.
		if refusal := checkExpect(g, oldClientID, newClientID, localClientID); refusal != "" {
			spendAtRecording("expect recovery", text, p, made, t, refusal, sc)
			return
		}
		// Governance named both router clients, and the expectation is
		// recorded: a settlement may name them from now on, whatever becomes
		// of it. A request spent above adds nothing.
		g.routerHistory.Set(oldClientID, true)
		g.routerHistory.Set(newClientID, true)
		d := decide(cur, "expect recovery", text, p, made, t, true, sc)
		p.owner = d.ID
		p.gen = intend(g, oldClientID, newClientID, localClientID, d.ID)
	})
}

// NewEthRouteSettingsRequest (kind 11) sets the quarantine of the route,
// named by its router client clientID (currentRouterClient), after a
// validator-set transition, in seconds (0 disables it).
func NewEthRouteSettingsRequest(cur realm, route, clientID string, quarantineSeconds uint64) Request {
	g := mustEnrolledGov(route)
	p := ethRouteParams(g, KindRouteSettings, clientID, currentRouterClient)
	p.params = abi.Encode(abi.String(clientID), abi.Uint64(quarantineSeconds))
	return ethRequestP(cur, g, "route settings", "quarantine of "+clientID+": "+u64s(quarantineSeconds)+" s", p)
}

// NewEthSettleRequest (kind 12) applies a reconciliation's outcomes to the
// send records of clientId, the router client a route replacement retired
// (ADR pr6375 §5.4, §7.12; routeRouterClient): items is a comma-separated
// list of "sequence:action:amount" (amount in base units as decimal
// digits), at most 8, each sequence once:
//
//   - 1 a genuine refund: pay its remainder, amount exactly the entitlement
//     minus what was already refunded (a refund is never cut short), 0 for one
//     paid in full already, which only marks the record settled;
//   - 2 reject a queued refund none of which was paid, amount 0;
//   - 3 settled as delivered, no refund paid, amount 0;
//   - 4 a forged refund: the unpaid remainder is rejected and what was
//     already paid is recorded as a loss, atomically; amount is exactly what
//     was paid;
//   - 5 a forged receive: sequence is an inbound sequence on the retired
//     client, amount what its receive released or minted, booked as a loss
//     once.
//
// IBCAdmin applies it after 7 days; each send record is settled at most once.
func NewEthSettleRequest(cur realm, route, clientID, items string) Request {
	g := mustEnrolledGov(route)
	p := ethRouteParams(g, KindSettle, clientID, routeRouterClient)
	list := splitList(items)
	if len(list) == 0 || len(list) > maxSettleItems {
		panic("ibcgov: name 1 to " + strconv.Itoa(maxSettleItems) + " settlement items")
	}
	// A sequence is named once per direction: action 5 names an inbound
	// sequence, the others an outbound one, separate spaces.
	seen := map[string]bool{}
	var vals []abi.Value
	for _, it := range list {
		parts := strings.Split(it, ":")
		if len(parts) != 3 {
			panic("ibcgov: a settlement item is sequence:action:amount, not " + it)
		}
		seq, err1 := strconv.ParseUint(parts[0], 10, 64)
		action, err2 := strconv.ParseUint(parts[1], 10, 8)
		if err1 != nil || err2 != nil || seq == 0 || seen[settleItemKey(seq, action)] || action < 1 || action > 5 {
			panic("ibcgov: not a settlement item, or a sequence named twice in its direction: " + it)
		}
		amount := mustUint256("amount", parts[2])
		zero := strings.TrimLeft(parts[2], "0") == ""
		if ((action == 4 || action == 5) && zero) || ((action == 2 || action == 3) && !zero) {
			panic("ibcgov: a forged refund or receive names its positive amount, a rejection or a delivery 0: " + it)
		}
		seen[settleItemKey(seq, action)] = true
		vals = append(vals, abi.Tuple(abi.Uint64(seq), abi.Uint64(action), amount))
	}
	p.params = abi.Encode(abi.String(clientID), abi.Array(vals...))
	return ethRequestP(cur, g, "settle", "settle sends of "+clientID+": "+strings.Join(list, ","), p)
}

// NewEthReopenRequest (kind 13) reopens the route, named by its router
// client clientID (currentRouterClient), that a route replacement or the
// emergency recovery closed (ADR pr6375 §5.4). IBCAdmin applies it after 7
// days; Ethereum refuses it while any send record of the route's retired
// client ids is open, and records every loss not recapitalized as an
// accepted deficit.
func NewEthReopenRequest(cur realm, route, clientID string) Request {
	g := mustEnrolledGov(route)
	p := ethRouteParams(g, KindReopen, clientID, currentRouterClient)
	p.params = abi.Encode(abi.String(clientID))
	return ethRequestP(cur, g, "reopen", "reopen the route of "+clientID, p)
}

// NewEthDisableRecoveryRequest (kind 14) disables Ethereum's emergency
// recovery (ADR pr6375 §7.12) for good: IBCAdmin launches with it enabled,
// and this decision is the only way to turn it off; nothing turns it on
// again. clientID names the route's current router client
// (currentRouterClient), the client the decision travels over, which
// IBCAdmin checks against its epoch's. IBCAdmin applies it after 7 days,
// deferred by its flags and holds, and never while a recovery is open there:
// it waits for the guardians' cancellation, and an executed recovery's epoch
// switch abandons it, to be sent again in the new epoch. A second disable is
// spent there. This realm records its dispatch and acknowledgement status
// (DispatchState) like any Ethereum-bound decision, but keeps no
// authoritative disabled flag: Ethereum is (IBCAdmin.recoveryDisabled()),
// and a recovery expectation recorded afterwards (NewExpectRecoveryRequest)
// only waits for a notice that never comes.
//
// After it, a lost governance channel (the epoch client frozen or expired,
// a forged epoch switch, governance unable to reach Ethereum) has no repair
// but a decision Ethereum already holds: decide it only once the channel's
// clients are trusted to stay healthy without that backstop (ADR pr6375
// §13).
func NewEthDisableRecoveryRequest(cur realm, route, clientID string) Request {
	g := mustEnrolledGov(route)
	p := ethRouteParams(g, KindDisableRecovery, clientID, currentRouterClient)
	p.params = abi.Encode(abi.String(clientID))
	return ethRequestP(cur, g, "disable recovery", "disable Ethereum's emergency recovery for good (IBCAdmin, over "+clientID+")", p)
}

// isGnoWireDenom is the grammar of a gno.land denom as the transfer app puts
// it on the wire, which IBCAdmin's kind 5 must accept exactly
// (canonicalGnoDenom), at most 128 bytes:
//   - a native denom: [a-z][a-z0-9]{2,15} (e.g. ugnot);
//   - a GRC20 alias, the grc20reg key "<realm path>[.<slug>]" with "/" as
//     ":": "gno.land:r" then at least two ":"-separated path segments, each a
//     gno package name ([a-z][a-z0-9]*, with "_" or "-" only between
//     alphanumerics: "my-org", not "my--org" or "org-"), then optionally "."
//     and a slug of 1 to 32 characters of [A-Za-z0-9_-].
//
// A realm-issued coin ("/gno.land/r/...:denom") is no wire denom: the
// transfer app looks it up as a grc20reg key and sends it only as a GRC20.
func isGnoWireDenom(s string) bool {
	if len(s) == 0 || len(s) > 128 {
		return false
	}
	const head = "gno.land:r"
	if !strings.HasPrefix(s, head+":") {
		if len(s) < 3 || len(s) > 16 || !lowerByte(s[0]) {
			return false
		}
		for i := 1; i < len(s); i++ {
			if !lowerByte(s[i]) && !digitByte(s[i]) {
				return false
			}
		}
		return true
	}
	rest := s[len(head):]
	slug := ""
	if i := strings.IndexByte(rest, '.'); i >= 0 {
		rest, slug = rest[:i], rest[i+1:]
		if len(slug) == 0 || len(slug) > 32 {
			return false
		}
		for i := 0; i < len(slug); i++ {
			c := slug[i]
			if !lowerByte(c) && !digitByte(c) && !(c >= 'A' && c <= 'Z') && c != '_' && c != '-' {
				return false
			}
		}
	}
	segs := strings.Split(rest[1:], ":")
	if len(segs) < 2 {
		return false
	}
	for _, seg := range segs {
		if !isPkgName(seg) {
			return false
		}
	}
	return true
}

// isPkgName is gno's package path segment grammar (gnolang Re_name):
// [a-z][a-z0-9]*([_-][a-z0-9]+)*.
func isPkgName(seg string) bool {
	if len(seg) == 0 || !lowerByte(seg[0]) {
		return false
	}
	for i := 1; i < len(seg); i++ {
		c := seg[i]
		switch {
		case lowerByte(c) || digitByte(c):
		case c == '_' || c == '-':
			if i+1 >= len(seg) || !(lowerByte(seg[i+1]) || digitByte(seg[i+1])) {
				return false
			}
		default:
			return false
		}
	}
	return true
}

func lowerByte(c byte) bool { return c >= 'a' && c <= 'z' }
func digitByte(c byte) bool { return c >= '0' && c <= '9' }
