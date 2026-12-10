package libbox

import (
	"context"
	stdjson "encoding/json"
	"fmt"
	"github.com/kafeifei/xdial/core/recovery"
	"io"
	"time"

	"github.com/kafeifei/xdial/core/engine"
	"sslcon/session"
)

// A recovery belongs to the leased protocol capability, never to the Box or
// the candidate that first waited for it. Cancelling a waiter cannot cancel a
// committed Line's recovery; the pool's last-lease boundary cancels the owner.
type anyConnectRecovery struct {
	done    chan struct{}
	settled chan struct{}
	err     error
}

func (c *anyConnectRuntimeCapability) attachOwner(l *Libbox, networkManaged bool) context.Context {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.ownerCtx == nil {
		c.ownerCtx, c.ownerCancel = context.WithCancel(context.Background())
		if c.stopped {
			c.ownerCancel()
		}
	}
	if c.owner == nil {
		c.owner = l
	}
	c.networkManaged = c.networkManaged || networkManaged
	return c.ownerCtx
}

func (c *anyConnectRuntimeCapability) cancelOwner() {
	c.mu.Lock()
	if c.ownerCancel != nil {
		c.ownerCancel()
	}
	c.mu.Unlock()
}

// observeNetwork records the epoch and its Underlay identity. A session
// established before the first observation was established on that network.
func (c *anyConnectRuntimeCapability) observeNetwork(epoch string, underlay lineNetworkUnderlay, config *engine.VPNConfig) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.networkEpoch != epoch {
		c.networkEpoch = epoch
		c.lastRecoveryError = nil
	}
	if underlay.defaultInterface != "" {
		c.networkUnderlay = underlay
		if c.sessionInterface == "" && c.session != nil {
			c.sessionInterface = underlay.defaultInterface
		}
	}
	if c.sessionEpoch == "" && c.session != nil {
		c.sessionEpoch = epoch
	}
	if config != nil {
		c.config = *config
	}
}

// The sslcon sockets are unbound and stay on the interface the kernel chose
// when they connected (the default route at that time). Only when that
// interface is absent from the observed Underlay is the session provably dead
// and re-established at once, instead of after a probe timeout or DPD.
//
// A moved default route alone proves nothing: the old interface may still
// carry the session (Wi-Fi stays up after an Ethernet dock is plugged in), and
// the committed generation keeps carrying traffic while a candidate prepares.
// That session is left to the readiness probe, where only a structured
// transient failure forces a reconnect. So is an interface that kept its name
// and index but changed address: the snapshot cannot tell, the probe can.
func (c *anyConnectRuntimeCapability) transportCarrierGoneLocked() bool {
	return c.networkManaged && c.session != nil &&
		c.sessionInterface != "" && c.networkUnderlay.interfaces != nil &&
		!c.networkUnderlay.interfaces[c.sessionInterface]
}

// anyConnectStaleProbeBudget is the first readiness probe's share when the
// session's age on the current network is unknown. It only has to expose a
// session left over from an earlier network, so it stays short.
var anyConnectStaleProbeBudget = 2 * time.Second

// readinessProbeBudget bounds the probe that decides whether the session must
// be re-established. A session established on this epoch was just
// authenticated over this Underlay, and its handshake took several round
// trips; a healthy probe through it takes fewer. Half of that handshake time
// keeps the probe from declaring a slow but working network dead (about one
// second per round trip made the fixed budget expire every time). A session
// from another epoch keeps the short budget: its handshake measured a network
// that is gone.
func (c *anyConnectRuntimeCapability) readinessProbeBudget(epoch string) time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	budget := anyConnectStaleProbeBudget
	if c.session != nil && epoch != "" && c.sessionEpoch == epoch && c.sessionConnectTime/2 > budget {
		budget = c.sessionConnectTime / 2
	}
	return budget
}

