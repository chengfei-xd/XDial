package engine

import (
	"context"
	"fmt"
	"log/slog"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"

	"sslcon/proto"
	"sslcon/session"
	sslconvpn "sslcon/vpn"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

const (
	nicID               = 1
	defaultVPNBridgeMTU = 1399
	maxVPNBridgeMTU     = 65535
)

type anyConnectMTUSubscriber interface {
	XDialWatchMTU(callback func(int)) (int, func())
}

// dynamicMTUEndpoint wraps gVisor's channel.Endpoint so the NIC MTU read by
// gVisor's IPv4 fragmentation and TCP MSS calculations can be updated live as
// DTLS encapsulation overhead or path MTU discovery lowers the effective limit.
type dynamicMTUEndpoint struct {
	*channel.Endpoint
	mtu atomic.Uint32
}

var (
	_ stack.LinkEndpoint = (*dynamicMTUEndpoint)(nil)
	_ stack.GSOEndpoint  = (*dynamicMTUEndpoint)(nil)
)

func newDynamicMTUEndpoint(size int, mtu uint32) *dynamicMTUEndpoint {
	ep := &dynamicMTUEndpoint{
		Endpoint: channel.New(size, mtu, ""),
	}
	ep.mtu.Store(mtu)
	return ep
}

func (e *dynamicMTUEndpoint) MTU() uint32 {
	return e.mtu.Load()
}

func (e *dynamicMTUEndpoint) SetMTU(mtu uint32) uint32 {
	return e.mtu.Swap(mtu)
}

type VPNBridge struct {
	s            *stack.Stack
	ep           *dynamicMTUEndpoint
	addr         netip.Addr
	releaseIn    func(*proto.Payload)
	mtuWatchMu   sync.Mutex
	stopMTUWatch func()
	closed       bool
	upPackets    atomic.Uint64
	upBytes      atomic.Uint64
	downPackets  atomic.Uint64
	downBytes    atomic.Uint64
}

type VPNBridgeStats struct {
	UpPackets   uint64 `json:"up_packets"`
	UpBytes     uint64 `json:"up_bytes"`
	DownPackets uint64 `json:"down_packets"`
	DownBytes   uint64 `json:"down_bytes"`
	MTU         uint32 `json:"mtu,omitempty"`
}

func normalizeBridgeMTU(mtu int) uint32 {
	if mtu <= 0 {
		return defaultVPNBridgeMTU
	}
	if mtu < int(header.IPv4MinimumMTU) {
		return header.IPv4MinimumMTU
	}
	if mtu > maxVPNBridgeMTU {
		return maxVPNBridgeMTU
	}
	return uint32(mtu)
}

func NewVPNBridge(vpnAddr string, mtu int) (*VPNBridge, error) {
	addr, err := netip.ParseAddr(vpnAddr)
	if err != nil {
		return nil, fmt.Errorf("parse tunnel address: %w", err)
	}
	if !addr.Is4() {
		return nil, fmt.Errorf("tunnel address must be IPv4")
	}

	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})

	ep := newDynamicMTUEndpoint(512, normalizeBridgeMTU(mtu))
	if tcpErr := s.CreateNIC(nicID, ep); tcpErr != nil {
		return nil, fmt.Errorf("create nic: %s", tcpErr)
	}

	a4 := addr.As4()
	protoAddr := tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddrFromSlice(a4[:]).WithPrefix(),
	}
	if tcpErr := s.AddProtocolAddress(nicID, protoAddr, stack.AddressProperties{}); tcpErr != nil {
		return nil, fmt.Errorf("add addr: %s", tcpErr)
	}

	s.AddRoute(tcpip.Route{
		Destination: header.IPv4EmptySubnet,
		NIC:         nicID,
	})

	return &VPNBridge{
		s:         s,
		ep:        ep,
		addr:      addr,
		releaseIn: sslconvpn.ReleasePayloadBuffer,
	}, nil
}

// Start bridges sslcon packet channels ↔ gVisor netstack and subscribes to
// dynamic MTU updates from the AnyConnect session when supported.
func (b *VPNBridge) Start(cSess *session.ConnSession) {
	if subscriber, ok := any(cSess).(anyConnectMTUSubscriber); ok {
		reader, _ := any(cSess).(anyConnectEffectiveMTUReader)
		b.attachMTUWatcher(subscriber, reader)
	}
	go b.vpnToStack(cSess)
	go b.stackToVPN(cSess)
}

func (b *VPNBridge) attachMTUWatcher(
	subscriber anyConnectMTUSubscriber,
	reader anyConnectEffectiveMTUReader,
) {
	var (
		syncMu       sync.Mutex
		callbackSeen bool
	)
	currentMTU, stop := subscriber.XDialWatchMTU(func(mtu int) {
		syncMu.Lock()
		defer syncMu.Unlock()
		callbackSeen = true
		if reader != nil {
			if latest := reader.XDialEffectiveMTU(); latest > 0 {
				mtu = latest
			}
		}
		b.SetMTU(mtu)
	})
	syncMu.Lock()
	if reader != nil {
		if latest := reader.XDialEffectiveMTU(); latest > 0 {
			b.SetMTU(latest)
		} else if !callbackSeen && currentMTU > 0 {
			b.SetMTU(currentMTU)
		}
	} else if !callbackSeen && currentMTU > 0 {
		b.SetMTU(currentMTU)
	}
	syncMu.Unlock()
	b.bindMTUWatchStop(stop)
}

