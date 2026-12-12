// Package ics20 holds the ICS-20 fungible token transfer types shared by the
// transfer realm and its implementations: denominations with their trace,
// the packet data and its protobuf codec.
package ics20

import (
	"crypto/sha256"
	"encoding/hex"
	"strings"

	"gno.land/p/aib/ibc/host/v0"
	"gno.land/p/aib/ibc/types/v0"
	"gno.land/p/nt/ufmt/v0"
	"gno.land/p/onbloc/int256/v0"
	"gno.land/p/onbloc/json/v0"
)

// Denom holds the base denom of a Token and a trace of the chains it was sent
// through.
// denomPrefix is the prefix of IBC voucher denominations ("ibc/<hash>").
const denomPrefix = "ibc"

type Denom struct {
	// the base token denomination
	Base string
	// the trace of the token
	Trace []Hop
}

// NewDenom creates a new Denom instance given the base denomination and a
// variable number of hops.
func NewDenom(base string, trace ...Hop) Denom {
	return Denom{
		Base:  base,
		Trace: trace,
	}
}

// ValidateBasic performs a basic validation of the Denom fields.
func (d Denom) ValidateBasic() error {
	// NOTE: base denom validation cannot be performed as each chain may define
	// its own base denom validation
	if strings.TrimSpace(d.Base) == "" {
		return ufmt.Errorf("base denomination cannot be blank")
	}

	for _, hop := range d.Trace {
		if err := hop.ValidateBasic(); err != nil {
			return ufmt.Errorf("invalid trace")
		}
	}

	return nil
}

// IsNative returns true if the denomination is native, thus containing no
// trace history.
func (d Denom) IsNative() bool {
	return len(d.Trace) == 0
}

// Path returns the full denomination according to the ICS20 specification:
// trace + "/" + baseDenom
// If there exists no trace then the base denomination is returned.
func (d Denom) Path() string {
	if d.IsNative() {
		return d.Base
	}

	// Size the builder first: gno's append grows a slice to the exact length
	// it needs, so writing hop by hop copied the path once per hop.
	n := len(d.Base)
	for _, t := range d.Trace {
		n += len(t.PortId) + len(t.ClientId) + 2
	}
	var sb strings.Builder
	sb.Grow(n)
	for _, t := range d.Trace {
		sb.WriteString(t.PortId)
		sb.WriteByte('/')
		sb.WriteString(t.ClientId)
		sb.WriteByte('/')
	}
	sb.WriteString(d.Base)
	return sb.String()
}

// HasPrefix returns true if the first element of the trace of the denom
// matches the provided portId and clientId.
func (d Denom) HasPrefix(portID, clientID string) bool {
	// if the denom is native, then it is not prefixed by any port/channel pair
	if d.IsNative() {
		return false
	}
	return d.Trace[0].PortId == portID && d.Trace[0].ClientId == clientID
}

// Hash returns the hex bytes of the SHA256 hash of the Denom fields using the
// following formula:
//
// hash = sha256(trace + "/" + baseDenom)
func (d Denom) Hash() []byte {
	hash := sha256.Sum256([]byte(d.Path()))
	return hash[:]
}

func (d Denom) HashHex() string {
	return strings.ToUpper(hex.EncodeToString(d.Hash()))
}

// IBCDenom a coin denomination for an ICS20 fungible token in the format
// 'ibc/{hash(trace + baseDenom)}'. If the trace is empty, it will return the
// base denomination.
func (d Denom) IBCDenom() string {
	if d.IsNative() {
		return d.Base
	}
	return ufmt.Sprintf("%s/%s", denomPrefix, d.HashHex())
}

// Implements jsonpage.JSONRenderer
func (d Denom) RenderJSON() *json.Node {
	return json.ObjectNode("", map[string]*json.Node{
		"base":  json.StringNode("", d.Base),
		"path":  json.StringNode("", d.Path()),
		"denom": json.StringNode("", d.IBCDenom()),
	})
}

func (d Denom) MarshalJSON() []byte {
	return []byte(d.RenderJSON().String())
}

// ExtractDenomFromPath returns the denom from the full path, its hops'
// client ids in the SDK's {type}-{N} format.
func ExtractDenomFromPath(fullPath string) Denom {
	return ExtractDenomFromPathFunc(fullPath, types.IsValidClientID)
}

