package engine

import (
	"errors"
	"fmt"
	"runtime"
	"strings"
	"sync"
	"syscall"

	"sslcon/auth"
	"sslcon/base"
	"sslcon/rpc"
	"sslcon/session"
)

const (
	desktopAnyConnectDPDSeconds   = 5
	mobileAnyConnectDPDSeconds    = 30
	defaultAnyConnectAgentVersion = "4.10.07062"
)

// forcedAnyConnectDPDSeconds returns the platform upper-bound DPD interval in
// seconds. Desktop platforms and AC-powered tvOS keep the aggressive 5s
// cadence for fast blackhole detection; battery-powered mobile platforms
// (iOS without tvos, Android) relax the cap to 30s to avoid waking the
// cellular baseband and background extension process unnecessarily while idle.
func forcedAnyConnectDPDSeconds() int {
	return forcedAnyConnectDPDSecondsForPlatform(runtime.GOOS, isTVOSBuild)
}

func forcedAnyConnectDPDSecondsForPlatform(goos string, isTVOS bool) int {
	switch goos {
	case "android":
		return mobileAnyConnectDPDSeconds
	case "ios":
		if isTVOS {
			return desktopAnyConnectDPDSeconds
		}
		return mobileAnyConnectDPDSeconds
	default:
		return desktopAnyConnectDPDSeconds
	}
}

type anyConnectDPDConfigurator interface {
	SetXDialForceDPD(seconds int)
}

type anyConnectClientVersionConfigurator interface {
	SetXDialClientVersion(version string)
}

type anyConnectSessionDiagnostics interface {
	XDialDiagnosticsJSON() string
}

type anyConnectEffectiveMTUReader interface {
	XDialEffectiveMTU() int
}

type anyConnectSessionRejection interface {
	IsSessionRejected() bool
}

// defaultClientVersion may be set at build time via
// -ldflags "-X github.com/kafeifei/xdial/core/engine.defaultClientVersion=...".
// SetClientVersion takes precedence over this build-time value.
var (
	defaultClientVersion string

	clientVersionMu  sync.RWMutex
	clientVersion    string
	clientVersionSet bool

	sslconInitLogOnce sync.Once
)

// SetClientVersion configures the XDial client version forwarded to AnyConnect
// HTTP User-Agent headers. An empty or invalid value falls back to "XDial".
func SetClientVersion(version string) {
	clientVersionMu.Lock()
	clientVersion = version
	clientVersionSet = true
	clientVersionMu.Unlock()
}

// ClientVersion returns the configured XDial client version, or the build-time
// default when SetClientVersion has not been called.
func ClientVersion() string {
	clientVersionMu.RLock()
	defer clientVersionMu.RUnlock()
	if clientVersionSet {
		return clientVersion
	}
	return defaultClientVersion
}

type VPNConfig struct {
	Server        string
	DialAddress   string // optional numeric socket target; Server remains TLS SNI / HTTP identity
	Username      string
	Password      string
	AllowInsecure bool // true 时跳过服务器证书验证（自签场景 opt-in）
}

type VPNInfo struct {
	VPNAddress string
	VPNMask    string
	DNS        []string
	MTU        int
	ServerAddr string
}

type vpnSessionIdentity struct {
	server        string
	username      string
	password      string
	allowInsecure bool
}

func sessionIdentityForConfig(cfg VPNConfig) vpnSessionIdentity {
	return vpnSessionIdentity{
		server:        strings.TrimSpace(cfg.Server),
		username:      cfg.Username,
		password:      cfg.Password,
		allowInsecure: cfg.AllowInsecure,
	}
}

type VPNClient struct {
	mu               sync.Mutex
	info             *VPNInfo
	socketControl    func(int) error
	tokenIdentity    vpnSessionIdentity
	hasTokenIdentity bool
	// Optional hooks for unit testing without mutating global sslcon callbacks.
	connectFunc   func() error
	reconnectFunc func() error
}

func NewVPNClient() *VPNClient {
	return &VPNClient{}
}

// NewVPNClientWithSocketControl captures the host boundary for this client.
// Each successful sslcon session retains this control for its DTLS channel.
func NewVPNClientWithSocketControl(control func(int) error) *VPNClient {
	return &VPNClient{socketControl: control}
}

