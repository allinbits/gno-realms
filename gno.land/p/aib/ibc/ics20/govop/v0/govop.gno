// Package govop is the format of a governance operation of the transfer app:
// the parameters gno.land/r/aib/ibc/ibcgov hands to the transfer proxy's
// GovCheck and GovApply, and that the installed transfer implementation reads
// (ADR pr6375 §5.5, "What is settled before deployment").
//
// ibcgov is permanent and the proxy is frozen, while the implementation is
// replaced by governed upgrades. So the parameters are named string fields,
// with no type of any implementation in them: an amount is a canonical
// decimal string, which a later implementation may read into a wider type,
// and a list is comma-separated. The implementation validates an operation
// against its own state; ibcgov checks only the syntax below.
package govop

import (
	"errors"
	"strconv"
	"strings"

	"gno.land/p/aib/encoding/wire/v0"
	"gno.land/p/aib/ibc/host/v0"
)

// The operations of the route controls (ADR pr6375 §7.1, §7.9, §7.12), with
// the fields each reads.
const (
	OpEnroll       = "enroll"       // route, to (fee collector), keys (router, ICS20 transfer, IBCAdmin)
	OpDenom        = "denom"        // route, denom, the configuration fields, unit
	OpCollector    = "collector"    // route, to
	OpRefuse       = "refuse"       // route, keys (Ethereum addresses)
	OpUnrefuse     = "unrefuse"     // route, keys (Ethereum addresses)
	OpVoid         = "void"         // route, keys, forged, incident
	OpRestore      = "restore"      // route, keys
	OpCredit       = "credit"       // route, key, denom, to, amount, unit
	OpSweep        = "sweep"        // route, keys, to
	OpLoss         = "loss"         // route, key, denom, amount, chain, incident, cause, unit
	OpRecapitalize = "recapitalize" // route, denom, amount, incident, unit
	OpRevokeRecap  = "revoke recap" // route, id
	OpReduce       = "reduce"       // route, key, amount, incident, unit
	OpAccept       = "accept"       // route, denom, amount, incident, unit
	OpSettle       = "settle"       // route, client (the retired client), items, incident, unit
	OpReplace      = "replace"      // route, client (the new client), height (the suspect interval start)
	OpReopen       = "reopen"       // route
)

// Field names.
const (
	Route    = "route"
	Denom    = "denom"
	Key      = "key"
	Keys     = "keys"   // comma-separated
	Client   = "client" // a client id
	Chain    = "chain"  // "gno" or "ethereum"
	Incident = "incident"
	Cause    = "cause"
	To       = "to" // a gno.land address
	Forged   = "forged"
	Amount   = "amount" // a canonical decimal
	ID       = "id"
	Items    = "items" // comma-separated "sequence:action:amount"
	Height   = "height"
	// Unit is the unit stamp of the operation's amounts: an opaque string the
	// implementation computes (GovCheck) and checks again when the operation
	// is recorded and applied, so an amount approved in one unit is never
	// applied in another (§5.5: a gno.land amount in a decision names its
	// unit). "" for an operation without amounts.
	Unit = "unit"

	// A denom's configuration (OpDenom); amounts in the denom's unit.
	Kind      = "kind" // "unescrow" or "mint"
	CapFloor  = "capFloor"
	SupplyCap = "supplyCap"
	Fee       = "fee"
	FeeFloor  = "feeFloor"
	SendMax   = "sendMax"
	SendMin   = "sendMin"
	RefundCap = "refundCap"
	Remote    = "remote" // the token's Ethereum address, lower case
	Decimals  = "decimals"
	Shift     = "shift"
)

const (
	// MaxKeys is the most packet keys, addresses or settlement items one
	// operation names.
	MaxKeys = 64
	// MaxFields is the most fields Params holds.
	MaxFields = 32
	// MaxSize is the most bytes an encoded Params takes.
	MaxSize = 16384
	// MaxAmountDigits bounds an amount's digits: 2^256 - 1 has 78.
	MaxAmountDigits = 78
)

// Params are an operation's parameters: named string fields.
type Params struct {
	names, values []string
}

// New returns params holding the pairs name, value, name, value...; it
// panics on an odd count.
func New(pairs ...string) Params {
	if len(pairs)%2 != 0 {
		panic("govop: name without value")
	}
	var p Params
	for i := 0; i < len(pairs); i += 2 {
		p = p.With(pairs[i], pairs[i+1])
	}
	return p
}

