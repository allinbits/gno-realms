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
	_, seq := transfer.Transfer(cross(cur), route, receiver, "ugnot", strconv.FormatInt(amount, 10), uint64(time.Now().Add(time.Hour).Unix()), "")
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
	_, seq := transfer.Transfer(cross(cur), route, receiver, voucher, strconv.FormatInt(amount, 10), uint64(time.Now().Add(time.Hour).Unix()), "")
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
		ibcgov.NewSetDenomRequest(cross(cur), route, "ugnot", "unescrow", "10000", "0", "20", "2", "25000", "40", "10000", "0x0000000000000000000000000000000000c0ffee", 0, 12)
	}))
	println("a shift past 28:", try(func() {
		ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", "4000000000", "10000000000", "1000", "1", "0", "0", "4000000000", "", 6, 29)
	}))
	execute(cur, govern(cur, ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", "4000000000", "10000000000", "1000", "1", "0", "0", "4000000000", "", 6, 12)))
	execute(cur, govern(cur, ibcgov.NewSetSeatsRequest(cross(cur), govRoute, "4:"+string(watch))))
	voucher := ics20.NewDenom(weth, ics20.NewHop("transfer", route)).IBCDenom()
	c, _ := controlsView().DenomConfig(route, voucher)
	println("configured: decimals", c.Decimals, "shift", c.Shift)

	// The unit is fixed: another shift or decimals is refused by the
	// builder; the same unit with a lower cap is taken.
	println("another shift:", try(func() {
		ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", "4000000000", "10000000000", "1000", "1", "0", "0", "4000000000", "", 6, 9)
	}))
	println("other decimals:", try(func() {
		ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", "4000000000", "10000000000", "1000", "1", "0", "0", "4000000000", "", 9, 12)
	}))
	govern(cur, ibcgov.NewSetDenomRequest(cross(cur), route, weth, "mint", "4000000000", "9000000000", "1000", "1", "0", "0", "4000000000", "", 6, 12))
	c, _ = controlsView().DenomConfig(route, voucher)
	println("the same unit, a lower supply cap, at once:", c.SupplyCap)

	// Receives: the packet carries wei.
	println("1.5 WETH to bob:", status(recvWire(cur, route, 1, weth, bob.String(), "1500000000000000000")))
	println("one wei past a unit:", status(recvWire(cur, route, 2, weth, bob.String(), "1000000000001")))
	println("less than a unit:", status(recvWire(cur, route, 3, weth, bob.String(), "999999999999")))
	println("2^63 units:", status(recvWire(cur, route, 4, weth, bob.String(), "9223372036854775808000000000000")))
	println("2^96 wei:", status(recvWire(cur, route, 5, weth, bob.String(), "79228162514264337593543950336")))
	// A refusal before the amount is read still gives its units and shift.
	flag(cur, watch, route, ibcgov.FnCredits)
	println("credits flagged:", status(recvWire(cur, route, 6, weth, bob.String(), "2000000000000")))
	unflag(cur, watch, route, ibcgov.FnCredits)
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
	println(transfer.Render("vouchers"))
	println(transfer.Render("voucher/" + voucher + "/balance/" + bob.String()))
	println("home shows the shift:", strings.Contains(transfer.Render(""), "(shift 12)"))
	println(transfer.Render("routes/" + route + "/claims"))

	// A return of 0.5 WETH: 500000 units burnt, 5e17 wei on the wire, the
	// send record in units.
	seq := sendVoucher(cur, route, ethReceiver, voucher, 500_000)
	rec, _ := controlsView().Send(route, controls.PacketKey(route, seq))
	data, err := abi.Unmarshal(rec.Packet.Payloads[0].Value)
	if err != nil {
		panic(err)
	}
	println("return: wire amount", data.Amount, "record", rec.Amount, "bob's vouchers:", transfer.VoucherBalanceOf(voucher, bob))
	// The proxy takes amounts as decimal strings (ADR pr6375 §5.5); this
	// implementation reads them as positive canonical int64s (Transfer's
	// refusal: z0cc).
	println("send of 01 vouchers:", try(func() {
		testing.SetRealm(testing.NewUserRealm(bob))
		transfer.VoucherSend(cross(cur), voucher, alice, "01")
	}))
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	sends := transfer.Render("routes/" + route + "/sends")
	println("send record's shift:", strings.Contains(sends, `"denom":"`+voucher+`","shift":12,`))

	// Its timeout refunds the 500000 units, at once: the refund meter
	// holds a day of the refund cap by now.
	timeout(cur, route, seq)
	println("bob's vouchers after the refund:", transfer.VoucherBalanceOf(voucher, bob))

	// Governance amounts are decimal strings in the denom's unit, and a
	// decision with amounts names that unit: the implementation's stamp,
	// taken when it is built (ADR pr6375 §5.5).
	println(ibcgov.NewCreditRequest(cross(cur), route, controls.PacketKey(route, 1), voucher, bob.String(), "5").Description())
	println("an amount above int64:", try(func() {
		ibcgov.NewCreditRequest(cross(cur), route, controls.PacketKey(route, 1), voucher, bob.String(), "9223372036854775808")
	}))
	println("not canonical:", try(func() {
		ibcgov.NewAcceptDeficitRequest(cross(cur), route, voucher, "05", "inc-1")
	}))
	// The implementation checks the stamp again when the decision applies:
	// one in another unit, or naming none, is refused.
	p := controls.Params{Route: route, Key: controls.PacketKey(route, 1), Denom: voucher, To: bob, Amount: 5, Unit: voucher + "=9"}
	unit, queued, refusal := transfer.GovCheck(controls.OpCredit, controls.Params{Route: route, Key: controls.PacketKey(route, 1), Denom: voucher, To: bob, Amount: 5}.Gov(controls.OpCredit).Encode())
	println("GovCheck: unit", unit, "queued", queued, "refusal", refusal)
	// Recording asks GovCheck with the stamp the decision carries: one that
	// no longer holds is refused there, which spends the decision.
	_, _, refusal = transfer.GovCheck(controls.OpCredit, p.Gov(controls.OpCredit).Encode())
	println("GovCheck of a stamp that no longer holds:", refusal)
	testing.SetRealm(testing.NewCodeRealm(ibcgov.PkgPath))
	r1 := transfer.GovApply(cross(cur), controls.OpCredit, p.Gov(controls.OpCredit).Encode())
	p.Unit = ""
	testing.SetRealm(testing.NewCodeRealm(ibcgov.PkgPath))
	r2 := transfer.GovApply(cross(cur), controls.OpCredit, p.Gov(controls.OpCredit).Encode())
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
	println("applied in another unit:", r1)
	println("applied naming no unit:", r2)

	// The implementation checks a decision again when it is recorded: a
	// void built while the claim was open, recorded after the claim was
	// paid in full, is spent at once.
	println("2 WETH to alice:", status(recvWire(cur, route, 7, weth, alice.String(), "2000000000000000000")))
	void := ibcgov.NewVoidRequest(cross(cur), route, controls.PacketKey(route, 7), false, "inc-2")
	advance(24 * time.Hour)
	println("claimed:", claim(cur, route, voucher))
	d, _ := ibcgov.Decision(govern(cur, void))
	println("void recorded after the payout:", d.Note)
	// The generic operation: a later implementation's operation, which this
	// one does not know, is refused when built; one with a builder of its
	// own, a malformed name or field, never reaches the implementation.
	println("an unknown operation:", try(func() {
		ibcgov.NewTransferOpRequest(cross(cur), route, "set precision", "denom="+voucher+"\nshift=9")
	}))
	println("an operation with a builder:", try(func() { ibcgov.NewTransferOpRequest(cross(cur), route, "sweep", "") }))
	println("a malformed name:", try(func() { ibcgov.NewTransferOpRequest(cross(cur), "", "Set", "") }))
	println("the route field:", try(func() { ibcgov.NewTransferOpRequest(cross(cur), route, "x", "route=other") }))
	println("a field twice:", try(func() { ibcgov.NewTransferOpRequest(cross(cur), "", "x", "a=1\na=2") }))
	println("holder operation:", try(func() {
		testing.SetRealm(testing.NewUserRealm(bob))
		transfer.HolderOp(cross(cur), "convert", voucher)
	}))
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/aib/main"))
}

// Events:
// [
//   {
//     "type": "create_client",
//     "attrs": [
//       {
//         "key": "client_id",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "client_type",
//         "value": "ethereum"
//       },
//       {
//         "key": "consensus_heights",
//         "value": "0/72"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/core"
//   },
//   {
//     "type": "Decision",
//     "attrs": [
//       {
//         "key": "id",
//         "value": "1"
//       },
//       {
//         "key": "kind",
//         "value": "enroll route"
//       },
//       {
//         "key": "state",
//         "value": "queued"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "due",
//         "value": "1235172690"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "route_gov",
//     "attrs": [
//       {
//         "key": "op",
//         "value": "enroll"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "Decision",
//     "attrs": [
//       {
//         "key": "id",
//         "value": "1"
//       },
//       {
//         "key": "kind",
//         "value": "enroll route"
//       },
//       {
//         "key": "state",
//         "value": "applied"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "Decision",
//     "attrs": [
//       {
//         "key": "id",
//         "value": "2"
//       },
//       {
//         "key": "kind",
//         "value": "set denom"
//       },
//       {
//         "key": "state",
//         "value": "queued"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "due",
//         "value": "1236382292"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "route_gov",
//     "attrs": [
//       {
//         "key": "op",
//         "value": "denom"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "note",
//         "value": ""
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "Decision",
//     "attrs": [
//       {
//         "key": "id",
//         "value": "2"
//       },
//       {
//         "key": "kind",
//         "value": "set denom"
//       },
//       {
//         "key": "state",
//         "value": "applied"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "Decision",
//     "attrs": [
//       {
//         "key": "id",
//         "value": "3"
//       },
//       {
//         "key": "kind",
//         "value": "set seats"
//       },
//       {
//         "key": "state",
//         "value": "queued"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "due",
//         "value": "1236987093"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "SeatFlagsEnded",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "seat",
//         "value": "4"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "SeatSet",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "seat",
//         "value": "4"
//       },
//       {
//         "key": "address",
//         "value": "g1washgcmg95697h6lta047h6lta047h6l726ltc"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "Decision",
//     "attrs": [
//       {
//         "key": "id",
//         "value": "3"
//       },
//       {
//         "key": "kind",
//         "value": "set seats"
//       },
//       {
//         "key": "state",
//         "value": "applied"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "route_gov",
//     "attrs": [
//       {
//         "key": "op",
//         "value": "denom"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "note",
//         "value": ""
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "Decision",
//     "attrs": [
//       {
//         "key": "id",
//         "value": "4"
//       },
//       {
//         "key": "kind",
//         "value": "set denom"
//       },
//       {
//         "key": "state",
//         "value": "applied"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "denomination",
//     "attrs": [
//       {
//         "key": "denom_hash",
//         "value": "2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "denom",
//         "value": "{\"base\":\"0x457df1a9866af7b6a78eeba9291fc3e58b4d864b\",\"path\":\"transfer/ethereum-1/0x457df1a9866af7b6a78eeba9291fc3e58b4d864b\",\"denom\":\"ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE\"}"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "NewToken",
//     "attrs": [
//       {
//         "key": "token",
//         "value": "gno.land/r/aib/ibc/apps/transfer.IBC-1.0000001"
//       },
//       {
//         "key": "name",
//         "value": "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "symbol",
//         "value": "IBC-1"
//       },
//       {
//         "key": "decimals",
//         "value": "6"
//       }
//     ],
//     "pkg_path": "gno.land/p/nt/grc20/v0"
//   },
//   {
//     "type": "register",
//     "attrs": [
//       {
//         "key": "token_path",
//         "value": "gno.land/r/aib/ibc/apps/transfer.IBC-1"
//       },
//       {
//         "key": "pkgpath",
//         "value": "gno.land/r/aib/ibc/apps/transfer"
//       },
//       {
//         "key": "slug",
//         "value": "2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "symbol",
//         "value": "IBC-1"
//       }
//     ],
//     "pkg_path": "gno.land/r/nt/grc20reg/v0"
//   },
//   {
//     "type": "fungible_token_packet",
//     "attrs": [
//       {
//         "key": "sender",
//         "value": "0x5f67a5398d91087d1b37a8a43436196a7830867f"
//       },
//       {
//         "key": "receiver",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "denom",
//         "value": "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "amount",
//         "value": "1500000"
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "success",
//         "value": "true"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "1500000000000000000"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "route_credit",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "packet",
//         "value": "ethereum-1/00000000000000000001"
//       },
//       {
//         "key": "denom",
//         "value": "ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "receiver",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "amount",
//         "value": "1500000"
//       },
//       {
//         "key": "booked",
//         "value": "claim"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "fungible_token_packet",
//     "attrs": [
//       {
//         "key": "sender",
//         "value": "0x5f67a5398d91087d1b37a8a43436196a7830867f"
//       },
//       {
//         "key": "receiver",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "denom",
//         "value": "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "amount",
//         "value": ""
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "success",
//         "value": "false"
//       },
//       {
//         "key": "error",
//         "value": "controls: amount 1000000000001 is not a whole number of units of 10^12"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "1000000000001"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "fungible_token_packet",
//     "attrs": [
//       {
//         "key": "sender",
//         "value": "0x5f67a5398d91087d1b37a8a43436196a7830867f"
//       },
//       {
//         "key": "receiver",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "denom",
//         "value": "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "amount",
//         "value": ""
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "success",
//         "value": "false"
//       },
//       {
//         "key": "error",
//         "value": "controls: amount 999999999999 is not a whole number of units of 10^12"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "999999999999"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "fungible_token_packet",
//     "attrs": [
//       {
//         "key": "sender",
//         "value": "0x5f67a5398d91087d1b37a8a43436196a7830867f"
//       },
//       {
//         "key": "receiver",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "denom",
//         "value": "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "amount",
//         "value": ""
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "success",
//         "value": "false"
//       },
//       {
//         "key": "error",
//         "value": "controls: amount 9223372036854775808000000000000 is above the route's bound 79228162514264337593543950335"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "9223372036854775808000000000000"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "fungible_token_packet",
//     "attrs": [
//       {
//         "key": "sender",
//         "value": "0x5f67a5398d91087d1b37a8a43436196a7830867f"
//       },
//       {
//         "key": "receiver",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "denom",
//         "value": "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "amount",
//         "value": ""
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "success",
//         "value": "false"
//       },
//       {
//         "key": "error",
//         "value": "controls: amount 79228162514264337593543950336 is above the route's bound 79228162514264337593543950335"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "79228162514264337593543950336"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "Flag",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "target",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "fn",
//         "value": "credits"
//       },
//       {
//         "key": "seat",
//         "value": "4"
//       },
//       {
//         "key": "packets",
//         "value": "0"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "fungible_token_packet",
//     "attrs": [
//       {
//         "key": "sender",
//         "value": "0x5f67a5398d91087d1b37a8a43436196a7830867f"
//       },
//       {
//         "key": "receiver",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "denom",
//         "value": "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "amount",
//         "value": "2"
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "success",
//         "value": "false"
//       },
//       {
//         "key": "error",
//         "value": "credits are paused on route ethereum-1"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "2000000000000"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "Unflag",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "target",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "fn",
//         "value": "credits"
//       },
//       {
//         "key": "seat",
//         "value": "4"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   },
//   {
//     "type": "Transfer",
//     "attrs": [
//       {
//         "key": "token",
//         "value": "gno.land/r/aib/ibc/apps/transfer.IBC-1.0000001"
//       },
//       {
//         "key": "from",
//         "value": ""
//       },
//       {
//         "key": "to",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "value",
//         "value": "1499000"
//       }
//     ],
//     "pkg_path": "gno.land/p/nt/grc20/v0"
//   },
//   {
//     "type": "Transfer",
//     "attrs": [
//       {
//         "key": "token",
//         "value": "gno.land/r/aib/ibc/apps/transfer.IBC-1.0000001"
//       },
//       {
//         "key": "from",
//         "value": ""
//       },
//       {
//         "key": "to",
//         "value": "g1vdhkcmr9vd6x7ujlta047h6lta047h6lsp3m50"
//       },
//       {
//         "key": "value",
//         "value": "1000"
//       }
//     ],
//     "pkg_path": "gno.land/p/nt/grc20/v0"
//   },
//   {
//     "type": "route_claim",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "packet",
//         "value": "ethereum-1/00000000000000000001"
//       },
//       {
//         "key": "denom",
//         "value": "ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "to",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "amount",
//         "value": "1499000"
//       },
//       {
//         "key": "fee",
//         "value": "1000"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "send_packet",
//     "attrs": [
//       {
//         "key": "packet_source_client",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "packet_dest_client",
//         "value": "client-0"
//       },
//       {
//         "key": "packet_sequence",
//         "value": "1"
//       },
//       {
//         "key": "packet_timeout_timestamp",
//         "value": "1237077094"
//       },
//       {
//         "key": "encoded_packet_hex",
//         "value": "0801120a657468657265756d2d311a08636c69656e742d3020e698f1cd042abc040a087472616e7366657212087472616e736665721a0769637332302d31221a6170706c69636174696f6e2f782d736f6c69646974792d6162692a8004000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000a00000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000016000000000000000000000000000000000000000000000000006f05b59d3b2000000000000000000000000000000000000000000000000000000000000000001c0000000000000000000000000000000000000000000000000000000000000003e7472616e736665722f657468657265756d2d312f3078343537646631613938363661663762366137386565626139323931666333653538623464383634620000000000000000000000000000000000000000000000000000000000000000002867317666686b7968366c746130343768366c746130343768366c746130343768366c303376646875000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002a307835663637613533393864393130383764316233376138613433343336313936613738333038363766000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/core"
//   },
//   {
//     "type": "Transfer",
//     "attrs": [
//       {
//         "key": "token",
//         "value": "gno.land/r/aib/ibc/apps/transfer.IBC-1.0000001"
//       },
//       {
//         "key": "from",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "to",
//         "value": ""
//       },
//       {
//         "key": "value",
//         "value": "500000"
//       }
//     ],
//     "pkg_path": "gno.land/p/nt/grc20/v0"
//   },
//   {
//     "type": "ibc_transfer",
//     "attrs": [
//       {
//         "key": "sender",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "receiver",
//         "value": "0x5f67a5398d91087d1b37a8a43436196a7830867f"
//       },
//       {
//         "key": "denom",
//         "value": "transfer/ethereum-1/0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "amount",
//         "value": "500000"
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "500000000000000000"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "Transfer",
//     "attrs": [
//       {
//         "key": "token",
//         "value": "gno.land/r/aib/ibc/apps/transfer.IBC-1.0000001"
//       },
//       {
//         "key": "from",
//         "value": ""
//       },
//       {
//         "key": "to",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "value",
//         "value": "500000"
//       }
//     ],
//     "pkg_path": "gno.land/p/nt/grc20/v0"
//   },
//   {
//     "type": "route_settle",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "packet",
//         "value": "ethereum-1/00000000000000000001"
//       },
//       {
//         "key": "outcome",
//         "value": "timeout"
//       },
//       {
//         "key": "payment",
//         "value": "paid"
//       },
//       {
//         "key": "refunded",
//         "value": "500000"
//       },
//       {
//         "key": "denom",
//         "value": "ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "timeout",
//     "attrs": [
//       {
//         "key": "receiver",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "denom",
//         "value": "ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "amount",
//         "value": "500000"
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "500000000000000000"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "denomination",
//     "attrs": [
//       {
//         "key": "denom_hash",
//         "value": "2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "denom",
//         "value": "{\"base\":\"0x457df1a9866af7b6a78eeba9291fc3e58b4d864b\",\"path\":\"transfer/ethereum-1/0x457df1a9866af7b6a78eeba9291fc3e58b4d864b\",\"denom\":\"ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE\"}"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "fungible_token_packet",
//     "attrs": [
//       {
//         "key": "sender",
//         "value": "0x5f67a5398d91087d1b37a8a43436196a7830867f"
//       },
//       {
//         "key": "receiver",
//         "value": "g1v9kxjcm9ta047h6lta047h6lta047h6lzd40gh"
//       },
//       {
//         "key": "denom",
//         "value": "0x457df1a9866af7b6a78eeba9291fc3e58b4d864b"
//       },
//       {
//         "key": "amount",
//         "value": "2000000"
//       },
//       {
//         "key": "memo",
//         "value": ""
//       },
//       {
//         "key": "success",
//         "value": "true"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       },
//       {
//         "key": "wire_amount",
//         "value": "2000000000000000000"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "route_credit",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "packet",
//         "value": "ethereum-1/00000000000000000007"
//       },
//       {
//         "key": "denom",
//         "value": "ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "receiver",
//         "value": "g1v9kxjcm9ta047h6lta047h6lta047h6lzd40gh"
//       },
//       {
//         "key": "amount",
//         "value": "2000000"
//       },
//       {
//         "key": "booked",
//         "value": "claim"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "Transfer",
//     "attrs": [
//       {
//         "key": "token",
//         "value": "gno.land/r/aib/ibc/apps/transfer.IBC-1.0000001"
//       },
//       {
//         "key": "from",
//         "value": ""
//       },
//       {
//         "key": "to",
//         "value": "g1v9kxjcm9ta047h6lta047h6lta047h6lzd40gh"
//       },
//       {
//         "key": "value",
//         "value": "1999000"
//       }
//     ],
//     "pkg_path": "gno.land/p/nt/grc20/v0"
//   },
//   {
//     "type": "Transfer",
//     "attrs": [
//       {
//         "key": "token",
//         "value": "gno.land/r/aib/ibc/apps/transfer.IBC-1.0000001"
//       },
//       {
//         "key": "from",
//         "value": ""
//       },
//       {
//         "key": "to",
//         "value": "g1vdhkcmr9vd6x7ujlta047h6lta047h6lsp3m50"
//       },
//       {
//         "key": "value",
//         "value": "1000"
//       }
//     ],
//     "pkg_path": "gno.land/p/nt/grc20/v0"
//   },
//   {
//     "type": "route_claim",
//     "attrs": [
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       },
//       {
//         "key": "packet",
//         "value": "ethereum-1/00000000000000000007"
//       },
//       {
//         "key": "denom",
//         "value": "ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE"
//       },
//       {
//         "key": "to",
//         "value": "g1v9kxjcm9ta047h6lta047h6lta047h6lzd40gh"
//       },
//       {
//         "key": "amount",
//         "value": "1999000"
//       },
//       {
//         "key": "fee",
//         "value": "1000"
//       },
//       {
//         "key": "shift",
//         "value": "12"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/apps/transfer"
//   },
//   {
//     "type": "Decision",
//     "attrs": [
//       {
//         "key": "id",
//         "value": "5"
//       },
//       {
//         "key": "kind",
//         "value": "void"
//       },
//       {
//         "key": "state",
//         "value": "spent"
//       },
//       {
//         "key": "route",
//         "value": "ethereum-1"
//       }
//     ],
//     "pkg_path": "gno.land/r/aib/ibc/ibcgov"
//   }
// ]

