package engine

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/kafeifei/xdial/core/config"
	"github.com/kafeifei/xdial/core/recovery"
	"sslcon/auth"
	"sslcon/base"
	"sslcon/session"
)

type mockAnyConnectGateway struct {
	listener net.Listener

	mu               sync.Mutex
	postCount        int
	connectCount     int
	connectCookies   []string
	connectSNIs      []string
	validTokens      map[string]bool
	nextIssuedToken  string
	authErrorXML     string
	authHTTPStatus   string
	forceConnectCode string
	conns            []net.Conn
	wg               sync.WaitGroup
}

func startMockAnyConnectGateway(t *testing.T, initialToken string) *mockAnyConnectGateway {
	t.Helper()
	gw, err := tryStartMockAnyConnectGatewayAt(t, "127.0.0.1:0", initialToken)
	if err != nil {
		t.Fatalf("tls.Listen: %v", err)
	}
	return gw
}

func tryStartMockAnyConnectGatewayAt(t *testing.T, listenAddr, initialToken string) (*mockAnyConnectGateway, error) {
	t.Helper()
	cert := testGatewayCertificate(t)
	ln, err := tls.Listen("tcp4", listenAddr, &tls.Config{
		Certificates: []tls.Certificate{cert},
	})
	if err != nil {
		return nil, err
	}
	gw := &mockAnyConnectGateway{
		listener:        ln,
		validTokens:     map[string]bool{initialToken: true},
		nextIssuedToken: initialToken,
	}
	gw.wg.Add(1)
	go func() {
		defer gw.wg.Done()
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			gw.mu.Lock()
			gw.conns = append(gw.conns, conn)
			gw.mu.Unlock()
			gw.wg.Add(1)
			go gw.serveConn(conn)
		}
	}()
	t.Cleanup(func() {
		_ = ln.Close()
		gw.mu.Lock()
		for _, c := range gw.conns {
			_ = c.Close()
		}
		gw.mu.Unlock()
		gw.wg.Wait()
	})
	return gw, nil
}

func candidateSecondaryLocalIPv4s() []string {
	candidates := []string{"127.0.0.2"}
	seen := map[string]bool{"127.0.0.1": true, "127.0.0.2": true}
	ifaces, err := net.Interfaces()
	if err != nil {
		return candidates
	}
	var fallback []string
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			ipNet, ok := addr.(*net.IPNet)
			if !ok {
				continue
			}
			ip4 := ipNet.IP.To4()
			if ip4 == nil || ip4.IsLinkLocalUnicast() || ip4.IsUnspecified() {
				continue
			}
			ipStr := ip4.String()
			if seen[ipStr] {
				continue
			}
			seen[ipStr] = true
			if iface.Flags&net.FlagPointToPoint == 0 {
				candidates = append(candidates, ipStr)
			} else {
				fallback = append(fallback, ipStr)
			}
		}
	}
	return append(candidates, fallback...)
}

// startDualIPMockGateways binds two distinct gateways on two distinct local
// IPv4 addresses sharing the exact same TCP port so callers can verify
// DialAddress updates while keeping Server/Host completely unchanged.
func startDualIPMockGateways(t *testing.T, token string) (gw1 *mockAnyConnectGateway, ip1 string, gw2 *mockAnyConnectGateway, ip2 string, port string) {
	t.Helper()
	candidates := candidateSecondaryLocalIPv4s()
	for attempt := 0; attempt < 5; attempt++ {
		first, err := tryStartMockAnyConnectGatewayAt(t, "127.0.0.1:0", token)
		if err != nil {
			t.Fatalf("bind primary gateway: %v", err)
		}
		p := first.port()
		for _, cand := range candidates {
			second, err := tryStartMockAnyConnectGatewayAt(t, net.JoinHostPort(cand, p), token)
			if err != nil {
				continue
			}
			return first, "127.0.0.1", second, cand, p
		}
		_ = first.listener.Close()
	}
	return nil, "", nil, "", ""
}

