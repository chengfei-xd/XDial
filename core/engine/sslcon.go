package engine

import (
	"fmt"
	"runtime"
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

// defaultClientVersion may be set at build time via
// -ldflags "-X github.com/kafeifei/xdial/core/engine.defaultClientVersion=...".
// SetClientVersion takes precedence over this build-time value.
var (
	defaultClientVersion string

	clientVersionMu  sync.RWMutex
	clientVersion    string
	clientVersionSet bool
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

type VPNClient struct {
	mu            sync.Mutex
	info          *VPNInfo
	socketControl func(int) error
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

	if runtime.GOOS == "android" && (c.socketControl == nil || cfg.DialAddress == "") {
		return nil, fmt.Errorf("Android AnyConnect requires socket protection and a resolved dial address")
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
		return nil, err
	}
	base.InitLog()

	auth.Prof.Host = cfg.Server
	auth.Prof.DialAddress = cfg.DialAddress
	auth.Prof.Username = cfg.Username
	auth.Prof.Password = cfg.Password

	if err := rpc.Connect(); err != nil {
		return nil, fmt.Errorf("AnyConnect connect: %w", err)
	}

	cSess := session.Sess.CSess
	if cSess == nil {
		return nil, fmt.Errorf("no session after connect")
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

func (c *VPNClient) Disconnect() {
	c.mu.Lock()
	defer c.mu.Unlock()
	session.Sess.ActiveClose = true
	if cSess := session.Sess.CSess; cSess != nil {
		cSess.Close()
	}
	c.info = nil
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
