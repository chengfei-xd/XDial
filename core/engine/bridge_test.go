package engine

import (
	"bytes"
	"context"
	"encoding/binary"
	"net"
	"net/http"
	"testing"
	"time"

	"sslcon/proto"
	"sslcon/session"

	"go.uber.org/atomic"
	"gvisor.dev/gvisor/pkg/tcpip/header"
)

func TestNewVPNBridgeRejectsIPv6Address(t *testing.T) {
	if _, err := NewVPNBridge("2001:db8::1", 1400); err == nil {
		t.Fatal("NewVPNBridge accepted an IPv6 tunnel address")
	}
}

func TestVPNBridgeDialTCPRejectsIPv6Destination(t *testing.T) {
	bridge, err := NewVPNBridge("10.0.0.2", 1400)
	if err != nil {
		t.Fatalf("NewVPNBridge: %v", err)
	}
	defer bridge.Close()

	if _, err := bridge.DialTCP(context.Background(), "[2001:db8::1]:443"); err == nil {
		t.Fatal("DialTCP accepted an IPv6 destination")
	}
}

func TestVPNBridgeReleasesEveryConsumedInboundPayload(t *testing.T) {
	bridge, err := NewVPNBridge("10.0.0.2", 1400)
	if err != nil {
		t.Fatalf("NewVPNBridge: %v", err)
	}
	defer bridge.Close()

	released := make(chan *proto.Payload, 3)
	bridge.releaseIn = func(payload *proto.Payload) {
		released <- payload
	}
	sess := &session.ConnSession{
		CloseChan: make(chan struct{}),
		PayloadIn: make(chan *proto.Payload, 3),
	}
	go bridge.vpnToStack(sess)
	defer close(sess.CloseChan)

	invalid := &proto.Payload{Type: 0x07, Data: []byte{1}}
	empty := &proto.Payload{Type: 0x00}
	validBranch := &proto.Payload{Type: 0x00, Data: []byte{0x45}}
	sess.PayloadIn <- invalid
	sess.PayloadIn <- empty
	sess.PayloadIn <- validBranch

	for index, want := range []*proto.Payload{invalid, empty, validBranch} {
		select {
		case got := <-released:
			if got != want {
				t.Fatalf("release %d got %p, want %p", index, got, want)
			}
		case <-time.After(time.Second):
			t.Fatalf("timed out waiting for release %d", index)
		}
	}
	if got := len(released); got != 0 {
		t.Fatalf("received %d extra releases", got)
	}
	if stats := bridge.Stats(); stats.DownPackets != 1 || stats.DownBytes != 1 {
		t.Fatalf("downstream stats = %+v, want 1 packet and 1 byte", stats)
	}
}

func TestVPNBridgeStopsWhenPayloadInIsClosed(t *testing.T) {
	bridge, err := NewVPNBridge("10.0.0.2", 1400)
	if err != nil {
		t.Fatalf("NewVPNBridge: %v", err)
	}
	defer bridge.Close()

	sess := &session.ConnSession{
		CloseChan: make(chan struct{}),
		PayloadIn: make(chan *proto.Payload),
	}
	close(sess.PayloadIn)

	done := make(chan struct{})
	go func() {
		bridge.vpnToStack(sess)
		close(done)
	}()

	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("vpnToStack did not stop after PayloadIn closed")
	}
}

func extractTCPMSSFromIPv4Packet(t *testing.T, raw []byte) uint16 {
	t.Helper()
	ip := header.IPv4(raw)
	if ip.TransportProtocol() != header.TCPProtocolNumber {
		t.Fatalf("expected TCP packet, got protocol %d", ip.TransportProtocol())
	}
	tcpHdr := header.TCP(ip.Payload())
	opts := tcpHdr.Options()
	for i := 0; i < len(opts); {
		kind := opts[i]
		switch kind {
		case 0: // EOL
			t.Fatalf("TCP SYN missing MSS option: %x", opts)
		case 1: // NOP
			i++
		default:
			if i+1 >= len(opts) {
				t.Fatalf("truncated TCP option at %d", i)
			}
			length := int(opts[i+1])
			if length < 2 || i+length > len(opts) {
				t.Fatalf("invalid TCP option length %d at %d", length, i)
			}
			if kind == 2 && length == 4 {
				return binary.BigEndian.Uint16(opts[i+2 : i+4])
			}
			i += length
		}
	}
	t.Fatalf("TCP SYN missing MSS option: %x", opts)
	return 0
}