func (c *VPNClient) Connect(cfg VPNConfig) (*VPNInfo, error) {
	c.mu.Lock()
	defer c.mu.Unlock()

	c.clearSessionTokenLocked()
	if err := c.prepareConnectLocked(cfg); err != nil {
		return nil, err
	}
	return c.connectFullLocked(sessionIdentityForConfig(cfg))
}

// Reconnect performs a two-level recovery for the same AnyConnect identity:
//  1. Hot tunnel reconnect: if a valid SessionToken belongs to the exact same
//     {Server, Username, Password, AllowInsecure} identity, dial a fresh TLS
//     connection and issue CONNECT /CSCOSSLC/tunnel with the existing webvpn
//     cookie.
//  2. Cold login fallback: if no valid token is held, the config/credentials
//     changed, or the gateway explicitly rejected the cookie (HTTP 401), clear
//     the stale token and fall back to InitAuth -> PasswordAuth -> SetupTunnel.
//
// Transport and non-401 errors during hot reconnect preserve the SessionToken
// without falling back to cold authentication so transient network blips can
// still recover via hot reconnect on the next attempt.
func (c *VPNClient) Reconnect(cfg VPNConfig) (*VPNInfo, error) {
	c.mu.Lock()
	defer c.mu.Unlock()

	wantIdentity := sessionIdentityForConfig(cfg)
	canHotReconnect := c.canReuseSessionTokenLocked(wantIdentity)
	if !canHotReconnect {
		c.clearSessionTokenLocked()
	}
	if err := c.prepareConnectLocked(cfg); err != nil {
		return nil, err
	}
	if !canHotReconnect {
		return c.connectFullLocked(wantIdentity)
	}

	reconnectFn := c.reconnectFunc
	if reconnectFn == nil {
		reconnectFn = func() error { return rpc.SetupTunnel(true) }
	}
	if err := reconnectFn(); err != nil {
		if isAnyConnectSessionCookieRejected(err) {
			c.clearSessionTokenLocked()
			return c.connectFullLocked(wantIdentity)
		}
		return nil, fmt.Errorf("AnyConnect reconnect: %w", err)
	}
	return c.finalizeConnectedSessionLocked(wantIdentity)
}

func (c *VPNClient) prepareConnectLocked(cfg VPNConfig) error {
	if runtime.GOOS == "android" && (c.socketControl == nil || cfg.DialAddress == "") {
		return fmt.Errorf("Android AnyConnect requires socket protection and a resolved dial address")
	}
	auth.Prof.SocketControl = nil
	if c.socketControl != nil {
		control := c.socketControl
		auth.Prof.SocketControl = func(_ string, _ string, raw syscall.RawConn) error {
			var controlErr error
			if err := raw.Control(func(fd uintptr) { controlErr = control(int(fd)) }); err != nil {
				return err
			}
			return controlErr
		}
	}
	// Android's host already provides network facts. Do not query netlink or
	// infer an interface through sslcon's standalone CLI discovery path.
	auth.Prof.Initialized = runtime.GOOS == "android"
	if err := configureAnyConnectClient(cfg.AllowInsecure); err != nil {
		return err
	}
	sslconInitLogOnce.Do(base.InitLog)

	auth.Prof.Host = cfg.Server
	auth.Prof.DialAddress = cfg.DialAddress
	auth.Prof.Username = cfg.Username
	auth.Prof.Password = cfg.Password
	return nil
}

func (c *VPNClient) connectFullLocked(identity vpnSessionIdentity) (*VPNInfo, error) {
	connectFn := c.connectFunc
	if connectFn == nil {
		connectFn = rpc.Connect
	}
	if err := connectFn(); err != nil {
		c.clearSessionTokenLocked()
		return nil, fmt.Errorf("AnyConnect connect: %w", err)
	}
	return c.finalizeConnectedSessionLocked(identity)
}

