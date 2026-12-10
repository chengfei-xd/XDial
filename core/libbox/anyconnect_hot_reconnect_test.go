//go:build !windows

package libbox

import (
	"context"
	"errors"
	"io"
	"sync"
	"testing"
	"time"

	"github.com/kafeifei/xdial/core/engine"
	"sslcon/session"
)

type hotReconnectTestVPNClient struct {
	mu                  sync.Mutex
	token               string
	tokenServer         string
	tokenUsername       string
	tokenPassword       string
	tokenAllowInsecure  bool
	currentSession      *session.ConnSession
	connectCalls        int
	reconnectCalls      int
	hotAttempts         int
	coldFallbacks       int
	disconnectCalls     int
	transportCloseCalls int
	onHot               func(token string, cfg engine.VPNConfig) (hotOutcome, error)
	onCold              func(cfg engine.VPNConfig) (string, error)
}

type hotOutcome int

const (
	hotOutcomeOK hotOutcome = iota
	hotOutcomeExpired401
	hotOutcomeError
)

func (c *hotReconnectTestVPNClient) Connect(cfg engine.VPNConfig) (*engine.VPNInfo, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.connectCalls++
	c.clearTokenLocked()
	return c.runColdLocked(cfg)
}

func (c *hotReconnectTestVPNClient) Reconnect(cfg engine.VPNConfig) (*engine.VPNInfo, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.reconnectCalls++
	sameIdentity := c.token != "" &&
		c.tokenServer == cfg.Server &&
		c.tokenUsername == cfg.Username &&
		c.tokenPassword == cfg.Password &&
		c.tokenAllowInsecure == cfg.AllowInsecure
	if !sameIdentity {
		c.clearTokenLocked()
		c.coldFallbacks++
		return c.runColdLocked(cfg)
	}
	c.hotAttempts++
	outcome := hotOutcomeOK
	var err error
	if c.onHot != nil {
		outcome, err = c.onHot(c.token, cfg)
	}
	switch outcome {
	case hotOutcomeOK:
		return c.newSessionLocked(), nil
	case hotOutcomeExpired401:
		c.clearTokenLocked()
		c.coldFallbacks++
		return c.runColdLocked(cfg)
	default:
		return nil, err
	}
}

func (c *hotReconnectTestVPNClient) runColdLocked(cfg engine.VPNConfig) (*engine.VPNInfo, error) {
	token := "tok-cold"
	if c.onCold != nil {
		var err error
		token, err = c.onCold(cfg)
		if err != nil {
			c.clearTokenLocked()
			return nil, err
		}
	}
	c.token = token
	c.tokenServer = cfg.Server
	c.tokenUsername = cfg.Username
	c.tokenPassword = cfg.Password
	c.tokenAllowInsecure = cfg.AllowInsecure
	return c.newSessionLocked(), nil
}

func (c *hotReconnectTestVPNClient) newSessionLocked() *engine.VPNInfo {
	c.currentSession = newStartTestSession()
	return &engine.VPNInfo{
		VPNAddress: "10.0.0.2",
		DNS:        []string{"10.0.0.53"},
		MTU:        1400,
	}
}

func (c *hotReconnectTestVPNClient) Session() *session.ConnSession {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.currentSession
}

func (c *hotReconnectTestVPNClient) DisconnectTransport() {
	c.mu.Lock()
	c.transportCloseCalls++
	current := c.currentSession
	c.currentSession = nil
	c.mu.Unlock()
	if current != nil {
		select {
		case <-current.CloseChan:
		default:
			close(current.CloseChan)
		}
	}
}

func (c *hotReconnectTestVPNClient) Disconnect() {
	c.mu.Lock()
	c.disconnectCalls++
	c.clearTokenLocked()
	current := c.currentSession
	c.currentSession = nil
	c.mu.Unlock()
	if current != nil {
		select {
		case <-current.CloseChan:
		default:
			close(current.CloseChan)
		}
	}
}

func (c *hotReconnectTestVPNClient) clearTokenLocked() {
	c.token = ""
	c.tokenServer = ""
	c.tokenUsername = ""
	c.tokenPassword = ""
	c.tokenAllowInsecure = false
}

