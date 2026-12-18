package transfer

// IBC transfer events
const (
	EventTypeTimeout  = "timeout"
	EventTypePacket   = "fungible_token_packet"
	EventTypeTransfer = "ibc_transfer"
	EventTypeDenom    = "denomination"

	AttributeKeySender         = "sender"
	AttributeKeyReceiver       = "receiver"
	AttributeKeyDenom          = "denom"
	AttributeKeyDenomHash      = "denom_hash"
	AttributeKeyAmount         = "amount"
	AttributeKeyRefundReceiver = "refund_receiver"
	AttributeKeyRefundTokens   = "refund_tokens"
	AttributeKeyAckSuccess     = "success"
	AttributeKeyAck            = "acknowledgement"
	AttributeKeyAckError       = "error"
	AttributeKeyMemo           = "memo"
	// On an Ethereum route (ADR pr6375 §5.5), the packet-level events
	// (fungible_token_packet, transfer, timeout) give amount in the denom's
	// units, with the denom's shift and the packet's amount in the token's
	// base units, wire_amount = amount followed by shift zeros. A refused
	// receive whose amount is not a whole number of units gives no amount.
	// Every amount of a route_ event is in units.
	AttributeKeyShift      = "shift"
	AttributeKeyWireAmount = "wire_amount"
)