func TestVPNBridgeSetMTUUpdatesTCPMSS(t *testing.T) {
	bridge, err := NewVPNBridge("10.0.0.2", 1400)
	if err != nil {
		t.Fatalf("NewVPNBridge: %v", err)
	}
	defer bridge.Close()

	sess := &session.ConnSession{
		CloseChan:      make(chan struct{}),
		PayloadIn:      make(chan *proto.Payload, 8),
		PayloadOutTLS:  make(chan *proto.Payload, 16),
		PayloadOutDTLS: make(chan *proto.Payload, 16),
		DtlsConnected:  atomic.NewBool(false),
	}
	defer close(sess.CloseChan)
	bridge.Start(sess)

	dialAndReadSYN := func(target string) []byte {
		ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
		defer cancel()
		go func() {
			_, _ = bridge.DialTCP(ctx, target)
		}()
		select {
		case pl := <-sess.PayloadOutTLS:
			return pl.Data
		case <-time.After(time.Second):
			t.Fatalf("timed out waiting for TCP SYN to %s", target)
			return nil
		}
	}

	syn1 := dialAndReadSYN("10.0.0.1:443")
	if got := extractTCPMSSFromIPv4Packet(t, syn1); got != 1400-40 {
		t.Fatalf("initial TCP SYN MSS = %d, want %d", got, 1400-40)
	}

	// Reject out-of-range MTU values without disturbing the active MTU.
	for _, bad := range []int{-1, 0, int(header.IPv4MinimumMTU) - 1, maxVPNBridgeMTU + 1} {
		if bridge.SetMTU(bad) {
			t.Fatalf("SetMTU(%d) unexpectedly succeeded", bad)
		}
	}
	if got := bridge.MTU(); got != 1400 {
		t.Fatalf("MTU after invalid updates = %d, want 1400", got)
	}

	if !bridge.SetMTU(1214) {
		t.Fatal("SetMTU(1214) returned false, want true")
	}
	if bridge.SetMTU(1214) {
		t.Fatal("duplicate SetMTU(1214) returned true, want false")
	}
	if got := bridge.MTU(); got != 1214 || bridge.Stats().MTU != 1214 {
		t.Fatalf("MTU = %d (stats %d), want 1214", got, bridge.Stats().MTU)
	}

	// Drain any retransmitted SYN from the first dial before checking the second dial.
	for {
		select {
		case <-sess.PayloadOutTLS:
		default:
			goto drained
		}
	}
drained:

	syn2 := dialAndReadSYN("10.0.0.1:8443")
	if got := extractTCPMSSFromIPv4Packet(t, syn2); got != 1214-40 {
		t.Fatalf("updated TCP SYN MSS = %d, want %d", got, 1214-40)
	}
}

func TestVPNBridgeSetMTUFragmentsIPv4PacketsToNewLimit(t *testing.T) {
	bridge, err := NewVPNBridge("10.0.0.2", 1400)
	if err != nil {
		t.Fatalf("NewVPNBridge: %v", err)
	}
	defer bridge.Close()

	sess := &session.ConnSession{
		CloseChan:      make(chan struct{}),
		PayloadIn:      make(chan *proto.Payload, 8),
		PayloadOutTLS:  make(chan *proto.Payload, 16),
		PayloadOutDTLS: make(chan *proto.Payload, 16),
		DtlsConnected:  atomic.NewBool(false),
	}
	defer close(sess.CloseChan)
	bridge.Start(sess)

	const updatedMTU = 1214
	if !bridge.SetMTU(updatedMTU) {
		t.Fatalf("SetMTU(%d) returned false", updatedMTU)
	}

	conn, err := bridge.DialUDP(nil, &net.UDPAddr{IP: net.IPv4(10, 0, 0, 1), Port: 5353})
	if err != nil {
		t.Fatalf("DialUDP: %v", err)
	}
	defer conn.Close()

	payload := bytes.Repeat([]byte{0xab}, 1300)
	if _, err := conn.Write(payload); err != nil {
		t.Fatalf("UDP write: %v", err)
	}

	var fragments []header.IPv4
	deadline := time.After(time.Second)
	for len(fragments) < 2 {
		select {
		case pl := <-sess.PayloadOutTLS:
			ip := header.IPv4(pl.Data)
			if len(pl.Data) > updatedMTU {
				t.Fatalf("outbound IPv4 fragment len = %d, exceeds updated MTU %d", len(pl.Data), updatedMTU)
			}
			fragments = append(fragments, ip)
		case <-deadline:
			t.Fatalf("expected >= 2 IPv4 fragments, got %d", len(fragments))
		}
	}

	if fragments[0].Flags()&header.IPv4FlagMoreFragments == 0 || fragments[0].FragmentOffset() != 0 {
		t.Fatalf("first fragment flags=%#x offset=%d, want MF set and offset 0",
			fragments[0].Flags(), fragments[0].FragmentOffset())
	}
	last := fragments[len(fragments)-1]
	if last.Flags()&header.IPv4FlagMoreFragments != 0 || last.FragmentOffset() == 0 {
		t.Fatalf("last fragment flags=%#x offset=%d, want MF clear and non-zero offset",
			last.Flags(), last.FragmentOffset())
	}
}