func newHotRecoveryCapability(t *testing.T, vpn *hotReconnectTestVPNClient, strict bool) (*Libbox, *anyConnectRuntimeCapability) {
	t.Helper()
	l := New(nil)
	l.vpn = vpn
	l.anyConnectRetryDelays = []time.Duration{0, 0, 0}
	cfg := engine.VPNConfig{
		Server:        "https://vpn.example.com",
		Username:      "alice",
		Password:      "secret",
		AllowInsecure: false,
	}
	c, err := l.createAnyConnectRuntimeCapability(cfg)
	if err != nil {
		t.Fatalf("createAnyConnectRuntimeCapability: %v", err)
	}
	c.attachOwner(l, strict)
	c.observeNetwork("epoch-1", lineNetworkUnderlay{defaultInterface: "1:en0"}, nil)
	t.Cleanup(c.stop)
	return l, c
}

func TestAnyConnectRecoveryOwnerPrefersHotReconnect(t *testing.T) {
	vpn := &hotReconnectTestVPNClient{
		onCold: func(engine.VPNConfig) (string, error) { return "tok-1", nil },
	}
	_, c := newHotRecoveryCapability(t, vpn, true)

	if err := c.ensureTransport(context.Background(), true); err != nil {
		t.Fatalf("ensureTransport() error = %v", err)
	}
	if !c.available() {
		t.Fatal("AnyConnect capability not available after hot recovery")
	}

	vpn.mu.Lock()
	defer vpn.mu.Unlock()
	if vpn.connectCalls != 1 {
		t.Fatalf("Connect calls = %d, want 1", vpn.connectCalls)
	}
	if vpn.reconnectCalls != 1 || vpn.hotAttempts != 1 || vpn.coldFallbacks != 0 {
		t.Fatalf("reconnect=%d hot=%d coldFallback=%d, want 1/1/0", vpn.reconnectCalls, vpn.hotAttempts, vpn.coldFallbacks)
	}
	if vpn.transportCloseCalls != 1 || vpn.disconnectCalls != 0 {
		t.Fatalf("transportClose=%d disconnect=%d, want 1/0 (must preserve token)", vpn.transportCloseCalls, vpn.disconnectCalls)
	}
}

func TestAnyConnectRecoveryOwnerFallsBackToColdAuthOn401WithoutAbortingRecovery(t *testing.T) {
	var coldCount int
	vpn := &hotReconnectTestVPNClient{
		onCold: func(engine.VPNConfig) (string, error) {
			coldCount++
			if coldCount == 1 {
				return "tok-old", nil
			}
			return "tok-refreshed", nil
		},
		onHot: func(token string, _ engine.VPNConfig) (hotOutcome, error) {
			if token == "tok-old" {
				return hotOutcomeExpired401, nil
			}
			return hotOutcomeOK, nil
		},
	}
	_, c := newHotRecoveryCapability(t, vpn, true)

	if err := c.ensureTransport(context.Background(), true); err != nil {
		t.Fatalf("ensureTransport() after 401 expiry error = %v", err)
	}
	if !c.available() {
		t.Fatal("capability should be available after 401 cold fallback")
	}
	// A subsequent recovery on a new epoch should reuse the refreshed token.
	c.observeNetwork("epoch-2", lineNetworkUnderlay{defaultInterface: "2:pdp_ip0"}, nil)
	if err := c.ensureTransport(context.Background(), true); err != nil {
		t.Fatalf("second ensureTransport() error = %v", err)
	}

	vpn.mu.Lock()
	defer vpn.mu.Unlock()
	if vpn.hotAttempts != 2 || vpn.coldFallbacks != 1 || vpn.token != "tok-refreshed" {
		t.Fatalf("hot=%d coldFallback=%d token=%q, want 2/1/tok-refreshed", vpn.hotAttempts, vpn.coldFallbacks, vpn.token)
	}
}