// With returns p with field name set to value (a copy: p is not changed).
func (p Params) With(name, value string) Params {
	names := append([]string(nil), p.names...)
	values := append([]string(nil), p.values...)
	i := 0
	for i < len(names) && names[i] < name {
		i++
	}
	if i < len(names) && names[i] == name {
		values[i] = value
		return Params{names, values}
	}
	names = append(names[:i], append([]string{name}, names[i:]...)...)
	values = append(values[:i], append([]string{value}, values[i:]...)...)
	return Params{names, values}
}

// Get is field name, ok false if p has none.
func (p Params) Get(name string) (string, bool) {
	for i, n := range p.names {
		if n == name {
			return p.values[i], true
		}
	}
	return "", false
}

// Str is field name, "" if p has none.
func (p Params) Str(name string) string {
	v, _ := p.Get(name)
	return v
}

// Names lists p's field names in ascending order.
func (p Params) Names() []string { return append([]string(nil), p.names...) }

// Encode writes p: the field count, then each name and value, names in
// strictly ascending order, so equal parameters encode equally.
func (p Params) Encode() []byte {
	w := wire.NewWriter().Uvarint(uint64(len(p.names)))
	for i, n := range p.names {
		w.Str(n).Str(p.values[i])
	}
	return w.Bytes()
}

// Decode reads what Encode writes, refusing anything else: names out of
// order or repeated, an empty name, too many fields, trailing bytes, a
// length or count written in more bytes than it needs.
func Decode(bz []byte) (Params, error) {
	if len(bz) > MaxSize {
		return Params{}, errors.New("govop: params above " + strconv.Itoa(MaxSize) + " bytes")
	}
	r := wire.NewReader(bz)
	n := r.Uvarint()
	if r.Err() == nil && n > MaxFields {
		return Params{}, errors.New("govop: more than " + strconv.Itoa(MaxFields) + " fields")
	}
	var p Params
	for i := uint64(0); i < n && r.Err() == nil; i++ {
		name, value := r.Str(), r.Str()
		if r.Err() != nil {
			break
		}
		if name == "" || (len(p.names) > 0 && name <= p.names[len(p.names)-1]) {
			return Params{}, errors.New("govop: field names must be non-empty and strictly ascending")
		}
		p.names = append(p.names, name)
		p.values = append(p.values, value)
	}
	if err := r.Err(); err != nil {
		return Params{}, errors.New("govop: " + err.Error())
	}
	if !r.Done() {
		return Params{}, errors.New("govop: trailing bytes")
	}
	// The wire reader takes a varint longer than it need be: only the
	// encoding Encode writes is taken, so equal parameters have one
	// encoding.
	if string(p.Encode()) != string(bz) {
		return Params{}, errors.New("govop: not the canonical encoding")
	}
	return p, nil
}

// IsAmount reports whether s is an amount as an operation carries it:
// decimal digits with no sign and no leading zero ("0" itself is one), at
// most MaxAmountDigits.
func IsAmount(s string) bool {
	if s == "" || len(s) > MaxAmountDigits || (len(s) > 1 && s[0] == '0') {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// IsPositiveAmount reports whether s is an amount above zero.
func IsPositiveAmount(s string) bool { return IsAmount(s) && s != "0" }

// List splits a comma-separated field, "" giving none.
func List(s string) []string {
	if s == "" {
		return nil
	}
	return strings.Split(s, ",")
}

// PacketKey is the key of a packet on a client: the client id, "/", and the
// sequence in 20 decimal digits, so keys sort by sequence.
func PacketKey(clientID string, sequence uint64) string {
	s := strconv.FormatUint(sequence, 10)
	return clientID + "/" + strings.Repeat("0", 20-len(s)) + s
}

// ParsePacketKey splits a packet key; ok is false for anything else,
// including a client part that is not a valid client identifier and a
// sequence of 0.
func ParsePacketKey(key string) (clientID string, sequence uint64, ok bool) {
	i := strings.LastIndex(key, "/")
	if i <= 0 || len(key)-i-1 != 20 {
		return "", 0, false
	}
	if host.ClientIdentifierValidator(key[:i]) != nil {
		return "", 0, false
	}
	seq, err := strconv.ParseUint(key[i+1:], 10, 64)
	if err != nil || seq == 0 {
		return "", 0, false
	}
	return key[:i], seq, true
}
