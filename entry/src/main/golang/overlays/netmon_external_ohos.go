// Copyright (c) Tailscale Inc & contributors
// SPDX-License-Identifier: BSD-3-Clause

package netmon

import (
	"errors"

	"tailscale.com/types/logger"
	"tailscale.com/util/eventbus"
)

const harmonyUnderlayInterfaceName = "harmony-underlay"

// NewExternal returns a monitor driven exclusively by platform callbacks.
// HarmonyOS denies Linux route-netlink access, and polling for time jumps would
// add a recurring wakeup while the VPN is idle.
func NewExternal(bus *eventbus.Bus, logf logger.Logf) (*Monitor, error) {
	logf = logger.WithPrefix(logf, "monitor: ")
	m := &Monitor{
		logf:    logf,
		b:       bus.Client("netmon"),
		change:  make(chan bool, 1),
		stop:    make(chan struct{}),
		started: true,
	}
	m.changed = eventbus.Publish[ChangeDelta](m.b)
	state, err := m.interfaceStateUncached()
	if err != nil {
		return nil, err
	}
	setHarmonyDefaultRoute(state)
	m.ifState = state
	return m, nil
}

// InjectExternalMajorEvent publishes a platform-confirmed underlay transition.
// Marking it major makes upstream close stale control TCP connections, rebind
// magicsock and DERP, and rebuild the DNS configuration.
func InjectExternalMajorEvent(m *Monitor) error {
	if m == nil {
		return errors.New("nil external network monitor")
	}
	newState, err := m.interfaceStateUncached()
	if err != nil {
		return err
	}
	setHarmonyDefaultRoute(newState)

	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return errors.New("external network monitor is closed")
	}
	oldState := m.ifState
	delta, err := NewChangeDelta(oldState, newState, 0, true)
	if err != nil {
		m.mu.Unlock()
		return err
	}
	delta.DefaultInterfaceChanged = true
	delta.InterfaceIPsChanged = true
	delta.DefaultInterfaceMaybeViable = newState.AnyInterfaceUp()
	delta.RebindLikelyRequired = delta.DefaultInterfaceMaybeViable
	m.ifState = newState
	m.changed.Publish(*delta)
	for _, callback := range m.cbs {
		go callback(delta)
	}
	m.mu.Unlock()
	return nil
}

func setHarmonyDefaultRoute(state *State) {
	if state.AnyInterfaceUp() {
		state.DefaultRouteInterface = harmonyUnderlayInterfaceName
	} else {
		state.DefaultRouteInterface = ""
	}
}