func (g *mockAnyConnectGateway) serveConn(conn net.Conn) {
	defer g.wg.Done()
	defer conn.Close()
	tlsConn, ok := conn.(*tls.Conn)
	if !ok {
		return
	}
	if err := tlsConn.Handshake(); err != nil {
		return
	}
	sni := tlsConn.ConnectionState().ServerName
	reader := bufio.NewReader(tlsConn)
	var authStep int
	for {
		req, err := http.ReadRequest(reader)
		if err != nil {
			return
		}
		_, _ = io.Copy(io.Discard, req.Body)
		_ = req.Body.Close()

		switch req.Method {
		case http.MethodPost:
			authStep++
			g.mu.Lock()
			g.postCount++
			authErrXML := g.authErrorXML
			authHTTPStatus := g.authHTTPStatus
			token := g.nextIssuedToken
			g.mu.Unlock()

			if authStep == 1 {
				body := `<config-auth type="auth-request"><auth><form action="/auth"/></auth></config-auth>`
				_, err = fmt.Fprintf(tlsConn, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
				if err != nil {
					return
				}
				continue
			}
			if authHTTPStatus != "" {
				_, _ = fmt.Fprintf(tlsConn, "HTTP/1.1 %s\r\nContent-Length: 0\r\n\r\n", authHTTPStatus)
				return
			}
			if authErrXML != "" {
				body := fmt.Sprintf(`<config-auth type="auth-request"><auth><error>%s</error></auth></config-auth>`, authErrXML)
				_, _ = fmt.Fprintf(tlsConn, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
				return
			}
			g.mu.Lock()
			g.validTokens[token] = true
			g.mu.Unlock()
			body := fmt.Sprintf(`<config-auth type="complete"><session-token>%s</session-token></config-auth>`, token)
			_, err = fmt.Fprintf(tlsConn, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
			if err != nil {
				return
			}
		case http.MethodConnect:
			cookie := req.Header.Get("Cookie")
			g.mu.Lock()
			g.connectCount++
			g.connectCookies = append(g.connectCookies, cookie)
			g.connectSNIs = append(g.connectSNIs, sni)
			forceCode := g.forceConnectCode
			token := strings.TrimPrefix(cookie, "webvpn=")
			valid := strings.HasPrefix(cookie, "webvpn=") && g.validTokens[token]
			g.mu.Unlock()

			if forceCode != "" {
				_, _ = fmt.Fprintf(tlsConn, "HTTP/1.1 %s\r\nContent-Length: 0\r\n\r\n", forceCode)
				return
			}
			if !valid {
				_, _ = fmt.Fprintf(tlsConn, "HTTP/1.1 401 Cookie is not acceptable\r\nContent-Length: 0\r\n\r\n")
				return
			}
			_, err = fmt.Fprintf(tlsConn, "HTTP/1.1 200 OK\r\nX-CSTP-Address: 10.0.0.2\r\nX-CSTP-Netmask: 255.255.255.0\r\nX-CSTP-MTU: 1399\r\nX-CSTP-DNS: 10.0.0.53\r\nX-CSTP-DPD: 30\r\n\r\n")
			if err != nil {
				return
			}
			_, _ = io.Copy(io.Discard, tlsConn)
			return
		default:
			_, _ = fmt.Fprintf(tlsConn, "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n")
			return
		}
	}
}

func (g *mockAnyConnectGateway) addr() string {
	return g.listener.Addr().String()
}

func (g *mockAnyConnectGateway) port() string {
	_, port, _ := net.SplitHostPort(g.listener.Addr().String())
	return port
}

func (g *mockAnyConnectGateway) expireAllAndIssue(nextToken string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.validTokens = make(map[string]bool)
	g.nextIssuedToken = nextToken
}

func (g *mockAnyConnectGateway) setAuthErrorXML(msg string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.authErrorXML = msg
}

func (g *mockAnyConnectGateway) setForceConnectStatus(status string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.forceConnectCode = status
}

func (g *mockAnyConnectGateway) snapshotSNIs() []string {
	g.mu.Lock()
	defer g.mu.Unlock()
	return append([]string(nil), g.connectSNIs...)
}

func (g *mockAnyConnectGateway) snapshot() (posts, connects int, cookies []string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.postCount, g.connectCount, append([]string(nil), g.connectCookies...)
}

func testGatewayCertificate(t *testing.T) tls.Certificate {
	t.Helper()
	privateKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	template := x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "vpn.example.com"},
		DNSNames:     []string{"vpn.example.com"},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore:    time.Now().Add(-time.Minute),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
	}
	der, err := x509.CreateCertificate(rand.Reader, &template, &template, &privateKey.PublicKey, privateKey)
	if err != nil {
		t.Fatalf("create certificate: %v", err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyDER, err := x509.MarshalPKCS8PrivateKey(privateKey)
	if err != nil {
		t.Fatalf("marshal key: %v", err)
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		t.Fatalf("parse certificate: %v", err)
	}
	return cert
}

func setupEngineSSLConTest(t *testing.T) {
	t.Helper()
	if _, ok := any(base.Cfg).(anyConnectDPDConfigurator); !ok {
		t.Skip("pristine sslcon source does not include the staged XDial patch")
	}
	oldProf, oldConn, oldBufR := auth.Prof, auth.Conn, auth.BufR
	oldCookie := auth.WebVpnCookie
	oldSess := session.Sess
	oldNoDTLS := base.Cfg.NoDTLS
	oldLocal := *base.LocalInterface

	auth.Prof = &auth.Profile{Scheme: "https://"}
	auth.Conn = nil
	auth.BufR = nil
	auth.WebVpnCookie = ""
	session.Sess = &session.Session{}
	base.Cfg.NoDTLS = true
	base.LocalInterface.Ip4 = "192.0.2.10"
	base.LocalInterface.Mac = "00:11:22:33:44:55"

	t.Cleanup(func() {
		if session.Sess != nil && session.Sess.CSess != nil {
			session.Sess.ActiveClose = true
			session.Sess.CSess.Close()
		}
		_ = auth.CompleteHandshake()
		if auth.Conn != nil {
			_ = auth.Conn.Close()
		}
		auth.Prof, auth.Conn, auth.BufR = oldProf, oldConn, oldBufR
		auth.WebVpnCookie = oldCookie
		session.Sess = oldSess
		base.Cfg.NoDTLS = oldNoDTLS
		*base.LocalInterface = oldLocal
	})
}

func TestVPNClientHotReconnectReusesSessionTokenWithoutReauth(t *testing.T) {
	setupEngineSSLConTest(t)
	gw := startMockAnyConnectGateway(t, "tok-initial")
	client := NewVPNClient()
	cfg := VPNConfig{
		Server:        gw.addr(),
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	firstSess := client.Session()
	if firstSess == nil {
		t.Fatal("Connect() returned nil session")
	}

	// Simulate transport drop / local recovery teardown preserving SessionToken.
	client.DisconnectTransport()
	if session.Sess.SessionToken != "tok-initial" {
		t.Fatalf("DisconnectTransport() cleared SessionToken: got %q", session.Sess.SessionToken)
	}

	if _, err := client.Reconnect(cfg); err != nil {
		t.Fatalf("Reconnect() error = %v", err)
	}
	secondSess := client.Session()
	if secondSess == nil || secondSess == firstSess {
		t.Fatal("Reconnect() did not establish a new ConnSession")
	}

	posts, connects, cookies := gw.snapshot()
	if posts != 2 {
		t.Fatalf("auth POST count = %d, want 2 (no extra auth on hot reconnect)", posts)
	}
	if connects != 2 {
		t.Fatalf("CONNECT count = %d, want 2", connects)
	}
	if len(cookies) != 2 || cookies[0] != "webvpn=tok-initial" || cookies[1] != "webvpn=tok-initial" {
		t.Fatalf("CONNECT cookies = %v, want repeated webvpn=tok-initial", cookies)
	}
}

func TestVPNClientHotReconnectReusesTokenWhenDialAddressChanges(t *testing.T) {
	setupEngineSSLConTest(t)
	gw1, ip1, gw2, ip2, port := startDualIPMockGateways(t, "tok-dial-change")
	if gw1 == nil || gw2 == nil {
		t.Skip("host has no second bindable local IPv4 address for dual-gateway DialAddress test")
	}
	client := NewVPNClient()
	// Keep Server completely unchanged across Connect and Reconnect; only
	// DialAddress moves from ip1 to ip2 on the new network epoch.
	server := "vpn.example.com:" + port
	cfg := VPNConfig{
		Server:        server,
		DialAddress:   ip1,
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	client.DisconnectTransport()

	updated := cfg
	updated.DialAddress = ip2
	if _, err := client.Reconnect(updated); err != nil {
		t.Fatalf("Reconnect() to updated DialAddress %s error = %v", ip2, err)
	}

	posts1, connects1, _ := gw1.snapshot()
	if posts1 != 2 || connects1 != 1 {
		t.Fatalf("gw1 (%s) posts=%d connects=%d, want 2 and 1 (must not redial old DialAddress)", ip1, posts1, connects1)
	}
	posts2, connects2, cookies2 := gw2.snapshot()
	snis2 := gw2.snapshotSNIs()
	if posts2 != 0 || connects2 != 1 {
		t.Fatalf("gw2 (%s) posts=%d connects=%d, want 0 and 1", ip2, posts2, connects2)
	}
	if len(cookies2) != 1 || cookies2[0] != "webvpn=tok-dial-change" {
		t.Fatalf("gw2 cookies = %v, want [webvpn=tok-dial-change]", cookies2)
	}
	if len(snis2) != 1 || snis2[0] != "vpn.example.com" {
		t.Fatalf("gw2 SNIs = %v, want [vpn.example.com]", snis2)
	}
}

func TestVPNClientReconnectFallsBackToColdAuthOn401CookieRejection(t *testing.T) {
	setupEngineSSLConTest(t)
	gw := startMockAnyConnectGateway(t, "tok-1")
	client := NewVPNClient()
	cfg := VPNConfig{
		Server:        gw.addr(),
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	client.DisconnectTransport()
	// Expire tok-1 on the gateway and issue tok-2 on next full login.
	gw.expireAllAndIssue("tok-2")

	if _, err := client.Reconnect(cfg); err != nil {
		t.Fatalf("Reconnect() after 401 expiry error = %v", err)
	}
	if session.Sess.SessionToken != "tok-2" {
		t.Fatalf("SessionToken = %q, want tok-2", session.Sess.SessionToken)
	}

	posts, connects, cookies := gw.snapshot()
	if posts != 4 {
		t.Fatalf("auth POST count = %d, want 4 (initial + cold fallback)", posts)
	}
	if connects != 3 {
		t.Fatalf("CONNECT count = %d, want 3 (initial + rejected hot + cold)", connects)
	}
	if len(cookies) != 3 || cookies[1] != "webvpn=tok-1" || cookies[2] != "webvpn=tok-2" {
		t.Fatalf("CONNECT cookies = %v, want [tok-1, tok-1, tok-2]", cookies)
	}

	// Next reconnect should hot-reuse tok-2 without another full login.
	client.DisconnectTransport()
	if _, err := client.Reconnect(cfg); err != nil {
		t.Fatalf("second Reconnect() error = %v", err)
	}
	posts, connects, cookies = gw.snapshot()
	if posts != 4 || connects != 4 || cookies[3] != "webvpn=tok-2" {
		t.Fatalf("posts=%d connects=%d cookies=%v, want hot reuse of tok-2", posts, connects, cookies)
	}
}

func TestVPNClientReconnectSurfacesGenuineAuthFailureAndClearsToken(t *testing.T) {
	setupEngineSSLConTest(t)
	gw := startMockAnyConnectGateway(t, "tok-1")
	client := NewVPNClient()
	cfg := VPNConfig{
		Server:        gw.addr(),
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	client.DisconnectTransport()
	gw.expireAllAndIssue("tok-2")
	gw.setAuthErrorXML("Login failed.")

	_, err := client.Reconnect(cfg)
	if err == nil {
		t.Fatal("expected genuine authentication failure")
	}
	if !IsAnyConnectAuthError(err) {
		t.Fatalf("IsAnyConnectAuthError(%v) = false, want true", err)
	}
	if recovery.IsTransient(err) {
		t.Fatalf("genuine auth failure %v was classified as transient", err)
	}
	if session.Sess.SessionToken != "" {
		t.Fatalf("SessionToken not cleared after auth failure: %q", session.Sess.SessionToken)
	}
}

func TestVPNClientHotReconnectDoesNotFallbackOnNon401TunnelRejection(t *testing.T) {
	setupEngineSSLConTest(t)
	gw := startMockAnyConnectGateway(t, "tok-1")
	client := NewVPNClient()
	cfg := VPNConfig{
		Server:        gw.addr(),
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	client.DisconnectTransport()
	gw.setForceConnectStatus("403 Forbidden")

	_, err := client.Reconnect(cfg)
	if err == nil || !strings.Contains(err.Error(), "403") {
		t.Fatalf("Reconnect() error = %v, want 403 rejection", err)
	}
	if recovery.IsTransient(err) {
		t.Fatalf("403 rejection should not be transient: %v", err)
	}
	posts, connects, _ := gw.snapshot()
	if posts != 2 || connects != 2 {
		t.Fatalf("403 erroneously fell back to cold auth: posts=%d connects=%d", posts, connects)
	}
}

func TestVPNClientHotReconnectPreservesTokenOnTransientNetworkError(t *testing.T) {
	setupEngineSSLConTest(t)
	client := NewVPNClient()
	cfg := VPNConfig{
		Server:        "vpn.example.com:443",
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	var coldCalls, hotCalls int
	hotFail := true
	client.connectFunc = func() error {
		coldCalls++
		session.Sess.SessionToken = "tok-keep"
		session.Sess.CSess = (&session.Session{}).NewConnSession(&http.Header{
			"X-Cstp-Address": {"10.0.0.2"},
			"X-Cstp-Dns":     {"10.0.0.53"},
			"X-Cstp-Mtu":     {"1399"},
		})
		return nil
	}
	client.reconnectFunc = func() error {
		hotCalls++
		if hotFail {
			return fmt.Errorf("secure tunnel handshake failed during CONNECT response: %w", io.EOF)
		}
		if session.Sess.SessionToken != "tok-keep" {
			return errors.New("token was lost")
		}
		session.Sess.CSess = (&session.Session{}).NewConnSession(&http.Header{
			"X-Cstp-Address": {"10.0.0.2"},
			"X-Cstp-Dns":     {"10.0.0.53"},
			"X-Cstp-Mtu":     {"1399"},
		})
		return nil
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	client.DisconnectTransport()
	_, err := client.Reconnect(cfg)
	if !recovery.IsTransient(err) {
		t.Fatalf("expected transient error, got %v", err)
	}
	if coldCalls != 1 || hotCalls != 1 {
		t.Fatalf("transient error triggered cold fallback: cold=%d hot=%d", coldCalls, hotCalls)
	}
	if session.Sess.SessionToken != "tok-keep" {
		t.Fatalf("transient error cleared SessionToken: %q", session.Sess.SessionToken)
	}

	// Next retry should still succeed via hot reconnect without cold auth.
	hotFail = false
	if _, err := client.Reconnect(cfg); err != nil {
		t.Fatalf("second Reconnect() error = %v", err)
	}
	if coldCalls != 1 || hotCalls != 2 {
		t.Fatalf("expected second attempt to hot-reconnect: cold=%d hot=%d", coldCalls, hotCalls)
	}
}

func TestVPNClientReconnectClearsTokenOnConfigOrCredentialChange(t *testing.T) {
	cases := []struct {
		name   string
		mutate func(*VPNConfig)
	}{
		{
			name:   "server changed",
			mutate: func(c *VPNConfig) { c.Server = "vpn-other.example.com:443" },
		},
		{
			name:   "username changed",
			mutate: func(c *VPNConfig) { c.Username = "bob" },
		},
		{
			name:   "password changed",
			mutate: func(c *VPNConfig) { c.Password = "new-secret" },
		},
		{
			name:   "allowInsecure changed",
			mutate: func(c *VPNConfig) { c.AllowInsecure = false },
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			setupEngineSSLConTest(t)
			client := NewVPNClient()
			baseCfg := VPNConfig{
				Server:        "vpn.example.com:443",
				Username:      "alice",
				Password:      "secret",
				AllowInsecure: true,
			}

			var coldCalls, hotCalls int
			var tokenSeenAtColdStart string
			client.connectFunc = func() error {
				coldCalls++
				tokenSeenAtColdStart = session.Sess.SessionToken
				session.Sess.SessionToken = fmt.Sprintf("tok-%d", coldCalls)
				session.Sess.CSess = (&session.Session{}).NewConnSession(&http.Header{
					"X-Cstp-Address": {"10.0.0.2"},
					"X-Cstp-Dns":     {"10.0.0.53"},
					"X-Cstp-Mtu":     {"1399"},
				})
				return nil
			}
			client.reconnectFunc = func() error {
				hotCalls++
				return errors.New("must not hot-reconnect across config/credential change")
			}

			if _, err := client.Connect(baseCfg); err != nil {
				t.Fatalf("Connect() error = %v", err)
			}
			t.Cleanup(client.Disconnect)

			client.DisconnectTransport()
			changed := baseCfg
			tc.mutate(&changed)
			if _, err := client.Reconnect(changed); err != nil {
				t.Fatalf("Reconnect(%s) error = %v", tc.name, err)
			}
			if hotCalls != 0 {
				t.Fatalf("hot reconnect was attempted after %s", tc.name)
			}
			if coldCalls != 2 {
				t.Fatalf("cold connect count = %d, want 2", coldCalls)
			}
			if tokenSeenAtColdStart != "" {
				t.Fatalf("stale token %q was not cleared before cold auth on %s", tokenSeenAtColdStart, tc.name)
			}
		})
	}
}

func TestVPNClientExplicitDisconnectClearsSessionToken(t *testing.T) {
	setupEngineSSLConTest(t)
	client := NewVPNClient()
	cfg := VPNConfig{
		Server:        "vpn.example.com:443",
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	var coldCalls, hotCalls int
	client.connectFunc = func() error {
		coldCalls++
		session.Sess.SessionToken = fmt.Sprintf("tok-%d", coldCalls)
		session.Sess.CSess = (&session.Session{}).NewConnSession(&http.Header{
			"X-Cstp-Address": {"10.0.0.2"},
			"X-Cstp-Dns":     {"10.0.0.53"},
			"X-Cstp-Mtu":     {"1399"},
		})
		return nil
	}
	client.reconnectFunc = func() error {
		hotCalls++
		return errors.New("must not hot-reconnect after explicit Disconnect")
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	client.Disconnect()
	if session.Sess.SessionToken != "" {
		t.Fatalf("Disconnect() left SessionToken = %q", session.Sess.SessionToken)
	}

	if _, err := client.Reconnect(cfg); err != nil {
		t.Fatalf("Reconnect() after Disconnect error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	if hotCalls != 0 || coldCalls != 2 {
		t.Fatalf("expected cold auth after explicit Disconnect: cold=%d hot=%d", coldCalls, hotCalls)
	}
}

func TestVPNClient401FallbackTransientErrorClearsExpiredTokenForNextAttempt(t *testing.T) {
	setupEngineSSLConTest(t)
	client := NewVPNClient()
	cfg := VPNConfig{
		Server:        "vpn.example.com:443",
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	var coldCalls, hotCalls int
	client.connectFunc = func() error {
		coldCalls++
		if coldCalls == 2 {
			return fmt.Errorf("secure tunnel handshake timed out: %w", context.DeadlineExceeded)
		}
		session.Sess.SessionToken = fmt.Sprintf("tok-%d", coldCalls)
		session.Sess.CSess = (&session.Session{}).NewConnSession(&http.Header{
			"X-Cstp-Address": {"10.0.0.2"},
			"X-Cstp-Dns":     {"10.0.0.53"},
			"X-Cstp-Mtu":     {"1399"},
		})
		return nil
	}
	client.reconnectFunc = func() error {
		hotCalls++
		return errors.New("tunnel negotiation failed 401 Cookie is not acceptable")
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	client.DisconnectTransport()
	_, err := client.Reconnect(cfg)
	if !recovery.IsTransient(err) {
		t.Fatalf("expected transient cold fallback error, got %v", err)
	}
	if session.Sess.SessionToken != "" {
		t.Fatalf("expired token was not cleared: %q", session.Sess.SessionToken)
	}

	// Next attempt should skip hot reconnect and go straight to cold connect.
	if _, err := client.Reconnect(cfg); err != nil {
		t.Fatalf("next Reconnect() error = %v", err)
	}
	if hotCalls != 1 || coldCalls != 3 {
		t.Fatalf("expected 1 hot attempt and 3 cold connects, got hot=%d cold=%d", hotCalls, coldCalls)
	}
}

func TestEngineAutoRecoveryUsesHotReconnectAndExplicitStartUsesColdConnect(t *testing.T) {
	setupEngineSSLConTest(t)
	gw := startMockAnyConnectGateway(t, "tok-cli-1")

	profile := &config.Profile{
		Lines: []config.Line{
			{ID: "direct", Type: config.LineTypeDirect, Enabled: true},
			{
				ID:            "corp-vpn",
				Type:          config.LineTypeVPN,
				Enabled:       true,
				VPNServer:     gw.addr(),
				VPNUsername:   "alice",
				VPNPassword:   "secret",
				AllowInsecure: true,
			},
		},
		Scenarios: []config.Scenario{
			{ID: "default", DefaultLineID: "corp-vpn"},
		},
		ActiveScenarioID: "default",
	}

	vpnClient := NewVPNClient()
	initialCfg := VPNConfig{
		Server:        gw.addr(),
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}
	if _, err := vpnClient.Connect(initialCfg); err != nil {
		t.Fatalf("initial Connect() error = %v", err)
	}
	t.Cleanup(vpnClient.Disconnect)
	firstSess := vpnClient.Session()
	if firstSess == nil {
		t.Fatal("initial session is nil")
	}

	// Build a CLI Engine in StatusConnected whose sing-box lookup fails cleanly
	// after VPN dial so the test observes the exact VPNClient call without
	// spawning a real sing-box binary.
	reconnectFinished := make(chan struct{}, 1)
	cb := &engineTestStatusCallback{
		onStatus: func(raw string) {
			if strings.Contains(raw, `"status":"disconnected"`) {
				select {
				case reconnectFinished <- struct{}{}:
				default:
				}
			}
		},
	}
	// Alternate underlay snapshots so connectInternal returns cleanly after the
	// VPN dial without attempting to spawn a real sing-box binary even when
	// build/tools/sing-box is on PATH (e.g. under `make test`).
	var underlayCalls int
	var underlayMu sync.Mutex
	eng := &Engine{
		status:    StatusConnected,
		vpn:       vpnClient,
		dns:       newDNSTakeover(t.TempDir()),
		callback:  cb,
		basePath:  t.TempDir(),
		statePath: t.TempDir(),
		profile:   profile,
		detectDataPlaneUnderlay: func(context.Context) (string, error) {
			underlayMu.Lock()
			defer underlayMu.Unlock()
			underlayCalls++
			if underlayCalls%2 == 1 {
				return "en0", nil
			}
			return "en1", nil
		},
		reconnectDelay: func(int) time.Duration {
			return 0
		},
	}

	// 1. Unexpected VPN drop triggers monitorVPN -> DisconnectTransport ->
	//    reconnect -> connectInternal(..., true) -> VPNClient.Reconnect (hot!).
	doneMonitor := make(chan struct{})
	go func() {
		eng.monitorVPN(firstSess.CloseChan)
		close(doneMonitor)
	}()
	firstSess.Close()
	<-doneMonitor
	select {
	case <-reconnectFinished:
	case <-time.After(3 * time.Second):
		t.Fatal("CLI reconnect path did not finish")
	}

	posts, connects, cookies := gw.snapshot()
	if posts != 2 {
		t.Fatalf("CLI auto-recovery ran cold auth: posts=%d, want 2", posts)
	}
	if connects != 2 || len(cookies) != 2 || cookies[1] != "webvpn=tok-cli-1" {
		t.Fatalf("CLI auto-recovery CONNECTs=%d cookies=%v, want 2 with tok-cli-1", connects, cookies)
	}

	// 2. Explicit new connection (isRecovery=false) must clear cached token and
	//    run cold authentication.
	if _, err := vpnClient.Connect(initialCfg); err != nil {
		t.Fatalf("seed Connect() error = %v", err)
	}
	gw.expireAllAndIssue("tok-cli-fresh")
	_ = eng.connectInternal(context.Background(), profile)

	posts, connects, cookies = gw.snapshot()
	if posts != 6 {
		t.Fatalf("explicit start posts=%d, want 6 (initial + seed + explicit cold)", posts)
	}
	if len(cookies) < 4 || cookies[len(cookies)-1] != "webvpn=tok-cli-fresh" {
		t.Fatalf("explicit start cookies=%v, want last webvpn=tok-cli-fresh", cookies)
	}
}

type engineTestStatusCallback struct {
	onStatus func(string)
}

func (c *engineTestStatusCallback) OnStatusChanged(statusJSON string) {
	if c.onStatus != nil {
		c.onStatus(statusJSON)
	}
}

func (c *engineTestStatusCallback) OnError(int, string) {}

