# ADR 0009: Limited precision on int64 amounts, and the interfaces settled before deployment

- Status: Proposed
- Date: 2026-12-15
- Implements: gno ADR
  [`pr6375_ibc_ethereum`](https://github.com/gnolang/gno/blob/master/gno.land/adr/pr6375_ibc_ethereum.md)
  §5.5 and row R20 of §4.3, amended by gnolang/gno#6632.
- Supersedes: ADR 0005 on a chain without native `uint256`.
- Supersedes in part: ADR 0004 (amounts of a minted denom are in its unit;
  `ibcgov` reads no controls type; mirrored losses have their own balances)
  and ADR 0002 (the proxy's amounts are decimal strings; vouchers are keyed
  apart from denoms; holder operations).
- Depends on: ADR 0002, ADR 0004, ADR 0007.

## Context

gnoland-1 has `int64` amounts and grc20 v0 tokens, and its DEX takes `int64`
at every token boundary; native `uint256` (gnolang/gno#6387, #6388) is for new
chains only. The uint256 controls (#85, ADR 0005) cannot run there, so this
change reverts them; ADR 0005 stays as their design. An 18-decimal token
passes 2^63 − 1 at about 9.22 tokens, so the bridge keeps an Ethereum token
to a governed number of decimals on gno.land while the wire and Ethereum
keep all of them.

The transfer proxy is frozen once deployed and `ibcgov` is permanent. Anything
a later precision change would need from them must be in them from the start,
or the later change needs a new proxy, a new port, new vouchers and a new
governance realm. Everything here is pre-release: the aim is the final,
upgradeable setup for gnoland-1.

## Decision

This code line is the `int64` controls of 9a39aad (ADR 0004) with every later
PR kept, gno pinned to gnolang/gno#6375, and five pieces on top.

### 1. The unit (P1)

A minted denom's configuration has `Decimals` (0 to 18) and `Shift` (0 to 28): one
voucher base unit is 10^`Shift` base units of the token. Launch rule:
the gno ADR §5.5's: `Decimals = min(token decimals, 6)`, fewer for a token
whose whole supply would not fit 2^63 − 1 units at 6, and `token decimals −
28` for a token of more than 34 decimals, so the shift stays within 28;
`Shift = token decimals − Decimals`. Both are fixed by the denom's first
configuration (`checkSetDenom`, and the builder). At the packet boundary
(`controls.ToUnits`, `ToWire`, decimal-string work only):

- a receive is accepted only as a whole number of units, at most 2^96 − 1
  base units and 2^63 − 1 units; otherwise an error acknowledgement, and
  Ethereum refunds the whole amount;
- a voucher return burns `a` units and the packet carries `a` followed by
  `Shift` zeros; its refund mints `a` back;
- an escrowed (gno-native) denom has shift 0.

Every amount of the denom on the route is in units. The renders and the
transfer app's packet and route events give the shift beside it, and the
packet events the wire amount (`shift`, `wire_amount`); a refusal before the
amount is read, or of an amount that is not a whole number of units, leaves
the units (and before the denom is known, the shift) empty. The voucher's
grc20 `Transfer` events are in its base units, which are the units. No amount is summed
across denoms: the route counts denoms with losses instead
(`unrecovered_denoms`, `unresolved_denoms`, the latter a maintained counter).

### 2. `ibcgov` depends on no implementation's types (P2a)

- The parameters of a governance operation are named string fields
  (`gno.land/p/aib/ibc/ics20/govop/v0`): names ascending and unique, one
  encoding, at most 32 fields and 16,384 bytes, lists of at most 64, amounts
  canonical decimals of at most 78 digits, in every builder (the
  Ethereum-bound ones' amounts in base units included). These bounds are
  permanent.
- `ibcgov` reads route topology only, through `transfer.Routes()` (a
  `RouteView` the installed implementation answers: a client's route, a
  route's current and replaced clients, whether any route exists, whether an
  address is a fee collector). The proxies' continuity and fee-collector
  checks read the same view.
- The installed implementation answers `transfer.GovCheck` when a decision is
  built (a refusal panics) and recorded (a refusal spends it): the
  configuration and its unit, the accounting, the references a decision's
  amounts are in, a loss or an acceptance against the records as `GovApply`
  would (`Registry.Check` shares their checks), whether a void, restore,
  revocation, reopening or settlement names what it may act on, and whether a
  denom change loosens and so waits 7 days. What can change during the delay
  or depends on other state (a credit's receipt and acknowledgement,
  payability, the route's closure, a settlement's proven outcomes, the
  reopening's blockers, a cap's launch floor) is checked only when the
  decision executes, where a refusal spends it. `GovApply` re-checks
  everything.
- Every decision with amounts carries the implementation's unit stamp
  (`denom=shift`, sorted), recorded in the parameters and shown in the text;
  a stamp that no longer holds is refused at recording and execution. A
  reference that does not resolve is refused before a stamp is given.
- `ibcgov` keeps its delay rules, the syntax of its inputs, and its checks
  against the proxy's own denom registry (`DenomPath`, `IsVoucherKey`),
  which is frozen with the proxy.

### 3. Decimal strings at the proxy (P2b)

`Transfer`, `Logic.Transfer`, `VoucherSend` and `VoucherApprove` take amounts
as canonical decimal strings, and `VoucherBalanceOf` returns one. The
implementations read them with `ics20.ParseAmount64`. The proxy's store keeps
`int64`: it is the ledger of the coins and grc20 v0 tokens it holds; a wider
implementation keeps its own ledger in the extension store.

### 4. Vouchers named apart from denoms; one generic operation per side (P3)

- A voucher has a key: its denom's IBC denom for the first voucher, the IBC
  denom, `-` and 1 to 16 of a-z0-9 for a later one in another unit
  (`VoucherKeyOf`). The proxy records each voucher's denom (`VoucherDenom`),
  checks decimals per voucher, and every voucher entry point names it by its
  key. This line creates first vouchers only.
- `ibcgov.NewTransferOpRequest(route, op, fields)` decides an operation
  `ibcgov` has no builder for, always after 7 days, checked and stamped by
  the implementation and applied by it; the names of operations with their
  own builder are refused, and free-form values are shown inert. Its grammar
  is permanent: a name is 1 to 32 of a-z, 0-9, space, `-` and `_`; fields are
  `name=value` lines, names 1 to 32 of a-z, A-Z and 0-9, each once; `route`
  and `unit` are the builder's, counted within the format's bounds with the
  stamp.
- `transfer.HolderOp(op, params)` runs a named operation of an implementation
  that offers `HolderLogic`, with the caller as the holder; refused for a
  blocked holder or an implementation without it (this line has none).

### 5. Mirrored losses in base units (P4)

A loss Ethereum's transfer app paid out is recorded exactly in Ethereum's base
units (`RecordMirrorLoss`, a wide counter, at most 2^96 − 1 per loss; an
acceptance on mirrors at most 36 digits), in a
`Mirrored` balance per denom and per incident apart from the losses gno.land
owns, which stay in units. A mirror is resolved only by an accepted deficit,
also in base units (`AcceptMirror`). A route has an unresolved loss while
either balance is open; the reopening accepts both, each in its own unit, and
forms no sum across denoms: its batches return how many incidents they
accepted (internally; the decision's note and the route event give the
number of denoms left unresolved). Mirror decisions are stamped with
shift 0, and the renders give a mirror's amount as a decimal string with
shift 0 and each denom's mirrored balance beside its owned one.

### 6. Ethereum keeps the same unit

Ethereum's transfer app holds each token's unit on gno.land as the `shift` of
its limits (kind 4, gno-eth-ibc `feat/wire-unit`), refuses a send of an
Ethereum-native token that is not a whole multiple of 10^shift before
escrowing anything, and spends limits that cannot pass one unit. The
shift is never given by hand: `NewEthLimitsRequest` takes it from the route's
denom for the token (`transfer.Routes().TokenShift`: a minted denom's shift,
0 for a gno-native denom's GnoVoucher) and refuses a token gno.land does not
configure, so a denom is configured here first and its kind 4 follows. A
non-whole deposit no longer costs a round trip; gno.land's own refusal stays
for anything Ethereum's check does not cover. A later change of precision
keeps Ethereum's unit never finer than gno.land's: Ethereum first when the unit
gets coarser (a higher shift tightens, applied at once), gno.land first when
it gets finer (a lower shift loosens, after 7 days).

## Alternatives considered

- **Keep `ibcgov` on the v0 controls types**, and state that a later
  precision change also replaces the governance realm. Rejected by the owner
  (2026-12-14): `ibcgov` is permanent, and the bridge's governance history and
  epochs live in it.
- **Round on receive and keep the remainder.** Rejected in §5.5: nothing is
  rounded on either chain; a non-whole receive is refunded in full.
- **Leave Ethereum's contracts unchanged** and let a non-whole deposit bounce
  (an error acknowledgement and a refund). Rejected by the owner (2026-12-15):
  the send is refused at the source instead, with the unit governed by one
  source, gno.land's configuration.
- **Run the uint256 line on gnoland-1.** Needs #6387/#6388, which are for new
  chains only.

## Consequences

- The wire, Ethereum's escrow and the relayers are unchanged; Ethereum's
  transfer app gains the unit check and kind 4 its `shift`.
- A later implementation can change a denom's precision (a second voucher and
  a holder's conversion) without a new proxy or governance realm; how is open
  question 15 of the gno ADR.
- Governance must keep one unit within Ethereum's limits for each token (the
  runbook's step on a minted denom's unit), which gno.land cannot read.
- The monitors read amounts per denom with its shift, a mirror's as a decimal
  string, and must regenerate their governance catalog for the string-typed
  builders.

## Tests

Each rule has a test that fails without it: `controls/v0` (`unit_test`,
`gov_test`, `wide_test`, the loss and reopening tests), `govop/v0`,
`ics20/v0` (`TestParseAmount64`), the proxy tests (`TestVoucherDecimalsFixed`,
`TestSecondVoucherOfADenom`, `TestRoutesAskTheImplementation`,
`TestHolderOp`), and the filetests `z9zzz_route_unit` (the unit end to end,
stamps, refusals at build, recording and execution),
`z9zzzc_generic_operations` (a stand-in later implementation's operation and
holder operation), `z0cc_transfer_amount_string` and `z9d_route_voids_losses`
(mirrors apart from owned losses, past int64).