func (c *anyConnectRuntimeCapability) ensureTransport(ctx context.Context, force bool, expectedRevision ...uint64) error {
	c.mu.Lock()
	if c.stopped || c.ownerCtx == nil || c.ownerCtx.Err() != nil {
		c.mu.Unlock()
		return context.Canceled
	}
	work := c.recovery
	if work == nil {
		if c.networkManaged && c.lastRecoveryEpoch == c.networkEpoch && c.lastRecoveryRevision == c.revision {
			if c.lastRecoveryError != nil {
				err := c.lastRecoveryError
				c.mu.Unlock()
				return err
			}
			// A successful protocol recovery followed by an unsuccessful exit
			// proof does not grant each Scene another login budget. A genuinely
			// closed session still starts its own owner recovery below.
			if force && preparedAnyConnectSessionAlive(c.session) {
				c.mu.Unlock()
				return nil
			}
		}
		if force && len(expectedRevision) > 0 && c.revision != expectedRevision[0] && c.bridge != nil && preparedAnyConnectSessionAlive(c.session) {
			c.mu.Unlock()
			return nil
		}
		// A session whose interface left the Underlay is re-established once,
		// through this same owner. While the host reports no usable network it
		// is left to DPD: replacing it could only wait.
		carrierGone := c.transportCarrierGoneLocked() && c.owner != nil && c.owner.recoveryGate.state().open
		if !force && !carrierGone && c.bridge != nil && c.line != nil && c.line.available() && preparedAnyConnectSessionAlive(c.session) {
			c.mu.Unlock()
			return nil
		}
		work = &anyConnectRecovery{done: make(chan struct{}), settled: make(chan struct{})}
		c.lastRecoverySettled = work.settled
		c.recovery = work
		go c.runRecovery(work)
	}
	c.mu.Unlock()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-work.done:
		return work.err
	}
}

func (c *anyConnectRuntimeCapability) runRecovery(work *anyConnectRecovery) {
	defer close(work.settled)
	c.mu.Lock()
	owner, ctx, config, strict := c.owner, c.ownerCtx, c.config, c.networkManaged
	epoch := c.networkEpoch
	oldBridge, oldSession := c.bridge, c.session
	c.mu.Unlock()
	if oldBridge != nil {
		c.deactivate(oldBridge, oldSession)
	}
	owner.syncAnyConnectCapability(c)
	if oldBridge != nil {
		oldBridge.Close()
	}
	if c.vpn != nil {
		disconnectVPNTransport(c.vpn)
	}
	// The budget is spent only on a network the host reports usable. While the
	// system sleeps (including Dark Wake) or has no usable Underlay, the Line
	// stays unavailable and this owner waits instead of exhausting its budget
	// and tearing down the transaction. A new epoch is a new network.
	budget := owner.newAnyConnectRecoveryBudget(
		func(reason string, used int) {
			owner.notifyAnyConnectCapabilityWaiting(c, reason, used)
		},
		func() bool {
			c.mu.Lock()
			defer c.mu.Unlock()
			if c.networkEpoch == epoch {
				return false
			}
			epoch = c.networkEpoch
			return true
		},
	)
	var lastErr error
	for {
		attempt, err := budget.next(ctx)
		if err != nil {
			if ctx.Err() != nil {
				lastErr = ctx.Err()
			} else if lastErr == nil {
				lastErr = err
			}
			break
		}
		// A later epoch may carry a freshly resolved dial address for the
		// same identity; each attempt dials with what the owner observed last.
		c.mu.Lock()
		attemptInterface, attemptEpoch := c.networkUnderlay.defaultInterface, c.networkEpoch
		config = c.config
		c.mu.Unlock()
		owner.notifyAnyConnectCapability(c, "line_reconnecting", attempt)
		attemptStarted := time.Now()
		info, err := reconnectVPNClient(c.vpn, config)
		connectTime := time.Since(attemptStarted)
		if err != nil {
			lastErr = err
			if !budget.settle() {
				disconnectVPNTransport(c.vpn)
				continue
			}
			if (strict && !recovery.IsTransient(err)) || engine.IsAnyConnectAuthError(err) {
				break
			}
			disconnectVPNTransport(c.vpn)
			continue
		}
		if ctx.Err() != nil {
			lastErr = ctx.Err()
			break
		}
		dns := anyConnectDNSServers(info.DNS)
		if len(dns) == 0 {
			lastErr = fmt.Errorf("AnyConnect did not provide a usable DNS server")
			break
		}
		bridge, err := engine.NewVPNBridge(info.VPNAddress, info.MTU)
		if err != nil {
			lastErr = err
			break
		}
		sess := c.vpn.Session()
		if sess == nil || !preparedAnyConnectSessionAlive(sess) {
			lastErr = io.EOF
			bridge.Close()
			disconnectVPNTransport(c.vpn)
			budget.settle()
			continue
		}
		bridge.Start(sess)
		encoded, _ := stdjson.Marshal(dns)
		if ctx.Err() != nil || !c.activate(bridge, sess, string(encoded), dns) {
			bridge.Close()
			lastErr = context.Canceled
			break
		}
		c.mu.Lock()
		c.sessionInterface = attemptInterface
		c.sessionEpoch, c.sessionConnectTime = attemptEpoch, connectTime
		c.mu.Unlock()
		owner.syncAnyConnectCapability(c)
		owner.notifyAnyConnectCapability(c, "line_connected", attempt)
		lastErr = nil
		break
	}
	if lastErr != nil && c.vpn != nil {
		c.vpn.Disconnect()
	}
	c.mu.Lock()
	work.err = lastErr
	c.lastRecoveryEpoch, c.lastRecoveryRevision, c.lastRecoveryError = epoch, c.revision, lastErr
	if c.recovery == work {
		c.recovery = nil
	}
	close(work.done)
	sess := c.session
	c.mu.Unlock()
	if lastErr == nil && sess != nil {
		owner.monitorRecoveredCapability(c, sess)
	} else if lastErr != nil && ctx.Err() == nil {
		owner.failAnyConnectCapabilityRecovery(c, epoch)
	}
}

