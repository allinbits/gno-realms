# ADR 0010: Permissionless listings of Ethereum tokens at a precision the lister chooses

- Status: Draft, for discussion; nothing is implemented.
- Date: 2026-12-15
- Builds on: [ADR 0009](0009-limited-precision-on-int64.md) (limited precision on `int64` amounts) and gno ADR
  [`pr6375_ibc_ethereum`](https://github.com/gnolang/gno/blob/master/gno.land/adr/pr6375_ibc_ethereum.md)
  §5.5, as amended by gnolang/gno#6632.
- Depends on: ADR 0004, ADR 0007, ADR 0009.

## 1. Context

An Ethereum token reaches gno.land only after governance configures it on both sides: a denom on gno.land (kind,
caps, supply cap, fee, decimals, shift) and limits on Ethereum (kind 4). Every new token waits for a vote and the
7-day delay.

On an `int64` gno.land, the precision also decides how much of the token can exist there: `2^63 − 1` units of
`10^shift` base units. No one precision suits every use, so whoever lists a token should be able to choose it.

## 2. Summary

- Anyone calls `list(token, decimals)` on Ethereum. `decimals` is the number of decimals the token keeps on
  gno.land, so `shift = token decimals − decimals`.
- **A listing is the pair (token, decimals).** It has its own wire denom, its own Ethereum escrow and its own gno.land
  voucher. Listings of one token at different precisions are different assets on gno.land and never mix.
- **The wire denom carries the precision.** gno.land configures the denom itself from the first packet, with no
  listing step and no vote on gno.land.
- **Default limits are relative to what is bridged.** A token's price is unknown, so a fixed cap would mean nothing.
- **Each listing's risk is its own.** A forged packet or a hostile token can reach only that listing's escrow and
  vouchers, never another listing's or a governed token's.
- **Governance keeps the final say.** It can turn listings off per route, pause or delist one, or promote one to
  governed limits.
- **The governed tier is unchanged.** A governed token keeps its bare-address wire denom and its configuration.

## 3. Identity and wire format

### 3.1 The listing

A listing is identified by `(token, decimals)`. Its `shift` follows from the token's decimals, read once by `list`.

- `token` is an ERC20 address.
- `decimals` is at most `min(token decimals, 18)`.
- `shift = token decimals − decimals` must be at most 28, so a token of more than 46 decimals has no listing.

These are the bounds of §5.5. A token has at most 19 listings, so the namespace is finite and cannot be squatted:
listing a pair again is a no-op.

The listing id on Ethereum is `id = keccak256(abi.encode(token, decimals))`.

### 3.2 The wire denom

A listed token travels with the base denom

```
<token>:<decimals>:<shift>
```

- `<token>` is `0x` followed by 40 lowercase hex digits, as eureka's `Strings.toHexString` writes it today.
- `<decimals>` and `<shift>` are canonical decimal numbers: no sign, no leading zero, `0` written as `0`.

Example: WETH listed at 6 decimals is `0xc02a…6cc2:6:12`.

Rules:

- The base denom contains no `/`, as IBC v2 requires (`ValidateBaseDenomNoSlash`).
- Each listing has exactly one spelling, so gno.land refuses any other spelling with an error acknowledgement. Two
  spellings would otherwise make two vouchers of one listing.
- On gno.land the denom is `transfer/<route>/<token>:<decimals>:<shift>`, so its IBC denom hash, and hence its
  voucher, is different for every listing. The existing per-denom machinery needs no change for this: claims, the
  voucher key (`VoucherKeyOf`), renders and events.
- A bare `<token>` stays the governed tier's denom. The two never collide, because a governed denom never contains `:`.

### 3.3 Why the precision goes in the denom

| Option | Verdict |
|---|---|
| **The denom carries `decimals` and `shift`** | Chosen. gno.land learns the precision from a packet it already verifies, and returns name the listing on their own. |
| Precision in the memo | Rejected: the memo is the sender's to write, and one denom would mean several assets. |
| A wrapper ERC20 per listing, sent as a plain address | Leaves the fork untouched, but receivers and refunded senders get the wrapper and must unwrap it, and gno.land still has to learn the precision some other way. |
| A gno.land listing proven by an Ethereum storage proof | Works, but it is a second transaction and a new kind of proof. The denom already carries what the proof would. |
| Voucher keys (`<IBC denom>-<suffix>`, built for later precision changes) | One wire denom then backs several vouchers, so Ethereum can't tell which escrow a return draws on. |

## 4. Ethereum

### 4.1 `list(token, decimals)`

Anyone may call it. It:

1. Reads `token.decimals()` with a `staticcall`. It refuses if the call fails or returns more than 255, and refuses
   the bounds of §3.1.
2. Is a no-op if the listing exists.
3. Stores `listings[id] = {token, decimals, shift, state: Active}`.
4. Emits `Listed(id, token, decimals, shift, wireDenom)`.

Listing is free apart from gas. The listing's escrow is created per route on the first send, so whoever sends first
pays for it. A listing fee is optional: the namespace is finite and listing harms no one else.

A token's decimals are read once. If an upgradeable token later changes `decimals()`, the listing keeps its stored
values. Amounts are base units on the wire, so only the display is affected.

### 4.2 Sending: `sendListed(msg, decimals)`

`SendTransferMsg.denom` is an `address`, so a new entry point names the listing by `(msg.denom, decimals)`. It
refuses in each of these cases:

- the listing does not exist or is paused, or the route does not accept listings;
- `amount % 10^shift != 0`, with `GnoSendNotWholeUnit`, as for governed tokens;
- the send would take the listing's escrow past `W = min((2^63 − 1) · 10^shift, 2^96 − 1)`:
  - every voucher of the listing on gno.land is backed by escrow here, so the listing's vouchers plus booked claims
    on gno.land are at most `escrow / 10^shift`;
  - so the `int64` limit of the window the lister chose is enforced **at the source**. Unlike the governed tier,
    a listed send that gno.land could not hold is refused before anything is escrowed;
- the send would exceed the listing's limits (§6).

Otherwise it escrows the amount and **checks that the escrow's balance went up by exactly that amount**. That refuses
tokens that charge a fee on transfer, and tokens that rebase within the transfer. Then it sends with the listing's
wire denom.

The send record, the refund meter and the refunds hold work as today, keyed by listing id instead of token address
(§4.4).

### 4.3 Receiving a return, and refunds

**A return from gno.land** arrives as `transfer/<client>/<token>:<decimals>:<shift>`. After stripping the prefix:

- A base denom that parses as a listing is looked up by its id. It must be tried before `Strings.tryParseAddress`,
  which would fail on it and fall through to the IBCERC20 lookup.
- The listing must exist. An unknown or non-canonical listing gets an error acknowledgement.
- The amount comes out of **the listing's own escrow**, and is refused if that escrow is short.

**A refund** (an error acknowledgement or a timeout of a listed send) parses the packet's own denom the same way and
pays from the listing's escrow. Today that path calls `mustHexStringToAddress(denom)`, which would revert on a listing
denom, so the listing parse must come first.

### 4.4 Escrow and state per listing

- **Escrow.** Each `(route, listing)` has its own escrow contract, a clone like today's per-route escrows, created on
  the first send. Today's checks on the escrow's balance then isolate listings by construction:
  - a forged release of listing A can't touch listing B's escrow or the governed escrow of the same token;
  - neither can a rebasing or blocklisting token.
- **Other state.** What the fork keys by `(route, token address)` is keyed by `(route, listing id)` for a listing:
  - limits and their buckets;
  - `reserved` escrow;
  - the refund meter;
  - parked refunds;
  - receive records.

  To touch little code, the listing id can be folded into an address-sized key used in place of the token address
  in those maps. ERC20 calls still go to the real token.

### 4.5 Contract size

`GnoICS20Transfer` is 24,303 bytes, 273 under Ethereum's 24,576-byte limit, so the listing logic cannot fit there:

- It goes in a new delegatecalled module, `GnoICS20Listings`, pinned by code hash like the other three. The module
  holds `list`, the parsing of a listing denom, escrow creation, the defaults and `sendListed`.
- The core only gains branches in the receive and refund paths that call into the module.
- Even those branches may need code moved out of the core first.

This ships as a kind 7 upgrade of the transfer contract. It does not have to be ready for gnoland-1's launch (§9).

## 5. gno.land

### 5.1 First receive of a listing

In `OnRecvPacket`, when the route has no configuration for the received denom and its base parses as a listing:

1. Refuse with an error acknowledgement if the route does not accept listings (§7), or the denom is not the
   canonical spelling, or `decimals > 18`, `shift > 28` or `decimals + shift > 255`. The sender is refunded on
   Ethereum.
2. Otherwise configure the denom from the listing defaults (§6.2) and continue as for a configured minted denom.
   The receive is whole units only, `ToUnits(amount, shift)`; then `CheckCredit`, booking and the voucher created
   with `decimals` by `ensureVoucher`.

The voucher's grc20 name and symbol come from the denom (gno.land does not know the token's symbol), plus the
listing's decimals, and are shown as unverified (§8).

