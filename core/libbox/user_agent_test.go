package libbox

import (
	"testing"

	"github.com/kafeifei/xdial/core/engine"
)

func TestSetClientVersionForwardsToEngine(t *testing.T) {
	old := engine.ClientVersion()
	t.Cleanup(func() {
		engine.SetClientVersion(old)
	})

	SetClientVersion("0.9.15")
	if got := engine.ClientVersion(); got != "0.9.15" {
		t.Fatalf("engine.ClientVersion() = %q, want %q", got, "0.9.15")
	}

	SetClientVersion("")
	if got := engine.ClientVersion(); got != "" {
		t.Fatalf("engine.ClientVersion() = %q, want empty", got)
	}
}