func TestAnyConnectRecoveryOwnerStopsImmediatelyOnGenuineAuthFailure(t *testing.T) {
	for _, strict := range []bool{true, false} {
		name := "unmanaged"
		if strict {
			name = "managed"
		}
		t.Run(name, func(t *testing.T) {
			var coldCount int
			vpn := &hotReconnectTestVPNClient{
				onCold: func(engine.VPNConfig) (string, error) {
					coldCount++
					if coldCount == 1 {
						return "tok-old", nil
					}
					return "", errors.New("AnyConnect connect: Login failed.")
				},
				onHot: func(string, engine.VPNConfig) (hotOutcome, error) {
					return hotOutcomeExpired401, nil
				},
			}
			_, c := newHotRecoveryCapability(t, vpn, strict)

			err := c.ensureTransport(context.Background(), true)
			if err == nil || !engine.IsAnyConnectAuthError(err) {
				t.Fatalf("ensureTransport() error = %v, want genuine auth error", err)
			}

			vpn.mu.Lock()
			defer vpn.mu.Unlock()
			if vpn.reconnectCalls != 1 {
				t.Fatalf("genuine auth failure retried %d times, want 1", vpn.reconnectCalls)
			}
			if vpn.disconnectCalls == 0 || vpn.token != "" {
				t.Fatalf("genuine auth failure did not clear session token: disconnects=%d token=%q", vpn.disconnectCalls, vpn.token)
			}
		})
	}
}

func TestAnyConnectRecoveryOwnerPreservesTokenAcrossTransientRetries(t *testing.T) {
	var attempts int
	vpn := &hotReconnectTestVPNClient{
		onCold: func(engine.VPNConfig) (string, error) { return "tok-keep", nil },
		onHot: func(token string, _ engine.VPNConfig) (hotOutcome, error) {
			attempts++
			if token != "tok-keep" {
				return hotOutcomeError, errors.New("token lost during retry")
			}
			if attempts == 1 {
				return hotOutcomeError, io.EOF
			}
			return hotOutcomeOK, nil
		},
	}
	_, c := newHotRecoveryCapability(t, vpn, true)

	if err := c.ensureTransport(context.Background(), true); err != nil {
		t.Fatalf("ensureTransport() error = %v", err)
	}

	vpn.mu.Lock()
	defer vpn.mu.Unlock()
	if vpn.hotAttempts != 2 || vpn.coldFallbacks != 0 || vpn.disconnectCalls != 0 {
		t.Fatalf("hot=%d coldFallback=%d disconnects=%d, want 2/0/0", vpn.hotAttempts, vpn.coldFallbacks, vpn.disconnectCalls)
	}
}

func TestAnyConnectRecoveryOwnerClearsTokenOnCredentialChangeAndStop(t *testing.T) {
	vpn := &hotReconnectTestVPNClient{
		onCold: func(cfg engine.VPNConfig) (string, error) { return "tok-" + cfg.Username, nil },
	}
	_, c := newHotRecoveryCapability(t, vpn, true)

	// Updated credentials on new observation must clear old token and run cold auth.
	changedCfg := engine.VPNConfig{
		Server:        "https://vpn.example.com",
		Username:      "bob",
		Password:      "new-password",
		AllowInsecure: false,
	}
	c.observeNetwork("epoch-2", lineNetworkUnderlay{defaultInterface: "1:en0"}, &changedCfg)
	if err := c.ensureTransport(context.Background(), true); err != nil {
		t.Fatalf("ensureTransport() after credential change error = %v", err)
	}

	vpn.mu.Lock()
	if vpn.hotAttempts != 0 || vpn.coldFallbacks != 1 || vpn.token != "tok-bob" {
		vpn.mu.Unlock()
		t.Fatalf("hot=%d coldFallback=%d token=%q, want 0/1/tok-bob", vpn.hotAttempts, vpn.coldFallbacks, vpn.token)
	}
	vpn.mu.Unlock()

	c.stop()
	vpn.mu.Lock()
	defer vpn.mu.Unlock()
	if vpn.disconnectCalls == 0 || vpn.token != "" {
		t.Fatalf("stop() did not clear token: disconnects=%d token=%q", vpn.disconnectCalls, vpn.token)
	}
}