Creating the voucher costs gas in the relayer's receive. If that matters, creation can move to the first claim,
which the claimer pays for. Receives only book claims, so no voucher is needed before then.

### 5.2 Sending back

No change. The voucher is burned and the wire amount carries `shift` zeros, as §5.5 already specifies. Ethereum
pays it from the listing's escrow (§4.3).

## 6. Limits

### 6.1 Ethereum (a listing's kind 4 defaults)

| Limit | Default |
|---|---|
| `shift` | The listing's shift, fixed |
| Largest receive per message (`maxPerMessage`) | 0 (none beyond the day cap) |
| Receive day cap (releases) | `max(escrow / 10, floor)`, recomputed at each window |
| Refund cap | Same rule as the day cap |
| Send range | `[10^shift, W]` (§4.2) |

### 6.2 gno.land (a listing's denom defaults)

| Setting | Default |
|---|---|
| Kind | `mint` |
| Decimals, Shift | From the denom |
| `SupplyCap` | `2^63 − 1`: the precision the lister chose is the cap |
| Day cap | New relative mode: `max(outstanding / 10, floor)` |
| Fee | 0 in the denom; see §6.3 |

### 6.3 Open choices

- **The floor.**
  - With the 10% rule alone, a listing is slow to start and slow to empty: one holder returning the whole escrow
    takes many days.
  - Any floor is in token units, whose value is unknown, and a floor at least as large as the escrow allows losing
    all of it in a day.
  - Proposal: floor = 1 unit of the listing. The relative rule then governs, and queued claims on gno.land are paid
    as the cap refills.
