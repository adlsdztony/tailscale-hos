package main

import (
	"errors"
	"io"
	"testing"
)

func TestNormalizeTUNRead(t *testing.T) {
	sentinel := errors.New("read failed")
	for _, test := range []struct {
		name string
		n    int
		err  error
		want error
	}{
		{name: "packet", n: 128},
		{name: "zero is EOF", want: io.EOF},
		{name: "error preserved", err: sentinel, want: sentinel},
	} {
		t.Run(test.name, func(t *testing.T) {
			if got := normalizeTUNRead(test.n, test.err); !errors.Is(got, test.want) {
				t.Fatalf("normalizeTUNRead(%d, %v) = %v, want %v", test.n, test.err, got, test.want)
			}
		})
	}
}

func TestTUNReadLivenessGuard(t *testing.T) {
	var guard tunReadLivenessGuard
	for i := 1; i < maxConsecutiveEmptyTUNReads; i++ {
		if guard.observeEmptyRead() {
			t.Fatalf("empty read %d triggered recovery too early", i)
		}
	}
	if !guard.observeEmptyRead() {
		t.Fatal("empty read threshold did not trigger recovery")
	}
	guard.reset()
	if guard.observeEmptyRead() {
		t.Fatal("reset did not clear the empty-read count")
	}
}
