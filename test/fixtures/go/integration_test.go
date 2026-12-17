//go:build integration

package main

import (
	"os/exec"
	"strings"
	"testing"
)

func TestIntegrationBinary(t *testing.T) {
	out, err := exec.Command("go", "run", ".").Output()
	if err != nil || strings.TrimSpace(string(out)) != "5" {
		t.Fatalf("go run . = %q, %v", out, err)
	}
}
