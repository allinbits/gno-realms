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
	advance(7*24*time.Hour + time.Second) // keeps the timeline of the goldens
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

// The governance channel always rides a route (Codex round 16 #2): binding
// it is refused for a client no enrolled route has as its current client,
// and spent when its client loses health during the binding delay; once
// bound, a replacement of the route prepares the channel's move: the epoch
// stays over the old client until IBCAdmin's epoch notice, sent over the new
// client when Ethereum executes its kind 10 or its emergency recovery, moves
// it there (two phases, design review #1; z9zv), so a frozen or expired
// client never strands the channel.
func main(cur realm) {
	lone := core.CreateClient(cross(cur), ethtesting.ClientState(), ethtesting.ConsensusState())
	core.RegisterCounterparty(cross(cur), lone, [][]byte{{}}, "client-9")
	println("bind an unenrolled client:", revive(func() { ibcgov.NewBindGovernanceRequest(cross(cur), lone, lone) }))

	route := setupRoute(cur)
	println("bind the route to another client:", revive(func() { ibcgov.NewBindGovernanceRequest(cross(cur), route, lone) }))
	// The route's client expires during the binding delay: spent.
	bind := govern(cur, ibcgov.NewBindGovernanceRequest(cross(cur), govRoute, route))
	setTime(time.Unix(int64(ethtesting.ClientState().GenesisTime)+5000, 0))
	println("route client:", core.ClientStatus(route))
	execute(cur, bind)
	println("bind over an expired client:", decided(bind), "| epoch", ibcgov.Epoch(govRoute))

	// Before the binding the route's client is never replaced (design
	// review r23 #1): Ethereum's epoch 1 pairs its router client with this
	// original client. The expired client is recovered in place instead
	// (same id), and the channel is bound over it; then it expires again and
	// the bound route is replaced, moving the channel in two phases.
	const later = 5_000_000 // slots; one is 2 s
	healthy := func(slot uint64, counterparty string) string {
		cs := ethtesting.ClientState()
		cs.LatestSlot, cs.LatestExecutionBlockNumber = slot, slot
		cons := ethtesting.ConsensusState()
		cons.Slot = slot
		c := core.CreateClient(cross(cur), cs, cons)
		core.RegisterCounterparty(cross(cur), c, [][]byte{{}}, counterparty)
		return c
	}
	b := healthy(later, "client-1")
	println("replace before the binding:", revive(func() {
		govern(cur, ibcgov.NewReplaceRouteRequest(cross(cur), route, b, 1))
	}))
	sub := healthy(later, "client-0")
	execute(cur, govern(cur, ibcgov.NewRecoverClientRequest(cross(cur), route, sub)))
	println("recovered in place:", core.ClientStatus(route))
	bind = govern(cur, ibcgov.NewBindGovernanceRequest(cross(cur), govRoute, route))
	execute(cur, bind)
	println("bind over the route's original client:", decided(bind), "| epoch", ibcgov.Epoch(govRoute), "over", ibcgov.EpochClient(govRoute) == route)

	setTime(time.Unix(int64(ethtesting.ClientState().GenesisTime)+later*2+5000, 0))
	println("bound client:", core.ClientStatus(route))
	c := healthy(2*later, "client-2")
	replace := govern(cur, ibcgov.NewReplaceRouteRequest(cross(cur), route, c, 1))
	execute(cur, replace)
	println("replace the bound route:", decided(replace))
	println("route client is c:", controlsView().Client(route) == c, "| epoch", ibcgov.Epoch(govRoute), "over c:", ibcgov.EpochClient(govRoute) == c)
}

// Output:
// bind an unenrolled client: ibcgov: no route ethereum-1
// bind the route to another client: ibcgov: ethereum-1 is not the original client of route ethereum-2
// route client: Expired
// bind over an expired client: spent - spent: ethereum-2 is not Active | epoch 0
// replace before the binding: ibcgov: the governance channel is not bound yet: the route's client is replaced only after the binding (before it, recover the client in place, or restart the deployment)
// recovered in place: Active
// bind over the route's original client: applied - route ethereum-2's governance epoch 1 over ethereum-2 | epoch 1 over true
// bound client: Expired
// replace the bound route: applied - replace: client ethereum-2 retired for transfers, meters emptied; governance epoch 1 stays over ethereum-2 until IBCAdmin's epoch notices arrive
// route client is c: true | epoch 1 over c: false