func TestVPNBridgeSyncsMTUFromConnSessionLifecycle(t *testing.T) {
	type mtuSetter interface {
		XDialSetEffectiveMTU(mtu int) (int, bool)
	}

	headerIn := http.Header{}
	headerIn.Set("X-CSTP-MTU", "1399")
	cSess := (&session.Session{}).NewConnSession(&headerIn)
	defer cSess.Close()

	setter, ok := any(cSess).(mtuSetter)
	if !ok {
		t.Skip("pristine sslcon source does not include the staged DTLS MTU patch")
	}

	t.Run("live-updates-and-fallback", func(t *testing.T) {
		bridge, err := NewVPNBridge("10.0.0.2", cSess.MTU)
		if err != nil {
			t.Fatalf("NewVPNBridge: %v", err)
		}
		bridge.Start(cSess)

		setter.XDialSetEffectiveMTU(1334)
		if got := bridge.MTU(); got != 1334 {
			t.Fatalf("bridge MTU after DTLS overhead update = %d, want 1334", got)
		}
		setter.XDialSetEffectiveMTU(1214)
		if got := bridge.MTU(); got != 1214 {
			t.Fatalf("bridge MTU after PMTU probe update = %d, want 1214", got)
		}
		setter.XDialSetEffectiveMTU(1399)
		if got := bridge.MTU(); got != 1399 {
			t.Fatalf("bridge MTU after TLS fallback = %d, want 1399", got)
		}

		bridge.Close()
		setter.XDialSetEffectiveMTU(1180)
		if got := bridge.MTU(); got != 1399 {
			t.Fatalf("closed bridge MTU changed to %d, want 1399", got)
		}
	})

	t.Run("catches-update-before-start", func(t *testing.T) {
		headerPre := http.Header{}
		headerPre.Set("X-CSTP-MTU", "1399")
		preSess := (&session.Session{}).NewConnSession(&headerPre)
		defer preSess.Close()

		preSetter := any(preSess).(mtuSetter)
		preSetter.XDialSetEffectiveMTU(1260)

		bridge, err := NewVPNBridge("10.0.0.2", 1399)
		if err != nil {
			t.Fatalf("NewVPNBridge: %v", err)
		}
		defer bridge.Close()
		bridge.Start(preSess)

		if got := bridge.MTU(); got != 1260 {
			t.Fatalf("bridge MTU after Start = %d, want pre-start effective MTU 1260", got)
		}
	})
}

type interleavingMTUSubscriber struct {
	initialMTU int
	onWatch    func(callback func(int))
	stopped    bool
}

func (s *interleavingMTUSubscriber) XDialWatchMTU(callback func(int)) (int, func()) {
	if s.onWatch != nil {
		s.onWatch(callback)
	}
	return s.initialMTU, func() {
		s.stopped = true
	}
}

type staticMTUReader struct {
	mtu atomic.Int32
}

func (r *staticMTUReader) XDialEffectiveMTU() int {
	return int(r.mtu.Load())
}

func TestVPNBridgeAttachMTUWatcherDoesNotOverwriteCallbackWithStaleInitial(t *testing.T) {
	t.Run("subscriber-only-callback-before-initial-apply", func(t *testing.T) {
		bridge, err := NewVPNBridge("10.0.0.2", 1399)
		if err != nil {
			t.Fatalf("NewVPNBridge: %v", err)
		}
		sub := &interleavingMTUSubscriber{
			initialMTU: 1399,
			onWatch: func(cb func(int)) {
				// Simulate DTLS probe lowering MTU via callback before Start
				// gets to apply the stale currentMTU returned by XDialWatchMTU.
				cb(1214)
			},
		}
		bridge.attachMTUWatcher(sub, nil)
		if got := bridge.MTU(); got != 1214 {
			t.Fatalf("bridge MTU = %d, want 1214 (stale initial 1399 must not overwrite)", got)
		}
		bridge.Close()
		if !sub.stopped {
			t.Fatal("expected Close to invoke MTU watch stop callback")
		}
	})

	t.Run("reader-resolves-out-of-order-callbacks", func(t *testing.T) {
		bridge, err := NewVPNBridge("10.0.0.2", 1399)
		if err != nil {
			t.Fatalf("NewVPNBridge: %v", err)
		}
		defer bridge.Close()

		reader := &staticMTUReader{}
		reader.mtu.Store(1214)
		var captured func(int)
		sub := &interleavingMTUSubscriber{
			initialMTU: 1399,
			onWatch: func(cb func(int)) {
				captured = cb
				cb(1214)
			},
		}
		bridge.attachMTUWatcher(sub, reader)
		if got := bridge.MTU(); got != 1214 {
			t.Fatalf("bridge MTU after initial sync = %d, want 1214", got)
		}
		// Even if an earlier callback arrives late with a stale value, reader
		// keeps the bridge aligned to the latest authoritative session MTU.
		captured(1334)
		if got := bridge.MTU(); got != 1214 {
			t.Fatalf("bridge MTU after stale late callback = %d, want 1214", got)
		}
	})
}
