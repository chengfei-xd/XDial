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
	cert := testGatewayCertificate(t)
	ln, err := tls.Listen("tcp4", "127.0.0.1:0", &tls.Config{
		Certificates: []tls.Certificate{cert},
	})
	if err != nil {
		t.Fatalf("tls.Listen: %v", err)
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
	return gw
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
	gw := startMockAnyConnectGateway(t, "tok-dial-change")
	client := NewVPNClient()
	cfg := VPNConfig{
		Server:        "vpn.example.com:" + gw.port(),
		DialAddress:   "127.0.0.1",
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: true,
	}

	if _, err := client.Connect(cfg); err != nil {
		t.Fatalf("Connect() error = %v", err)
	}
	t.Cleanup(client.Disconnect)

	client.DisconnectTransport()

	// Same identity, updated resolved IPv4 dial target (new network epoch).
	updated := cfg
	updated.DialAddress = "127.0.0.1"
	if _, err := client.Reconnect(updated); err != nil {
		t.Fatalf("Reconnect() error = %v", err)
	}
	posts, connects, cookies := gw.snapshot()
	if posts != 2 || connects != 2 || len(cookies) != 2 || cookies[1] != "webvpn=tok-dial-change" {
		t.Fatalf("posts=%d connects=%d cookies=%v, want hot reconnect with tok-dial-change", posts, connects, cookies)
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