// Output:
// an unescrowed denom with a shift: ibcgov: controls: an unescrowed denom's token is gno-native: it takes no decimals and no shift
// a shift past 28: ibcgov: controls: a shift is 0 to 28, not 29
// configured: decimals 6 shift 12
// another shift: ibcgov: controls: a denom's unit is fixed by its first configuration: decimals 6, shift 12
// other decimals: ibcgov: controls: a denom's unit is fixed by its first configuration: decimals 6, shift 12
// the same unit, a lower supply cap, at once: 9000000000
// 1.5 WETH to bob: success ack
// one wei past a unit: error ack
// less than a unit: error ack
// 2^63 units: error ack
// 2^96 wei: error ack
// credits flagged: error ack
// bob's claim, in units: 1500000
// packet 2 booked: false
// packet 3 booked: false
// packet 4 booked: false
// packet 5 booked: false
// claimed: 1
// bob's vouchers: 1499000 collector's: 1000
// {"denom":"ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE","grc20reg_key":"gno.land/r/aib/ibc/apps/transfer.IBC-1","name":"0x457df1a9866af7b6a78eeba9291fc3e58b4d864b","symbol":"IBC-1","decimals":6,"total_supply":1500000,"shift":12}
// {"items":[{"denom":"ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE","grc20reg_key":"gno.land/r/aib/ibc/apps/transfer.IBC-1","name":"0x457df1a9866af7b6a78eeba9291fc3e58b4d864b","symbol":"IBC-1","decimals":6,"total_supply":1500000,"shift":12}],"page":1,"total":1}
// {"denom":"ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE","address":"g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu","balance":1499000,"shift":12}
// home shows the shift: true
// {"entries":[{"key":"ethereum-1/00000000000000000001","denom":"ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE","shift":12,"to":"g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu","amount":1500000,"paid":1500000,"reduced":0,"fee":1000,"state":"done","by":"packet","at":1236987094,"height":123,"seq":1}],"next":""}
// return: wire amount 500000000000000000 record 500000 bob's vouchers: 999000
// send of 01 vouchers: amount "01" is not a positive canonical decimal
// send record's shift: true
// bob's vouchers after the refund: 1499000
// credit 5 ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE to g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu for packet ethereum-1/00000000000000000001 on route ethereum-1 [unit ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE=12]
// an amount above int64: ibcgov: controls: amount: 9223372036854775808 is above 2^63 - 1
// not canonical: ibcgov: an accepted deficit's amount is a positive canonical decimal, not "05"
// GovCheck: unit ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE=12 queued false refusal
// GovCheck of a stamp that no longer holds: the decision's amounts are in (ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE=9), the route counts them in (ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE=12)
// applied in another unit: the decision's amounts are in (ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE=9), the route counts them in (ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE=12)
// applied naming no unit: the decision's amounts are in no unit, the route counts them in (ibc/2495500BDD01666856D26EE034DB2F940FD4DA91239F4D5C7AE1E9D07538CFFE=12)
// 2 WETH to alice: success ack
// claimed: 1
// void recorded after the payout: spent: controls: ethereum-1/00000000000000000007 cannot be voided that way as it stands
// an unknown operation: ibcgov: controls: unknown operation "set precision"
// an operation with a builder: ibcgov: operation "sweep" has a builder of its own
// a malformed name: ibcgov: an operation name is 1 to 32 of a-z, 0-9, ' ', '-' and '_', not "Set"
// the route field: ibcgov: a field is name=value, its name of a-z, A-Z and 0-9 and neither route nor unit: "route=other"
// a field twice: ibcgov: field a named twice
// holder operation: transfer: the active implementation v0 runs no holder operation "convert"
