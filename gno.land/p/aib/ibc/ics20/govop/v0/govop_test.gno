package govop

import (
	"strings"
	"testing"

	"gno.land/p/aib/encoding/wire/v0"
)

func TestEncodeCanonical(t *testing.T) {
	// The order fields are set in does not matter: names are kept sorted,
	// so equal parameters encode equally.
	a := New(Route, "ethereum-1", Amount, "5", Denom, "ugnot")
	b := New(Denom, "ugnot", Route, "ethereum-1").With(Amount, "7").With(Amount, "5")
	if string(a.Encode()) != string(b.Encode()) {
		t.Fatal("equal parameters encode differently")
	}
	got, err := Decode(a.Encode())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(got.Names(), ",") != "amount,denom,route" || got.Str(Amount) != "5" || got.Str(Route) != "ethereum-1" {
		t.Fatalf("decoded %v", got.Names())
	}
	if _, ok := got.Get(Key); ok || got.Str(Key) != "" {
		t.Fatal("an absent field")
	}
	// With copies: the original is unchanged.
	c := a.With(Amount, "9")
	if a.Str(Amount) != "5" || c.Str(Amount) != "9" {
		t.Fatal("With changed its receiver")
	}
	if _, err := Decode(New().Encode()); err != nil {
		t.Fatalf("no fields: %v", err)
	}
}

func TestDecodeRefuses(t *testing.T) {
	enc := func(pairs ...string) []byte {
		w := wire.NewWriter().Uvarint(uint64(len(pairs) / 2))
		for _, s := range pairs {
			w.Str(s)
		}
		return w.Bytes()
	}
	good := New(Route, "r").Encode()
	cases := []struct {
		name string
		bz   []byte
		want string
	}{
		{"out of order", enc("route", "r", "denom", "d"), "strictly ascending"},
		{"repeated", enc("denom", "a", "denom", "b"), "strictly ascending"},
		{"empty name", enc("", "x"), "strictly ascending"},
		{"trailing byte", append(append([]byte(nil), good...), 0), "trailing bytes"},
		{"truncated", good[:len(good)-1], "govop: "},
		{"too many fields", wire.NewWriter().Uvarint(MaxFields + 1).Bytes(), "more than 32 fields"},
		{"too large", make([]byte, MaxSize+1), "above 16384 bytes"},
		// A varint padded with a continuation byte, in each prefix: the
		// field count, a name's length, a value's length.
		{"padded count", []byte{0x80, 0x00}, "not the canonical encoding"},
		{"padded name length", []byte{0x01, 0x81, 0x00, 'a', 0x01, 'x'}, "not the canonical encoding"},
		{"padded value length", []byte{0x01, 0x01, 'a', 0x81, 0x00, 'x'}, "not the canonical encoding"},
	}
	for _, c := range cases {
		_, err := Decode(c.bz)
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: %v, want %q", c.name, err, c.want)
		}
	}
}

func TestIsAmount(t *testing.T) {
	for _, s := range []string{"0", "1", "9223372036854775808", strings.Repeat("9", MaxAmountDigits)} {
		if !IsAmount(s) {
			t.Errorf("%q refused", s)
		}
	}
	for _, s := range []string{"", "01", "-1", "+1", "1.0", "1e3", " 1", strings.Repeat("9", MaxAmountDigits+1)} {
		if IsAmount(s) {
			t.Errorf("%q taken", s)
		}
	}
	if IsPositiveAmount("0") || !IsPositiveAmount("1") {
		t.Fatal("IsPositiveAmount")
	}
}

func TestPacketKey(t *testing.T) {
	k := PacketKey("ethereum-1", 42)
	if k != "ethereum-1/00000000000000000042" {
		t.Fatal(k)
	}
	if c, seq, ok := ParsePacketKey(k); !ok || c != "ethereum-1" || seq != 42 {
		t.Fatalf("%s %d %v", c, seq, ok)
	}
	for _, bad := range []string{"ethereum-1/42", "ethereum-1/00000000000000000000", "/00000000000000000001", "x/00000000000000000001", "ethereum-1/0000000000000000000a"} {
		if _, _, ok := ParsePacketKey(bad); ok {
			t.Errorf("%q taken", bad)
		}
	}
	if len(List("")) != 0 || strings.Join(List("a,b"), "|") != "a|b" {
		t.Fatal("List")
	}
}
