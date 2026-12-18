// PKGPATH: gno.land/r/aib/main
package main

import (
	"chain"
	"chain/banker"
	"strconv"
	"strings"
	"testing"
	"time"

	"gno.land/p/aib/ibc/ics20/abi/v0"
	"gno.land/p/aib/ibc/ics20/controls/v0"
	"gno.land/p/aib/ibc/ics20/v0"
	ethtesting "gno.land/p/aib/ibc/lightclient/ethereum/testing/v0"
	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/r/aib/ibc/apps/transfer"
	_ "gno.land/r/aib/ibc/apps/transfer/impl/controls/v0"
	"gno.land/r/aib/ibc/core"
	_ "gno.land/r/aib/ibc/core/impl/v0"
	"gno.land/r/aib/ibc/ibcgov"
)

// govRoute is the route this test's decisions name (ADR 0007: route-scoped
// entry points take the route).
var govRoute string

// bridge is the route's Ethereum router, ICS20 transfer and IBCAdmin: its
// protected recipients.
const bridge = "0x1d95d544586eacb63b6154e9e45122b32ded11aa 0x00000000000000000000000000000000000b0002 0x00000000000000000000000000000000000b0003"

var (
	collector = testutils.TestAddress("collector")
	sender    = testutils.TestAddress("sender")
	bob       = testutils.TestAddress("bob")
	carol     = testutils.TestAddress("carol")
)

const (
	ethReceiver = "0x5f67a5398d91087d1b37a8a43436196a7830867f"
	weth        = "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
)

// advance moves the block time on by d.
func advance(d time.Duration) {
	ctx := testing.GetContext()
	ctx.Time = ctx.Time.Add(d)
	testing.SetContext(ctx)
}

// govern makes a decision as the governor and returns its number.
func govern(cur realm, req ibcgov.Request) int64 {
	testing.SetRealm(testing.NewUserRealm(ibcgov.Governor()))
	ibcgov.Govern(cross(cur), req)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	return ibcgov.LastDecision()
}

// execute applies a queued decision once its 7 days have passed.
func execute(cur realm, id int64) {
	advance(7*24*time.Hour + time.Second)
	ibcgov.Execute(cross(cur), id)
}

// setupRoute creates an Ethereum client, installs transfer impl/controls/v0 and
// enrolls the client as a route, every step a governor decision.
func setupRoute(cur realm) string {
	clientID := core.CreateClient(cross(cur), ethtesting.ClientState(), ethtesting.ConsensusState())
	govRoute = clientID
	core.RegisterCounterparty(cross(cur), clientID, [][]byte{{}}, "client-0")
	execute(cur, govern(cur, ibcgov.NewEnrollRouteRequest(cross(cur), clientID, string(collector), bridge)))
	// The governance channel is bound before any replacement (one is
	// refused until then), over the route's original client; its 7 days
	// keep the timeline of the goldens.
	execute(cur, govern(cur, ibcgov.NewBindGovernanceRequest(cross(cur), govRoute, clientID)))
	return clientID
}

// send transfers amount of ugnot from sender to an Ethereum receiver, sending
// coins with the call (the coins land at the transfer realm first).
func send(cur realm, route string, amount, coins int64, receiver string) uint64 {
	testing.IssueCoins(chain.PackageAddress(transfer.PkgPath), chain.NewCoins(chain.NewCoin("ugnot", coins)))
	testing.SetRealm(testing.NewUserRealm(sender))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin("ugnot", coins)))
	_, seq := transfer.Transfer(cross(cur), route, receiver, "ugnot", strconv.FormatInt(amount, 10), uint64(time.Now().Add(time.Hour).Unix()), "")
	testing.SetOriginSend(nil)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	return seq
}

// recv delivers a packet from Ethereum to the transfer app as the core does
// after verifying its proof.
func recv(cur realm, route string, seq uint64, denom, receiver string, amount int64) types.RecvPacketResult {
	data := ics20.NewFungibleTokenPacketData(denom, strconv.FormatInt(amount, 10), "0x5f67a5398d91087d1b37a8a43436196a7830867f", receiver, "")
	bz, err := abi.Marshal(data)
	if err != nil {
		panic(err)
	}
	payload := types.Payload{SourcePort: "transfer", DestinationPort: "transfer", Version: "ics20-1", Encoding: abi.Encoding, Value: bz}
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/ibc/core"))
	var app transfer.App
	res := app.OnRecvPacket(cross(cur), "client-0", route, seq, payload)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	return res
}

func controlsView() controls.Reader { return transfer.ExtView("controls").(controls.Reader) }

func ugnot(a address) int64 { return banker.NewReadonlyBanker().GetCoin(a, "ugnot") }

// recvOn delivers a packet arriving on client dst from the router client src.
func recvOn(cur realm, src, dst string, seq uint64, denom, receiver string, amount int64) types.RecvPacketResult {
	data := ics20.NewFungibleTokenPacketData(denom, strconv.FormatInt(amount, 10), ethReceiver, receiver, "")
	bz, _ := abi.Marshal(data)
	payload := types.Payload{SourcePort: "transfer", DestinationPort: "transfer", Version: "ics20-1", Encoding: abi.Encoding, Value: bz}
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/ibc/core"))
	var app transfer.App
	res := app.OnRecvPacket(cross(cur), src, dst, seq, payload)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	return res
}

func sendVoucher(cur realm, client, voucher string, amount int64) uint64 {
	testing.SetRealm(testing.NewUserRealm(bob))
	_, seq := transfer.Transfer(cross(cur), client, ethReceiver, voucher, strconv.FormatInt(amount, 10), uint64(time.Now().Add(time.Hour).Unix()), "")
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	return seq
}

