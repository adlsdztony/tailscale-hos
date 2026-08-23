package main

import "io"

const maxConsecutiveEmptyTUNReads = 3

// normalizeTUNRead treats a successful zero-byte read as EOF. HarmonyOS can
// report a destroyed VPN fd as readable while returning zero bytes; accepting
// that as an empty packet creates an unbounded poll/read loop.
func normalizeTUNRead(n int, err error) error {
	if err != nil {
		return err
	}
	if n == 0 {
		return io.EOF
	}
	return nil
}

type tunReadLivenessGuard struct {
	consecutiveEmptyReads int
}

func (g *tunReadLivenessGuard) observeEmptyRead() bool {
	g.consecutiveEmptyReads++
	return g.consecutiveEmptyReads >= maxConsecutiveEmptyTUNReads
}

func (g *tunReadLivenessGuard) reset() {
	g.consecutiveEmptyReads = 0
}
