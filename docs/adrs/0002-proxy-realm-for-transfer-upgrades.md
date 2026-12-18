# ADR 0002: Proxy realm for upgradeable transfer app

- Status: Accepted
- Date: 2026-10-05
- Issue: [#22](https://github.com/allinbits/gno-realms/issues/22) (Use proxy realms)
- Plan: [`docs/upgradability-plan.md`](../upgradability-plan.md), §5.3
- Depends on: [ADR 0001](./0001-proxy-realm-for-core-upgrades.md)
- Superseded in part by: [ADR 0009](./0009-limited-precision-on-int64.md)
  (amounts are decimal strings at the proxy; vouchers are keyed apart from
  denoms; holder operations)
- Deciders: @tbruyelle

## Context

`gno.land/r/aib/ibc/apps/transfer` has the same immutability problem as core,
and the things bound to its path are the ones holding user funds:

1. **Realm address.** Native coins are escrowed at the realm's address and
   released with a `RealmSend` banker from `rlm.Address()`; GRC20 escrow is a
   `TransferFrom` to `cur.Address()`, which users pre-approve for that exact
   address.
2. **Voucher tokens.** Each IBC denom received gets a `grc20` token created by
   the transfer realm and registered in `grc20reg` under
   `gno.land/r/aib/ibc/apps/transfer.<SYMBOL>`; `grc20reg.Register` requires the
   key to start with the caller's path. Holders' balances and DeFi integrations
   are keyed on it, and the `PrivateLedger` that mints and burns is a capability
   held by the realm that created the token.
3. **Core app registry.** The realm value registered under port `transfer` is
   what core calls back; core refuses a second registration for the port.
4. **Event `pkg_path`** for the transfer events (`transfer`, `packet`, `timeout`,
   `denom`), used by the render pages and tooling.

A new transfer realm at a new path would strand escrowed funds and approvals,
start with empty voucher ledgers, and could not take the port.

## Decision

Apply ADR 0001 to the transfer realm: `gno.land/r/aib/ibc/apps/transfer` is a
permanent proxy, the ICS-20 logic lives in an implementation realm under
`gno.land/r/aib/ibc/apps/transfer/impl/` and is invoked non-crossing. The
plain ICS-20 logic is `impl/ics20/v0`, which registers nothing; the installed
implementation is `impl/controls/v0`, which wraps it (`New(ics20.New(s), s)`)
and puts every router client (`core.IsRouterClient`: one whose counterparty
is an ICS26 router, Ethereum's today) under the route controls (ADR 0004).
It declares the plain app it wraps when it registers (`RegisterImpl`'s
`wraps`), which makes that realm a bridge realm without any list naming its
version. A wrapper
sees the inner logic only through `Logic` and shares the proxy's store as one
of the proxy's implementations: the store capability flows through the
forwarded calls. The lifecycle (`RegisterImpl`, `UpdateImpl` with
`OnInstall`, bootstrap auto-activation, `NewUpdateImplProposalRequest`,
`ImplPath`/`ImplVersion`, `Render` forwarded to the implementation) and the
gating by `p/aib/authority` are the same as in ADR 0001 and are not repeated
here.

### Frozen surface

1. **User entry points** with their current signatures: `Transfer`,
   `VoucherSend`, `VoucherApprove`; the read helpers `VoucherBalanceOf`,
   `VoucherSymbol`, `GRC20Alias`; `Render`. Logic-bearing ones forward
   non-crossing to the implementation.
2. **The direct-user-call guard stays in the proxy.** `Transfer` refuses any
   caller but a direct user call before delegating, since the packet sender is
   the tx origin and `OriginSend` describes coins that landed at the proxy. The
   proxy reads the envelope (`unsafe.OriginSend()`) and forwards it as `sent`;
   the non-crossing forward preserves `cur.Previous()` and the tx-level facts,
   so the implementation classifies the denom and checks `sent` against it. The
   sends it authorizes for `OnSendPacket` live in the proxy's store
   (`SetPending*`/`ConsumePending*` accessors), and the proxy clears them on
   every exit path of `Transfer`.
3. **`App` implementing `app.IBCApp`**, registered once in `init` as today.
   Each callback keeps its core-caller assertion (PR #60) in the proxy and
   forwards non-crossing.
4. **Administration stays in the proxy**: authority membership, the blocklist
   (`BlockAddress`/`UnblockAddress`/`IsBlocked`), the proposal constructors.
   The implementation checks the blocklist through `IsBlocked` where the
   sender or receiver is known, inside the packet data.
5. **Store owned by the proxy**, exposed as the `Store` interface: the
   denominations, the per-client escrow accounting, the voucher tokens (with
   their `PrivateLedger`, never returned to callers), the voucher id sequence
   and the three pending slots. Mutators are gated on
   `rlm.IsCurrent() && rlm.PkgPath() == PkgPath`; rendering reads through
   read-only views of the trees (the voucher view hands out the `*grc20.Token`,
   not the entry holding the ledger).
6. **Value-moving services in the proxy**, as gated `Store` methods:
   `EscrowGRC20`, `UnescrowGRC20` and `UnescrowNative` (check, move, debit, so
   the accounting never desyncs from the balances), `TransferGRC20From` (a
   payment that never rests in the proxy, such as a GRC20 route fee from the
   sender's allowance to the collector, with no accounting), `GetOrCreateVoucher`
   (token creation and `grc20reg.Register(cross(rlm), ...)`), `MintVoucher`
   and `BurnVoucher`. They work because the current realm is the proxy, the
   token's home realm; the ledger pointer is only ever used inside proxy code.
7. **Gated `Emit*` wrappers** for the four transfer event types.
8. **Shared types in `/p/`**: `Denom`, `Hop`, `Token` and
   `FungibleTokenPacketData` move to `gno.land/p/aib/ibc/ics20/v0`, since an
   implementation cannot construct another realm's types.
9. **Render** forwarded to the implementation, as for core; the routes the e2e
   suite and tooling read are pinned by the `z0e` filetest, and
   `impl/ics20/v0` exports its `Renderer` for reuse (`NewRendererVia` takes
   the client a voucher's "send back" link goes through, which the route
   controls point at a route's current client).

### `Logic`

The four IBC callbacks plus the user-side logic of `Transfer`, in the
non-crossing form, with `Version()` and `OnInstall` as in ADR 0001:

```gno
type Logic interface {
    Version() string
    OnInstall(_ int, rlm realm, prevPath, prevVersion string)
    Render(path string) string
    Transfer(_ int, rlm realm, sent []chain.Coin, clientID, receiver, denom, amount string, timeoutTimestamp uint64, memo string) (types.MsgSendPacket, uint64)
    OnSendPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) error
    OnRecvPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) types.RecvPacketResult
    OnTimeoutPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, payload types.Payload) error
    OnAcknowledgementPacket(_ int, rlm realm, sourceClient, destinationClient string, sequence uint64, acknowledgement []byte, payload types.Payload) error
}
```

`Transfer`'s amount is a decimal string, which the implementation reads into
the type it counts in, and an implementation may offer holder operations
through the optional `HolderLogic`, which the proxy's `HolderOp` runs (gno ADR
pr6375 §5.5: the proxy is frozen, and a later implementation may count in a
wider type or convert between two vouchers of a denom). A voucher is named by
its key, apart from its denom (`GetOrCreateVoucher(denom, key, decimals)`).

The callbacks mirror `p/aib/ibc/app.IBCApp` in the non-crossing form. The
implementation holds the denom tracing, escrow and refund rules, and decides what
to mint, burn, escrow or release; the proxy performs the movement.

### What an implementation may and may not do

As in ADR 0001: it runs as the proxy, uses only the store accessors, the
value-moving services and the `Emit*` wrappers, exports nothing that mutates,
writes no params and emits nothing on its own path, keeps no state of its own,
and its `init` only registers.

## Consequences

Positive:

- Escrowed coins, GRC20 escrow, user approvals, voucher ledgers and the
  `grc20reg` keys survive an upgrade because the proxy's address and path never
  change and the ledgers never leave it. The port registration in core is the
  proxy forever, which is why core needs no `ReplaceApp` (issue #59).
- A transfer upgrade is an ordinary implementation upgrade: same runbook, same
  authority, no counterparty or relayer involvement.

Negative:

- **Frozen surface**, including the user entry points. Interface-typed
  parameters are not available here (the arguments are scalars for `MsgCall`),
  so a new user-facing operation after mainnet means a new entry realm. The
  pre-mainnet freeze review covers this list.
- **The active implementation is fully trusted** with escrow and voucher
  supply, gated by the same authority as core's.

Neutral:

- The gno test harness instantiates the proxy a second time when it loads the
  implementation realm, whose import of the proxy resolves outside the package
  under test; the proxy's `init` therefore skips the port registration when
  `core.AppPkgPath` already names it. On chain `init` runs once.

## Alternatives considered

- **No proxy, redeploy a new app at a new path and port.** Funds and approvals
  stranded in the old realm, new empty voucher tokens, no way to take the
  `transfer` port. Rejected.
- **Keep the ICS-20 logic in the proxy and only make core upgradeable.** The
  transfer rules (denom tracing, refund paths, blocklist behavior) are at least
  as likely to need fixes as the core lifecycle, and the proxy surface needed to
  make them swappable later cannot be added after deploy. Rejected.
- **Ledgers in the implementation realm.** A `PrivateLedger` created by an
  implementation would be that realm's capability and would be lost at the next
  switch; `grc20reg` keys would also carry the implementation path. Rejected,
  as onbloc did for the same reason.

## References

- ADR 0001 for the mechanism, the attribution facts and the versioning layout.
- onbloc `gno-ibc` `apps/ucs03_zkgm`: voucher ledgers kept in the app proxy "so
  their mint/burn rights survive impl upgrades" (`voucher.gno`).
- `docs/resources/gno-security-guide.md`: `CallerTeller` pinned to the token's
  home realm; `/p/` methods on foreign receivers as capabilities.
