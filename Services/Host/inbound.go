package main

import (
	"context"
	"net"
	"sync"
)

// Track sockets below TLS so closing an ingress also closes hijacked WebSockets.
// Each listener owns only its own generation, never the outbound tsnet node.
type inboundListener struct {
	net.Listener
	ctx    context.Context
	cancel context.CancelFunc
	mu     sync.Mutex
	conns  map[*inboundConn]struct{}
	once   sync.Once
	err    error
}

type inboundConn struct {
	net.Conn
	owner *inboundListener
}

func newInboundListener(ln net.Listener) *inboundListener {
	ctx, cancel := context.WithCancel(context.Background())
	return &inboundListener{Listener: ln, ctx: ctx, cancel: cancel, conns: make(map[*inboundConn]struct{})}
}

func (l *inboundListener) Accept() (net.Conn, error) {
	raw, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	c := &inboundConn{Conn: raw, owner: l}
	l.mu.Lock()
	if l.ctx.Err() != nil {
		l.mu.Unlock()
		_ = raw.Close()
		return nil, net.ErrClosed
	}
	l.conns[c] = struct{}{}
	l.mu.Unlock()
	return c, nil
}

func (c *inboundConn) Close() error {
	c.owner.mu.Lock()
	delete(c.owner.conns, c)
	c.owner.mu.Unlock()
	return c.Conn.Close()
}

func (l *inboundListener) Close() error {
	l.once.Do(func() {
		l.cancel()
		l.err = l.Listener.Close()
		l.mu.Lock()
		active := l.conns
		l.conns = nil
		l.mu.Unlock()
		for c := range active {
			_ = c.Close()
		}
	})
	return l.err
}
