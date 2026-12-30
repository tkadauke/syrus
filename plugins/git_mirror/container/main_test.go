package main

import (
	"bytes"
	"log"
	"strings"
	"testing"
)

const (
	firstToken  = "11111111111111111111111111111111"
	secondToken = "22222222222222222222222222222222"
)

func TestParseTokensAcceptsSingleToken(t *testing.T) {
	tokens, err := parseTokens(firstToken)
	if err != nil {
		t.Fatal(err)
	}
	if len(tokens) != 1 || tokens[0] != firstToken {
		t.Fatalf("tokens = %q", tokens)
	}
}

func TestParseTokensTrimsWhitespaceAndIgnoresEmptyEntries(t *testing.T) {
	tokens, err := parseTokens(" ,  " + firstToken + ",,\t" + secondToken + "  ,")
	if err != nil {
		t.Fatal(err)
	}
	if len(tokens) != 2 || tokens[0] != firstToken || tokens[1] != secondToken {
		t.Fatalf("tokens = %q", tokens)
	}
}

func TestParseTokensRejectsAnyShortEntry(t *testing.T) {
	for _, input := range []string{firstToken + ",too-short", firstToken[:31] + "," + secondToken} {
		if _, err := parseTokens(input); err == nil {
			t.Fatal("accepted a token shorter than 32 characters")
		}
	}
}

func TestConfiguredTokenLogContainsOnlyTheCount(t *testing.T) {
	var output bytes.Buffer
	logConfiguredTokens(log.New(&output, "", 0), 2)

	if got := output.String(); got != "git-mirror: 2 tokens configured\n" {
		t.Fatalf("log = %q", got)
	}
	if strings.Contains(output.String(), firstToken) || strings.Contains(output.String(), secondToken) {
		t.Fatalf("log contains token material: %q", output.String())
	}
}
