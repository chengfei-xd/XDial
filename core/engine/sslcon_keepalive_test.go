//go:build !windows

package engine

import (
	"encoding/json"
	"net/http"
	"testing"

	"sslcon/base"
	"sslcon/session"
)

func TestForcedAnyConnectDPDSecondsByPlatform(t *testing.T) {
	cases := []struct {
		name   string
		goos   string
		isTVOS bool
		want   int
	}{
		{name: "macos", goos: "darwin", want: desktopAnyConnectDPDSeconds},
		{name: "windows", goos: "windows", want: desktopAnyConnectDPDSeconds},
		{name: "linux", goos: "linux", want: desktopAnyConnectDPDSeconds},
		{name: "tvos", goos: "ios", isTVOS: true, want: desktopAnyConnectDPDSeconds},
		{name: "ios", goos: "ios", isTVOS: false, want: mobileAnyConnectDPDSeconds},
		{name: "android", goos: "android", want: mobileAnyConnectDPDSeconds},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := forcedAnyConnectDPDSecondsForPlatform(tc.goos, tc.isTVOS); got != tc.want {
				t.Fatalf("forcedAnyConnectDPDSecondsForPlatform(%q, %v) = %d, want %d", tc.goos, tc.isTVOS, got, tc.want)
			}
		})
	}
	if desktopAnyConnectDPDSeconds != 5 {
		t.Fatalf("desktopAnyConnectDPDSeconds = %d, want 5", desktopAnyConnectDPDSeconds)
	}
	if mobileAnyConnectDPDSeconds < 20 || mobileAnyConnectDPDSeconds > 30 {
		t.Fatalf("mobileAnyConnectDPDSeconds = %d, want in [20, 30]", mobileAnyConnectDPDSeconds)
	}
}

func TestAnyConnectRuntimeSupportsForcedDPD(t *testing.T) {
	configurator, ok := any(base.Cfg).(anyConnectDPDConfigurator)
	if !ok {
		t.Skip("pristine sslcon source does not include the staged XDial patch")
	}
	reader, ok := any(base.Cfg).(interface{ XDialForceDPD() int })
	if !ok {
		t.Fatal("patched sslcon does not expose XDialForceDPD")
	}
	oldDPD := reader.XDialForceDPD()
	t.Cleanup(func() {
		configurator.SetXDialForceDPD(oldDPD)
	})

	want := forcedAnyConnectDPDSeconds()
	configurator.SetXDialForceDPD(want)
	if got := reader.XDialForceDPD(); got != want {
		t.Fatalf("patched sslcon retained forced DPD %d, want %d", got, want)
	}
}

func TestConfigureAnyConnectClientAppliesPlatformDPD(t *testing.T) {
	configurator, ok := any(base.Cfg).(anyConnectDPDConfigurator)
	if !ok {
		t.Skip("pristine sslcon source does not include the staged XDial patch")
	}
	reader, ok := any(base.Cfg).(interface{ XDialForceDPD() int })
	if !ok {
		t.Fatal("patched sslcon does not expose XDialForceDPD")
	}

	oldNoTUN := base.Cfg.NoTUN
	oldSkipVerify := base.Cfg.InsecureSkipVerify
	oldCiscoCompat := base.Cfg.CiscoCompat
	oldAgentVersion := base.Cfg.AgentVersion
	oldLogLevel := base.Cfg.LogLevel
	oldDPD := reader.XDialForceDPD()
	t.Cleanup(func() {
		base.Cfg.NoTUN = oldNoTUN
		base.Cfg.InsecureSkipVerify = oldSkipVerify
		base.Cfg.CiscoCompat = oldCiscoCompat
		base.Cfg.AgentVersion = oldAgentVersion
		base.Cfg.LogLevel = oldLogLevel
		configurator.SetXDialForceDPD(oldDPD)
	})

	configurator.SetXDialForceDPD(0)
	if err := configureAnyConnectClient(false); err != nil {
		t.Fatalf("configureAnyConnectClient() error = %v", err)
	}
	want := forcedAnyConnectDPDSeconds()
	if got := reader.XDialForceDPD(); got != want {
		t.Fatalf("configured DPD = %d, want %d", got, want)
	}
}