func (c *anyConnectRuntimeCapability) waitRecoverySettlement() {
	c.mu.Lock()
	settled := c.lastRecoverySettled
	c.mu.Unlock()
	if settled != nil {
		<-settled
	}
}

func (l *Libbox) failAnyConnectCapabilityRecovery(c *anyConnectRuntimeCapability, epoch string) {
	l.mu.Lock()
	active := l.running && !l.cleaning && l.activeAnyConnectCapability == c && l.session == nil
	generation, line := l.generation, l.anyConnectLine
	failureMessage := anyConnectFailureMessage(l.anyConnectDiagnostics)
	c.mu.Lock()
	current := c.networkEpoch == epoch
	c.mu.Unlock()
	l.mu.Unlock()
	if active && current {
		l.failAfterAnyConnectReconnect(generation, line, failureMessage)
	}
}

// Keep Libbox's diagnostic projection synchronized only while this capability
// is still the active one. Candidate recovery cannot publish an active Line.
func (l *Libbox) syncAnyConnectCapability(c *anyConnectRuntimeCapability) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.activeAnyConnectCapability != c || !l.running || l.cleaning {
		return
	}
	snapshot := c.snapshot()
	l.bridge, l.session, l.anyConnectLine = snapshot.bridge, snapshot.session, snapshot.line
	l.dnsJSON = snapshot.dnsJSON
	if snapshot.session != nil {
		l.lastError = ""
		l.anyConnectDiagnostics = nil
	}
}

func (l *Libbox) notifyAnyConnectCapability(c *anyConnectRuntimeCapability, state string, attempt int) {
	l.mu.Lock()
	active := l.running && !l.cleaning && l.activeAnyConnectCapability == c
	l.mu.Unlock()
	if active {
		l.notifyStatus(anyConnectLineStatusJSON(state, attempt, maxAnyConnectReconnectAttempts))
	}
}

func (l *Libbox) notifyAnyConnectCapabilityWaiting(c *anyConnectRuntimeCapability, reason string, used int) {
	l.mu.Lock()
	active := l.running && !l.cleaning && l.activeAnyConnectCapability == c
	l.mu.Unlock()
	if active {
		l.notifyStatus(anyConnectLineWaitingStatusJSON(reason, used, maxAnyConnectReconnectAttempts))
	}
}

func (l *Libbox) newAnyConnectRecoveryBudget(
	onWait func(reason string, used int),
	freshEpoch func() bool,
) *lineRecoveryBudget {
	return newLineRecoveryBudget(
		&l.recoveryGate,
		maxAnyConnectReconnectAttempts,
		l.anyConnectReconnectDelay,
		onWait,
		freshEpoch,
	)
}

func (l *Libbox) monitorRecoveredCapability(c *anyConnectRuntimeCapability, sess *session.ConnSession) {
	l.mu.Lock()
	active := l.running && !l.cleaning && l.activeAnyConnectCapability == c && l.session == sess
	generation := l.generation
	l.mu.Unlock()
	if active {
		go l.monitorSession(generation, sess)
	}
}
