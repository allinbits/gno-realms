// PKGPATH: gno.land/r/aib/main
package main

import (
	"testing"
	"time"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/aib/ibc/apps/transfer"
	_ "gno.land/r/aib/ibc/apps/transfer/impl/controls/v0"
	_ "gno.land/r/aib/ibc/core/impl/v0"
)

// Transfer takes its amount as a decimal string (ADR pr6375 §5.5: the proxy
// is frozen, and a later implementation may count in a wider type); this
// implementation refuses one that is not a positive canonical int64, before
// anything else is read.
func main(cur realm) {
	testing.SetRealm(testing.NewUserRealm(testutils.TestAddress("sender")))
	transfer.Transfer(cross(cur), "07-tendermint-1", "atone1user", "ugnot", "0100", uint64(time.Now().Add(time.Hour).Unix()), "")
}

// Error:
// amount "0100" is not a positive canonical decimal