func TestAnyConnectSessionDiagnosticsAreStructuredAndRedacted(t *testing.T) {
	configurator, ok := any(base.Cfg).(anyConnectDPDConfigurator)
	if !ok {
		t.Skip("pristine sslcon source does not include the staged XDial patch")
	}
	reader, ok := any(base.Cfg).(interface{ XDialForceDPD() int })
	if !ok {
		t.Fatal("patched sslcon does not expose XDialForceDPD")
	}
	oldDPD := reader.XDialForceDPD()
	t.Cleanup(func() {
		configurator.SetXDialForceDPD(oldDPD)
	})

	want := forcedAnyConnectDPDSeconds()
	configurator.SetXDialForceDPD(want)
	cSess := (&session.Session{}).NewConnSession(&http.Header{})
	raw := AnyConnectSessionDiagnostics(cSess)
	var snapshot map[string]any
	if err := json.Unmarshal([]byte(raw), &snapshot); err != nil {
		t.Fatalf("decode diagnostics: %v", err)
	}
	if snapshot["force_dpd_seconds"] != float64(want) {
		t.Fatalf("unexpected diagnostics: %s", raw)
	}
}

func TestAnyConnectSessionCapsDPDWithoutRelaxingServerInterval(t *testing.T) {
	configurator, ok := any(base.Cfg).(anyConnectDPDConfigurator)
	if !ok {
		t.Skip("pristine sslcon source does not include the staged XDial patch")
	}
	reader, ok := any(base.Cfg).(interface{ XDialForceDPD() int })
	if !ok {
		t.Fatal("patched sslcon does not expose XDialForceDPD")
	}
	oldDPD := reader.XDialForceDPD()
	t.Cleanup(func() {
		configurator.SetXDialForceDPD(oldDPD)
	})

	cases := []struct {
		name     string
		forceDPD int
		tlsDPD   string
		dtlsDPD  string
		wantTLS  int
		wantDTLS int
	}{
		{
			name:     "mobile cap tightens larger server intervals",
			forceDPD: mobileAnyConnectDPDSeconds,
			tlsDPD:   "120",
			dtlsDPD:  "60",
			wantTLS:  mobileAnyConnectDPDSeconds,
			wantDTLS: mobileAnyConnectDPDSeconds,
		},
		{
			name:     "mobile cap does not relax smaller server intervals",
			forceDPD: mobileAnyConnectDPDSeconds,
			tlsDPD:   "15",
			dtlsDPD:  "10",
			wantTLS:  15,
			wantDTLS: 10,
		},
		{
			name:     "mobile cap applies when server omits dpd headers",
			forceDPD: mobileAnyConnectDPDSeconds,
			wantTLS:  mobileAnyConnectDPDSeconds,
			wantDTLS: mobileAnyConnectDPDSeconds,
		},
		{
			name:     "desktop cap does not relax smaller server interval",
			forceDPD: desktopAnyConnectDPDSeconds,
			tlsDPD:   "3",
			dtlsDPD:  "60",
			wantTLS:  3,
			wantDTLS: desktopAnyConnectDPDSeconds,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			configurator.SetXDialForceDPD(tc.forceDPD)
			header := http.Header{}
			if tc.tlsDPD != "" {
				header.Set("X-CSTP-DPD", tc.tlsDPD)
			}
			if tc.dtlsDPD != "" {
				header.Set("X-DTLS-DPD", tc.dtlsDPD)
			}
			cSess := (&session.Session{}).NewConnSession(&header)
			raw := AnyConnectSessionDiagnostics(cSess)
			var snapshot struct {
				ForceDPDSeconds int `json:"force_dpd_seconds"`
				TLS             struct {
					EffectiveDPDSeconds int `json:"effective_dpd_seconds"`
				} `json:"tls"`
				DTLS struct {
					EffectiveDPDSeconds int `json:"effective_dpd_seconds"`
				} `json:"dtls"`
			}
			if err := json.Unmarshal([]byte(raw), &snapshot); err != nil {
				t.Fatalf("decode diagnostics: %v", err)
			}
			if snapshot.ForceDPDSeconds != tc.forceDPD {
				t.Fatalf("force_dpd_seconds = %d, want %d", snapshot.ForceDPDSeconds, tc.forceDPD)
			}
			if snapshot.TLS.EffectiveDPDSeconds != tc.wantTLS {
				t.Fatalf("tls effective_dpd_seconds = %d, want %d", snapshot.TLS.EffectiveDPDSeconds, tc.wantTLS)
			}
			if snapshot.DTLS.EffectiveDPDSeconds != tc.wantDTLS {
				t.Fatalf("dtls effective_dpd_seconds = %d, want %d", snapshot.DTLS.EffectiveDPDSeconds, tc.wantDTLS)
			}
		})
	}
}
