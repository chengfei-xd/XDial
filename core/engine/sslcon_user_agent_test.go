package engine

import (
	"net/http"
	"runtime"
	"strings"
	"testing"

	"sslcon/base"
	"sslcon/utils"
)

func TestConfigureAnyConnectClientSetsXDialUserAgent(t *testing.T) {
	if _, ok := any(base.Cfg).(anyConnectClientVersionConfigurator); !ok {
		t.Skip("pristine sslcon source does not include the staged XDial patch")
	}

	oldNoTUN := base.Cfg.NoTUN
	oldSkipVerify := base.Cfg.InsecureSkipVerify
	oldCiscoCompat := base.Cfg.CiscoCompat
	oldAgentName := base.Cfg.AgentName
	oldAgentVersion := base.Cfg.AgentVersion
	oldLogLevel := base.Cfg.LogLevel
	oldDefaultVersion := defaultClientVersion
	clientVersionMu.Lock()
	oldClientVersion := clientVersion
	oldClientVersionSet := clientVersionSet
	clientVersionMu.Unlock()
	t.Cleanup(func() {
		base.Cfg.NoTUN = oldNoTUN
		base.Cfg.InsecureSkipVerify = oldSkipVerify
		base.Cfg.CiscoCompat = oldCiscoCompat
		base.Cfg.AgentName = oldAgentName
		base.Cfg.AgentVersion = oldAgentVersion
		base.Cfg.LogLevel = oldLogLevel
		defaultClientVersion = oldDefaultVersion
		clientVersionMu.Lock()
		clientVersion = oldClientVersion
		clientVersionSet = oldClientVersionSet
		clientVersionMu.Unlock()
		if vc, ok := any(base.Cfg).(anyConnectClientVersionConfigurator); ok {
			vc.SetXDialClientVersion("")
		}
	})

	platform := utils.FirstUpper(runtime.GOOS + "_" + runtime.GOARCH)

	cases := []struct {
		name           string
		defaultVersion string
		setVersion     bool
		runtimeVersion string
		agentVersion   string
		wantUA         string
	}{
		{
			name:           "runtime version",
			setVersion:     true,
			runtimeVersion: "0.9.15",
			agentVersion:   "",
			wantUA:         "AnyConnect " + platform + " 4.10.07062 XDial/0.9.15",
		},
		{
			name:           "prefixed tag version",
			setVersion:     true,
			runtimeVersion: "v0.9.15",
			agentVersion:   "4.10.07062",
			wantUA:         "AnyConnect " + platform + " 4.10.07062 XDial/0.9.15",
		},
		{
			name:           "build time default version",
			defaultVersion: "v0.9.16-beta.1",
			setVersion:     false,
			agentVersion:   "",
			wantUA:         "AnyConnect " + platform + " 4.10.07062 XDial/0.9.16-beta.1",
		},
		{
			name:           "empty version falls back to XDial",
			defaultVersion: "0.9.16",
			setVersion:     true,
			runtimeVersion: "",
			agentVersion:   "",
			wantUA:         "AnyConnect " + platform + " 4.10.07062 XDial",
		},
		{
			name:           "malformed header injection falls back to XDial",
			setVersion:     true,
			runtimeVersion: "0.9.15\r\nX-Injected: 1",
			agentVersion:   "",
			wantUA:         "AnyConnect " + platform + " 4.10.07062 XDial",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			defaultClientVersion = tc.defaultVersion
			clientVersionMu.Lock()
			clientVersion = ""
			clientVersionSet = false
			clientVersionMu.Unlock()
			if tc.setVersion {
				SetClientVersion(tc.runtimeVersion)
			}

			base.Cfg.AgentName = ""
			base.Cfg.AgentVersion = tc.agentVersion
			if err := configureAnyConnectClient(false); err != nil {
				t.Fatalf("configureAnyConnectClient() error = %v", err)
			}

			req, err := http.NewRequest(http.MethodPost, "https://vpn.example/", nil)
			if err != nil {
				t.Fatalf("http.NewRequest() error = %v", err)
			}
			utils.SetCommonHeader(req)

			got := req.Header.Get("User-Agent")
			if got != tc.wantUA {
				t.Fatalf("User-Agent = %q, want %q", got, tc.wantUA)
			}
			if !strings.HasPrefix(got, "AnyConnect ") {
				t.Fatalf("User-Agent = %q missing AnyConnect prefix", got)
			}
		})
	}
}