func wireDenom(route, client string, seq uint64) string {
	rec, _ := controlsView().Send(route, controls.PacketKey(client, seq))
	data, _ := abi.Unmarshal(rec.Packet.Payloads[0].Value)
	return data.Denom
}

// meters reads the route's bridge meter and bob's meter of denom now.
func meters(route, denom string) string {
	epoch, at := ibcgov.PayoutsEpoch(route)
	b, r := controlsView().Meters(route, denom, bob, time.Now().Unix(), epoch, at, 0)
	return "bridge " + strconv.FormatInt(b, 10) + ", bob " + strconv.FormatInt(r, 10)
}

// sendBack is the home page's "send back" action of the voucher (its link
// names the client the return goes through).
func sendBack() string {
	for _, line := range strings.Split(transfer.Render(""), "\n") {
		if i := strings.Index(line, "send back"); i >= 0 {
			j := strings.Index(line[i:], " — ")
			return line[i : i+j]
		}
	}
	return "none"
}

func decided(id int64) string {
	d, _ := ibcgov.Decision(id)
	return d.State() + " - " + d.Note
}

func claimState(route string, seq uint64) string {
	c, _ := controlsView().Claim(route, controls.PacketKey(route, seq))
	return c.State + " paid " + strconv.FormatInt(c.Paid, 10)
}

func setTime(t time.Time) {
	ctx := testing.GetContext()
	ctx.Time = t
	testing.SetContext(ctx)
}

// An outcome holds only under the trust generation it was proven in (ADR
// pr6375 §5.4 "Proven outcomes"; Codex round 6 #2): the replacement client
// proves a delivery, expires and is recovered by governance; the settlement
// queued on the old proof is refused although the client is Active again,
// the old consensus state no longer proves anything, and a proof under the
// new generation settles.
func main(cur realm) {
	route := setupRoute(cur)
	execute(cur, govern(cur, ibcgov.NewSetDenomRequest(cross(cur), route, "ugnot", "unescrow", "10000", "0", "20", "2", "25000", "40", "10000", "0x0000000000000000000000000000000000c0ffee", 0, 0)))
	send(cur, route, 1_000, 1_020, ethReceiver)
	rec, _ := controlsView().Send(route, controls.PacketKey(route, 1))
	packet := rec.Packet
	router := ethtesting.NewRouter()
	router.CommitReceipt(packet)
	router.CommitAcknowledgement(packet, types.Acknowledgement{AppAcknowledgements: [][]byte{[]byte(`{"result":"AQ=="}`)}})
	newClient := core.CreateClient(cross(cur), ethtesting.ClientState(), ethtesting.ConsensusStateWithRoot(router.StateRoot()))
	core.RegisterCounterparty(cross(cur), newClient, [][]byte{{}}, "client-1")
	execute(cur, govern(cur, ibcgov.NewReplaceRouteRequest(cross(cur), route, newClient, 1)))

	transfer.ProveOutcome(cross(cur), packet, types.NewHeight(0, 72), router.Proof(), router.Proof())
	rec, _ = controlsView().Send(route, controls.PacketKey(route, 1))
	println("proven", rec.Proven, "by", rec.ProvenBy, "in generation", rec.ProvenGen)
	settle := govern(cur, ibcgov.NewSettleRequest(cross(cur), route, route, "1:3:0", "inc-1"))

	// The verifier expires, and governance recovers it from a substitute
	// tracking the same router at a later slot.
	setTime(time.Unix(int64(ethtesting.ClientState().GenesisTime)+5000, 0))
	println("verifier:", core.ClientStatus(newClient))
	const later = 700_000 // past the settlement's own delay
	cs := ethtesting.ClientState()
	cs.LatestSlot, cs.LatestExecutionBlockNumber = later, later
	cons := ethtesting.ConsensusStateWithRoot(router.StateRoot())
	cons.Slot = later
	substitute := core.CreateClient(cross(cur), cs, cons)
	execute(cur, govern(cur, ibcgov.NewRecoverClientRequest(cross(cur), newClient, substitute)))
	println("recovered:", core.ClientStatus(newClient), "generation", core.ClientTrustGeneration(newClient))

	ibcgov.Execute(cross(cur), settle)
	println("settle on the old proof:", decided(settle))
	println("prove at the pre-recovery state:", revive(func() {
		transfer.ProveOutcome(cross(cur), packet, types.NewHeight(0, 72), router.Proof(), router.Proof())
	}))
	transfer.ProveOutcome(cross(cur), packet, types.NewHeight(0, later), router.Proof(), router.Proof())
	rec, _ = controlsView().Send(route, controls.PacketKey(route, 1))
	println("proven again at", rec.ProvenAt, "in generation", rec.ProvenGen)
	settle = govern(cur, ibcgov.NewSettleRequest(cross(cur), route, route, "1:3:0", "inc-1"))
	execute(cur, settle)
	println("settle on the new proof:", decided(settle))
}

// Output:
// proven 1 by ethereum-2 in generation 0
// verifier: Expired
// recovered: Active generation 1
// settle on the old proof: spent - spent: controls: item 0: send ethereum-1/00000000000000000001's outcome was proven through ethereum-2 under trust generation 0, no longer Active or current: prove it again
// prove at the pre-recovery state: no consensus state at slot 72
// proven again at 700000 in generation 1
// settle on the new proof: applied - settle