- **The fee.** A fee in an unknown token is worth nothing to the route's fee collector. Options:
  - none;
  - a flat claim fee in GNOT;
  - a fixed share of the amount.

## 7. Governance

- **Per route: accept listings or not.** Off by default at launch, or on. Turning it off refuses new sends and
  receives of every listing on that route. Returns and refunds still settle, as for a closed denom today.
- **Per listing: pause, delist, promote.**
  - A pause stops sends to gno.land only; returns never stop.
  - A delist also refuses new receives and leaves returns open.
  - A promotion sets explicit limits and a configuration, as for a governed token. Loosening waits 7 days, as usual.
- **Mechanism.** On gno.land these are operations of the generic transfer operation
  (`ibcgov.NewTransferOpRequest` / `transfer.GovCheck`), so `ibcgov` needs no new builder. On Ethereum they are
  governance decisions on the listing id.
- **Losses.** A loss of a listing is recorded and mirrored like any denom's, in base units, against that listing
  only.

## 8. Threats

| Threat | Bound |
|---|---|
| Forged packets (a broken light client) | Each listing's own escrow on Ethereum and its own vouchers on gno.land, drained at most 10% a day on each side (§6). Governed tokens and other listings are out of reach. |
| A hostile ERC20: reentrancy | The shared transient lock, as today. |
| A hostile ERC20: fee on transfer, rebasing | The balance-change check on send. A later negative rebase leaves that listing's escrow short, so its releases are refused and the gno.land sender is refunded. |
| A hostile ERC20: `transfer` that reverts or burns gas | Only its own packets are affected. A custom-error revert is an error ack. An empty revert or out-of-gas reverts the router call, so the packet stays pending and times out. Refunds that fail are parked per listing, as today. |
| Spoofed names ("USDC" from an unrelated token) | The asset's identity is the IBC denom hash. Renders, grc20reg entries and the UI mark listings unverified and show the token address and precision. |
| One token split into several assets | At most 19 listings per token. The UI shows which listing a voucher is and how much each holds. |
| Spam | Each listing is a finite pair whose cost falls on whoever uses it: one escrow per route on Ethereum and one denom per route on gno.land. |
| Precision too fine for the supply | The lister's choice. §4.2 refuses sends past the window at the source, so nothing is stuck. |

## 9. What gnoland-1 needs before deployment

None of this needs to be built before launch. The following ensures it can be added later by implementation
upgrades alone (transfer impl on gno.land, kind 7 on Ethereum) without a new proxy, `ibcgov` or wire format:

1. **Reserve the syntax in the ADR.** A base denom of the form `<token>:<decimals>:<shift>` is reserved for listings.
2. **Refuse that syntax in today's code.**
   - The v0 implementation already refuses an unconfigured denom with an error acknowledgement, so the sender is
     refunded on Ethereum. To check: that nothing parses such a base as an address or stores anything.
   - Governance must not be able to configure a governed denom with `:` in it. To check: `NewSetDenomRequest` and
     `GovCheck`.
3. **Route-level switch and per-listing operations.** Confirm that the generic transfer operation's field rules
   (`govop`) can carry them: a listing denom as a field value, an op name like `listings` or `listing pause`.
4. **Ethereum.** The kind 7 upgrade path and the module pattern are enough. Nothing in today's deployed storage
   layout blocks keying by listing id. To check: the fork's storage namespaces leave room for `listings` and the
   per-listing escrow map.

## 10. Alternatives considered

- **Lister chooses the precision on gno.land only.** Ethereum would not know the unit, so non-whole sends would only
  be refused after a round trip, and returns could not name a precision.
- **One voucher per token, with the precision a governance setting.** That is the governed tier, and leaves the
  original problem.
- **Fixed default caps for listings.** They mean nothing without a price. Relative caps bound the share lost per
  day whatever the token is worth.
- **A shared escrow per token across listings, with counters per listing.** Isolating listings would then rest on
  every path updating those counters correctly. Separate escrows isolate them by construction and reuse today's
  balance checks.