func (c *VPNClient) finalizeConnectedSessionLocked(identity vpnSessionIdentity) (*VPNInfo, error) {
	cSess := session.Sess.CSess
	if cSess == nil {
		c.clearSessionTokenLocked()
		return nil, fmt.Errorf("no session after connect")
	}
	if strings.TrimSpace(session.Sess.SessionToken) != "" {
		c.tokenIdentity = identity
		c.hasTokenIdentity = true
	} else {
		c.clearSessionTokenLocked()
	}

	effectiveMTU := cSess.MTU
	if reader, ok := any(cSess).(anyConnectEffectiveMTUReader); ok {
		if current := reader.XDialEffectiveMTU(); current > 0 {
			effectiveMTU = current
		}
	}

	c.info = &VPNInfo{
		VPNAddress: cSess.VPNAddress,
		VPNMask:    cSess.VPNMask,
		DNS:        cSess.DNS,
		MTU:        effectiveMTU,
		ServerAddr: cSess.ServerAddress,
	}

	return c.info, nil
}

func (c *VPNClient) canReuseSessionTokenLocked(want vpnSessionIdentity) bool {
	return c.hasTokenIdentity &&
		c.tokenIdentity == want &&
		strings.TrimSpace(session.Sess.SessionToken) != ""
}

func (c *VPNClient) clearSessionTokenLocked() {
	session.Sess.SessionToken = ""
	c.tokenIdentity = vpnSessionIdentity{}
	c.hasTokenIdentity = false
}

func (c *VPNClient) closeTransportLocked() {
	session.Sess.ActiveClose = true
	if cSess := session.Sess.CSess; cSess != nil {
		cSess.Close()
	}
	c.info = nil
}

func isAnyConnectSessionCookieRejected(err error) bool {
	if err == nil {
		return false
	}
	var rejected anyConnectSessionRejection
	if errors.As(err, &rejected) {
		return rejected.IsSessionRejected()
	}
	return isAnyConnectRejectedSession(err.Error())
}

// IsAnyConnectAuthError reports whether err is a genuine AnyConnect credential
// or authentication failure rather than a transient network error or expired
// hot-reconnect session cookie.
func IsAnyConnectAuthError(err error) bool {
	if err == nil {
		return false
	}
	return isAnyConnectAuthFailure(err.Error())
}

func configureAnyConnectClient(allowInsecure bool) error {
	base.Cfg.NoTUN = true
	base.Cfg.InsecureSkipVerify = allowInsecure // 默认 false=验证证书，自签需显式 opt-in
	base.Cfg.CiscoCompat = true
	if base.Cfg.AgentVersion == "" {
		base.Cfg.AgentVersion = defaultAnyConnectAgentVersion
	}
	base.Cfg.LogLevel = "Info"
	dpdConfig, ok := any(base.Cfg).(anyConnectDPDConfigurator)
	if !ok {
		return fmt.Errorf(
			"AnyConnect runtime does not support the required DPD policy",
		)
	}
	dpdConfig.SetXDialForceDPD(forcedAnyConnectDPDSeconds())
	versionConfig, ok := any(base.Cfg).(anyConnectClientVersionConfigurator)
	if !ok {
		return fmt.Errorf(
			"AnyConnect runtime does not support the required client version header",
		)
	}
	versionConfig.SetXDialClientVersion(ClientVersion())
	return nil
}

func (c *VPNClient) Session() *session.ConnSession {
	return session.Sess.CSess
}

// DisconnectTransport closes the active CSTP/DTLS transport while retaining
// the cached SessionToken for same-identity local recovery.
func (c *VPNClient) DisconnectTransport() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.closeTransportLocked()
}

// Disconnect closes the active transport and clears any cached SessionToken.
func (c *VPNClient) Disconnect() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.closeTransportLocked()
	c.clearSessionTokenLocked()
}

// AnyConnectSessionDiagnostics returns a credential-free, structured snapshot
// from the patched sslcon I/O boundary. Keeping the capability behind a narrow
// interface lets ordinary source inspection still compile against the pristine
// vendored module, while production Make targets require the staged patch.
func AnyConnectSessionDiagnostics(cSess *session.ConnSession) string {
	if cSess == nil {
		return ""
	}
	diagnostics, ok := any(cSess).(anyConnectSessionDiagnostics)
	if !ok {
		return ""
	}
	return diagnostics.XDialDiagnosticsJSON()
}
