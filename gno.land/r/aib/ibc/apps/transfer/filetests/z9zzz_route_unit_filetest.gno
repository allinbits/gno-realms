// PKGPATH: gno.land/r/aib/main
package main

import (
	"chain"
	"chain/banker"
	"strconv"
	"testing"
	"time"

	"gno.land/p/aib/ibc/ics20/abi/v0"
	"gno.land/p/aib/ibc/ics20/controls/v0"
	"gno.land/p/aib/ibc/ics20/v0"
	ethtesting "gno.land/p/aib/ibc/lightclient/ethereum/testing/v0"
	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/nt/ufmt/v0"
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
	alice     = testutils.TestAddress("alice")
	bob       = testutils.TestAddress("bob")
	guardian  = testutils.TestAddress("guardian-0")
	watch     = testutils.TestAddress("watch-4")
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
	_, seq := transfer.Transfer(cross(cur), route, receiver, "ugnot", amount, uint64(time.Now().Add(time.Hour).Unix()), "")
	testing.SetOriginSend(nil)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	return seq
}

// recvWire delivers a packet from Ethereum whose amount is the given decimal,
// as the core does after verifying its proof.
func recvWire(cur realm, route string, seq uint64, denom, receiver, amount string) types.RecvPacketResult {
	data := ics20.NewFungibleTokenPacketData(denom, amount, "0x5f67a5398d91087d1b37a8a43436196a7830867f", receiver, "")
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

func flag(cur realm, who address, route, fn string) {
	testing.SetRealm(testing.NewUserRealm(who))
	ibcgov.SetFlag(cross(cur), govRoute, route, fn, "")
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
}

func unflag(cur realm, who address, route, fn string) {
	testing.SetRealm(testing.NewUserRealm(who))
	ibcgov.ClearFlag(cross(cur), govRoute, route, fn)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
}

func claim(cur realm, route, denom string) int {
	testing.SetRealm(testing.NewUserRealm(bob)) // anyone
	n := transfer.Claim(cross(cur), route, denom, 20)
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	return n
}

// sendVoucher sends bob's vouchers back to Ethereum.
func sendVoucher(cur realm, route, receiver, voucher string, amount int64) uint64 {
	testing.SetRealm(testing.NewUserRealm(bob))
	_, seq := transfer.Transfer(cross(cur), route, receiver, voucher, amount, uint64(time.Now().Add(time.Hour).Unix()), "")
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	return seq
}

func status(r types.RecvPacketResult) string {
	if r.Status == types.PacketStatus_Success {
		return "success ack"
	}
	return "error ack"
}

func timeout(cur realm, route string, seq uint64) {
	rec, _ := controlsView().Send(route, controls.PacketKey(route, seq))
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/ibc/core"))
	var app transfer.App
	if err := app.OnTimeoutPacket(cross(cur), route, "client-0", seq, rec.Packet.Payloads[0]); err != nil {
		panic(err)
	}
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
}

// try runs f and returns its panic, or "ok". A refusal panics in another
// realm, so it is caught with revive.
func try(f func()) string {
	if r := revive(f); r != nil {
		return ufmt.Sprintf("%v", r)
	}
	return "ok"
}

// An 18-decimal Ethereum token kept to 6 decimals on gno.land (ADR pr6375
// §5.5): its configuration names decimals 6 and shift 12, so one voucher base
// unit is 10^12 wei. A receive is booked in units only when its amount is a
// whole number of them, and refused with an error ack otherwise, so Ethereum
// refunds it whole; a voucher return carries its amount followed by 12
// zeros; the unit is fixed by the first configuration.
func main(cur realm) {
	route := setupRoute(cur)
	println("an unescrowed denom with a shift:", try(func() {
		ibcgov.NewSetDenomRequest(cross(cur), route, "ugnot", "unescrow", 10_000, 0, 20, 2, 25_000, 40, 10_000, "0x0000000000000000000000000000000000c0ffee", 0, 12)
	}))
	println("a shift past 28:", try(func() {
		ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", 4_000_000_000, 10_000_000_000, 1_000, 1, 0, 0, 4_000_000_000, "", 6, 29)
	}))
	execute(cur, govern(cur, ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", 4_000_000_000, 10_000_000_000, 1_000, 1, 0, 0, 4_000_000_000, "", 6, 12)))
	voucher := ics20.NewDenom(weth, ics20.NewHop("transfer", route)).IBCDenom()
	c, _ := controlsView().DenomConfig(route, voucher)
	println("configured: decimals", c.Decimals, "shift", c.Shift)

	// The unit is fixed: another shift or decimals is refused by the
	// builder; the same unit with a lower cap is taken.
	println("another shift:", try(func() {
		ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", 4_000_000_000, 10_000_000_000, 1_000, 1, 0, 0, 4_000_000_000, "", 6, 9)
	}))
	println("other decimals:", try(func() {
		ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", 4_000_000_000, 10_000_000_000, 1_000, 1, 0, 0, 4_000_000_000, "", 9, 12)
	}))
	govern(cur, ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", 4_000_000_000, 9_000_000_000, 1_000, 1, 0, 0, 4_000_000_000, "", 6, 12))
	c, _ = controlsView().DenomConfig(route, voucher)
	println("the same unit, a lower supply cap, at once:", c.SupplyCap)

	// Receives: the packet carries wei.
	println("1.5 WETH to bob:", status(recvWire(cur, route, 1, weth, bob.String(), "1500000000000000000")))
	println("one wei past a unit:", status(recvWire(cur, route, 2, weth, bob.String(), "1000000000001")))
	println("less than a unit:", status(recvWire(cur, route, 3, weth, bob.String(), "999999999999")))
	println("2^63 units:", status(recvWire(cur, route, 4, weth, bob.String(), "9223372036854775808000000000000")))
	println("2^96 wei:", status(recvWire(cur, route, 5, weth, bob.String(), "79228162514264337593543950336")))
	cl, _ := controlsView().Claim(route, controls.PacketKey(route, 1))
	println("bob's claim, in units:", cl.Amount)
	for _, seq := range []uint64{2, 3, 4, 5} {
		_, booked := controlsView().Claim(route, controls.PacketKey(route, seq))
		println("packet", seq, "booked:", booked)
	}

	// Paid a day later as vouchers with 6 decimals.
	advance(24 * time.Hour)
	println("claimed:", claim(cur, route, voucher))
	println("bob's vouchers:", transfer.VoucherBalanceOf(voucher, bob), "collector's:", transfer.VoucherBalanceOf(voucher, collector))
	println(transfer.Render("voucher/" + voucher))

	// A return of 0.5 WETH: 500000 units burnt, 5e17 wei on the wire, the
	// send record in units.
	seq := sendVoucher(cur, route, ethReceiver, voucher, 500_000)
	rec, _ := controlsView().Send(route, controls.PacketKey(route, seq))
	data, err := abi.Unmarshal(rec.Packet.Payloads[0].Value)
	if err != nil {
		panic(err)
	}
	println("return: wire amount", data.Amount, "record", rec.Amount, "bob's vouchers:", transfer.VoucherBalanceOf(voucher, bob))

	// Its timeout refunds the 500000 units, at once: the refund meter
	// holds a day of the refund cap by now.
	timeout(cur, route, seq)
	println("bob's vouchers after the refund:", transfer.VoucherBalanceOf(voucher, bob))
}

// Output:
// an unescrowed denom with a shift: ibcgov: controls: an unescrowed denom's token is gno-native: it takes no decimals and no shift
// a shift past 28: ibcgov: controls: a shift is 0 to 28, not 29
// configured: decimals 6 shift 12
// another shift: ibcgov: a denom's unit is fixed by its first configuration: decimals 6, shift 12
// other decimals: ibcgov: a denom's unit is fixed by its first configuration: decimals 6, shift 12
// the same unit, a lower supply cap, at once: 9000000000
// 1.5 WETH to bob: success ack
// one wei past a unit: error ack
// less than a unit: error ack
// 2^63 units: error ack
// 2^96 wei: error ack
// bob's claim, in units: 1500000
// packet 2 booked: false
// packet 3 booked: false
// packet 4 booked: false
// packet 5 booked: false
// claimed: 1
// bob's vouchers: 1499000 collector's: 1000
// {"denom":"ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE","grc20reg_key":"gno.land/r/aib/ibc/apps/transfer.IBC-1","name":"0x457df1a9866af7b6a78eeba9291fc3e58b4d864b","symbol":"IBC-1","decimals":6,"total_supply":1500000}
// return: wire amount 500000000000000000 record 500000 bob's vouchers: 999000
// bob's vouchers after the refund: 1499000