func (b *VPNBridge) bindMTUWatchStop(stop func()) {
	if stop == nil {
		return
	}
	b.mtuWatchMu.Lock()
	if b.closed {
		b.mtuWatchMu.Unlock()
		stop()
		return
	}
	prev := b.stopMTUWatch
	b.stopMTUWatch = stop
	b.mtuWatchMu.Unlock()
	if prev != nil {
		prev()
	}
}

// MTU returns the active NIC MTU used by the gVisor network stack.
func (b *VPNBridge) MTU() int {
	return int(b.ep.MTU())
}

// SetMTU dynamically updates the gVisor NIC MTU so subsequent TCP MSS
// negotiation and IPv4 fragmentation respect the effective tunnel ceiling.
func (b *VPNBridge) SetMTU(mtu int) bool {
	if mtu < int(header.IPv4MinimumMTU) || mtu > maxVPNBridgeMTU {
		return false
	}
	prev := b.ep.SetMTU(uint32(mtu))
	if int(prev) == mtu {
		return false
	}
	slog.Info("updated VPN bridge MTU", "prev", prev, "mtu", mtu)
	return true
}

// vpnToStack reads decrypted IP packets from sslcon and injects into gVisor.
func (b *VPNBridge) vpnToStack(cSess *session.ConnSession) {
	for {
		select {
		case pl, ok := <-cSess.PayloadIn:
			if !ok {
				return
			}
			if pl == nil {
				continue
			}
			if pl.Type != 0x00 || len(pl.Data) == 0 {
				b.releaseIn(pl)
				continue
			}
			b.downPackets.Add(1)
			b.downBytes.Add(uint64(len(pl.Data)))
			pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{
				Payload: buffer.MakeWithData(pl.Data),
			})
			b.ep.InjectInbound(ipv4.ProtocolNumber, pkt)
			pkt.DecRef()
			// buffer.MakeWithData 已复制 pl.Data；注入返回后即可把 sslcon 的
			// 固定大小缓冲归还池，避免 NetworkExtension 每个下行包重新分配。
			b.releaseIn(pl)
		case <-cSess.CloseChan:
			return
		}
	}
}

// stackToVPN reads outgoing IP packets from gVisor and sends to sslcon VPN tunnel.
func (b *VPNBridge) stackToVPN(cSess *session.ConnSession) {
	for {
		pkt := b.ep.ReadContext(context.Background())
		if pkt.IsNil() {
			return
		}
		view := pkt.ToView()
		sz := view.Size()
		data := make([]byte, sz, sz+8)
		copy(data, view.AsSlice())
		pkt.DecRef()

		pl := &proto.Payload{Type: 0x00, Data: data}
		b.upPackets.Add(1)
		b.upBytes.Add(uint64(len(data)))

		if cSess.DtlsConnected.Load() {
			select {
			case cSess.PayloadOutDTLS <- pl:
			case <-cSess.DSess.CloseChan:
			}
		} else {
			select {
			case cSess.PayloadOutTLS <- pl:
			case <-cSess.CloseChan:
				return
			}
		}
	}
}

func (b *VPNBridge) Stats() VPNBridgeStats {
	return VPNBridgeStats{
		UpPackets:   b.upPackets.Load(),
		UpBytes:     b.upBytes.Load(),
		DownPackets: b.downPackets.Load(),
		DownBytes:   b.downBytes.Load(),
		MTU:         b.ep.MTU(),
	}
}

// DialTCP creates a TCP connection through the VPN tunnel.
func (b *VPNBridge) DialTCP(ctx context.Context, addr string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	ip, err := netip.ParseAddr(host)
	if err != nil {
		return nil, fmt.Errorf("parse addr %s: %w", host, err)
	}
	if !ip.Is4() {
		return nil, fmt.Errorf("destination address must be IPv4")
	}
	p, err := net.LookupPort("tcp", port)
	if err != nil {
		return nil, err
	}
	a4 := ip.As4()
	fa := tcpip.FullAddress{
		NIC:  nicID,
		Addr: tcpip.AddrFromSlice(a4[:]),
		Port: uint16(p),
	}
	return gonet.DialContextTCP(ctx, b.s, fa, ipv4.ProtocolNumber)
}

// DialUDP creates a UDP connection through the VPN tunnel.
func (b *VPNBridge) DialUDP(laddr, raddr *net.UDPAddr) (net.Conn, error) {
	var la, ra *tcpip.FullAddress
	if laddr != nil {
		la = &tcpip.FullAddress{Port: uint16(laddr.Port)}
	}
	if raddr != nil {
		ra = &tcpip.FullAddress{
			Addr: tcpip.AddrFromSlice(raddr.IP.To4()),
			Port: uint16(raddr.Port),
		}
	}
	return gonet.DialUDP(b.s, la, ra, ipv4.ProtocolNumber)
}

func (b *VPNBridge) Close() {
	b.mtuWatchMu.Lock()
	b.closed = true
	stop := b.stopMTUWatch
	b.stopMTUWatch = nil
	b.mtuWatchMu.Unlock()
	if stop != nil {
		stop()
	}
	b.ep.Close()
	b.s.Close()
}