// EthereumHop is the hop grammar of an Ethereum route whose ICS26 router
// names gno.land's client routerClient: a hop's client id is an SDK client
// id ({type}-{N}), one the router generated ("client-N"), or routerClient
// itself, so a gno-native token returning as "transfer/gnoland/ugnot" has
// its hop. Any other custom router id is no hop: the custom grammar (4 to 128
// characters) also takes an ERC20 address, a bech32 account or "pool", so
// "transfer/client-0/gamm/pool/1" would parse as a hop (gamm, pool) and a base
// "1". Left in the base, such a part makes it slashed, which the route
// refuses.
func EthereumHop(routerClient string) func(string) bool {
	return func(id string) bool {
		return types.IsValidClientID(id) || types.IsValidRouterClientID(id) &&
			(id == routerClient || strings.HasPrefix(id, types.RouterClientIDPrefix))
	}
}

// ExtractDenomFromPathFunc is ExtractDenomFromPath with the client ids of the
// hops recognized by isClientID: on an Ethereum route, EthereumHop.
func ExtractDenomFromPathFunc(fullPath string, isClientID func(string) bool) Denom {
	denomSplit := strings.Split(fullPath, "/")

	if denomSplit[0] == fullPath {
		return Denom{
			Base: fullPath,
		}
	}

	var (
		trace          []Hop
		baseDenomSlice []string
	)

	length := len(denomSplit)
	for i := 0; i < length; i += 2 {
		// The IBC specification does not guarantee the expected format of the
		// destination port or destination channel identifier. A short term
		// solution to determine base denomination is to expect the channel
		// identifier to be the one ibc-go specifies. A longer term solution is to
		// separate the path and base denomination in the ICS20 packet. If an
		// intermediate hop prefixes the full denom with a channel identifier
		// format different from our own, the base denomination will be incorrectly
		// parsed, but the token will continue to be treated correctly as an IBC
		// denomination. The hash used to store the token internally on our chain
		// will be the same value as the base denomination being correctly parsed.
		if i < length-1 && length > 2 && isClientID(denomSplit[i+1]) {
			trace = append(trace, NewHop(denomSplit[i], denomSplit[i+1]))
		} else {
			baseDenomSlice = denomSplit[i:]
			break
		}
	}

	base := strings.Join(baseDenomSlice, "/")

	return Denom{
		Base:  base,
		Trace: trace,
	}
}

// Hop defines a port ID, client ID pair specifying a unique "hop" in a trace
type Hop struct {
	PortId   string
	ClientId string
}

// NewHop creates a Hop with the given port ID and client ID.
func NewHop(portID, clientID string) Hop {
	return Hop{portID, clientID}
}

// ValidateBasic performs a basic validation of the Hop fields.
func (h Hop) ValidateBasic() error {
	if err := host.PortIdentifierValidator(h.PortId); err != nil {
		return ufmt.Errorf("invalid hop source port ID %s", h.PortId)
	}
	if err := host.ClientIdentifierValidator(h.ClientId); err != nil {
		return ufmt.Errorf("invalid hop source client ID %s", h.ClientId)
	}

	return nil
}

// String returns the Hop in the format:
// <portID>/<clientID>
func (h Hop) String() string {
	return ufmt.Sprintf("%s/%s", h.PortId, h.ClientId)
}

// ValidateBasicEthereum validates the packet data of an Ethereum route whose
// ICS26 router names gno.land's client routerClient, by the route's own rules
// alone (the SDK's ValidateBasic stays every other route's): the amount
// strictly positive, the sender set, the denom's hops recognized by
// EthereumHop(routerClient) and checked by the router's client id grammar
// (an ICS24 identifier or a router client id of up to 128 characters), and
// its base set. The receiver is not
// checked: an Ethereum route books a receive whose receiver is no address,
// blank included, as an owed sweep entry (ADR pr6375 §6.8, §7.1). It returns
// the denom it parsed.
func (f FungibleTokenPacketData) ValidateBasicEthereum(routerClient string) (Denom, error) {
	amount, err := int256.FromDecimal(f.Amount)
	if err != nil {
		return Denom{}, ufmt.Errorf("unable to parse transfer amount %q: %v", f.Amount, err)
	}
	if amount.Sign() != 1 {
		return Denom{}, ufmt.Errorf("amount must be strictly positive: got %s", amount)
	}
	if strings.TrimSpace(f.Sender) == "" {
		return Denom{}, ufmt.Errorf("sender address cannot be blank")
	}
	d := ExtractDenomFromPathFunc(f.Denom, EthereumHop(routerClient))
	if strings.TrimSpace(d.Base) == "" {
		return Denom{}, ufmt.Errorf("base denomination cannot be blank")
	}
	for _, h := range d.Trace {
		if host.PortIdentifierValidator(h.PortId) != nil {
			return Denom{}, ufmt.Errorf("invalid hop source port ID %s", h.PortId)
		}
		if host.ClientIdentifierValidator(h.ClientId) != nil && !types.IsValidRouterClientID(h.ClientId) {
			return Denom{}, ufmt.Errorf("invalid hop source client ID %s", h.ClientId)
		}
	}
	return d, nil
}
