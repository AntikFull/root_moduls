package main

import (
	"testing"
)

func TestIsGoogleOriginIp(t *testing.T) {
	positives := []string{
		"142.251.154.2",
		"142.250.185.14",
		"172.217.16.14",
		"216.58.210.14",
		"74.125.131.100",
		"173.194.222.100",
		"209.85.233.100",
		"108.177.14.100",
		"64.233.165.100",
		"66.249.64.1",
		"216.239.32.21",
	}
	for _, ip := range positives {
		if !isGoogleOriginIp(ip) {
			t.Errorf("expected %s to be Google origin IP", ip)
		}
	}
	negatives := []string{
		"31.25.239.132",
		"144.31.159.185",
		"188.68.214.138",
		"217.144.190.216",
		"31.31.207.68",
	}
	for _, ip := range negatives {
		if isGoogleOriginIp(ip) {
			t.Errorf("expected %s NOT to be Google origin IP", ip)
		}
	}
}

func TestIsAcceptableHTTPStatus(t *testing.T) {
	cases := []struct {
		domain string
		code   int
		cf     string
		want   bool
	}{
		{"gemini.google.com", 200, "", true},
		{"gemini.google.com", 302, "", true},
		{"gemini.google.com", 403, "", false},
		{"gemini.google.com", 404, "", false},
		{"gemini.google.com", 429, "", false},
		{"gemini.google.com", 451, "", false},
		{"gemini.google.com", 502, "", false},
		{"robinfrontend-pa.googleapis.com", 404, "", true},
		{"robinfrontend-pa.googleapis.com", 401, "", true},
		{"robinfrontend-pa.googleapis.com", 403, "", false},
		{"generativelanguage.googleapis.com", 404, "", true},
		{"generativelanguage.googleapis.com", 403, "", false},
		{"api.openai.com", 401, "", true},
		{"claude.ai", 403, "challenge", true},
		{"claude.ai", 403, "", false},
	}
	for _, tc := range cases {
		got := isAcceptableHTTPStatus(tc.domain, tc.code, tc.cf)
		if got != tc.want {
			t.Errorf("domain=%s code=%d cf=%q: got %v want %v", tc.domain, tc.code, tc.cf, got, tc.want)
		}
	}
}

func TestIsBlockedLoc(t *testing.T) {
	if !isBlockedLoc("RU", "RU,BY") {
		t.Error("expected RU blocked")
	}
	if !isBlockedLoc("by", "RU,BY") {
		t.Error("expected by blocked")
	}
	if isBlockedLoc("DE", "RU,BY") {
		t.Error("expected DE allowed")
	}
	if isBlockedLoc("", "RU,BY") {
		t.Error("expected empty loc allowed")
	}
	if isBlockedLoc("RU", "off") {
		t.Error("expected off to allow all")
	}
}

func TestParseCatalogJSON(t *testing.T) {
	raw := []byte(`{
		"providers": [
			{
				"id": "p1", "name": "Confirmed", "enabled": true,
				"endpoints": [
					{"protocol": "doh", "url": "https://a.example/dns-query", "status": "confirmed", "reachability": "reachable"},
					{"protocol": "dot", "url": "tls://a.example", "status": "confirmed", "reachability": "reachable"},
					{"protocol": "doh", "url": "https://old.example/dns-query", "status": "retired", "reachability": "reachable"},
					{"protocol": "doh", "url": "https://down.example/dns-query", "status": "confirmed", "reachability": "unreachable"}
				]
			},
			{
				"id": "p2", "name": "Experimental", "enabled": true,
				"endpoints": [
					{"protocol": "doh", "url": "https://exp-ok.example/dns-query", "status": "experimental", "reachability": "reachable", "local_transport_ok": true, "services": ["gemini"]},
					{"protocol": "doh", "url": "https://exp-no.example/dns-query", "status": "experimental", "reachability": "reachable", "local_transport_ok": false, "services": ["gemini"]}
				]
			},
			{
				"id": "p3", "name": "Disabled", "enabled": false,
				"endpoints": [
					{"protocol": "doh", "url": "https://dis.example/dns-query", "status": "confirmed", "reachability": "reachable"}
				]
			}
		]
	}`)
	entries, total, err := parseCatalogJSON(raw)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if total != 2 {
		t.Errorf("total providers: got %d want 2", total)
	}
	if len(entries) != 3 ||
		entries[0].String() != "https://a.example/dns-query" ||
		entries[1].String() != "tls://a.example:853" ||
		entries[2].String() != "https://exp-ok.example/dns-query" {
		t.Errorf("unexpected entries: %v", entries)
	}
}

func TestUpstreamTrackerFailover(t *testing.T) {
	tr := newUpstreamTracker()
	tr.markGood("gemini.google.com", "144.31.159.185")
	got := tr.orderCandidates("gemini.google.com", []string{"31.25.239.132", "144.31.159.185"})
	if len(got) != 2 || got[0] != "144.31.159.185" || got[1] != "31.25.239.132" {
		t.Errorf("expected lastGood first, got %v", got)
	}
	tr.markBad("144.31.159.185")
	got = tr.orderCandidates("gemini.google.com", []string{"144.31.159.185", "31.25.239.132"})
	if len(got) != 2 || got[0] != "31.25.239.132" || got[1] != "144.31.159.185" {
		t.Errorf("expected healthy first and cooling last, got %v", got)
	}
	tr.markBadDomain("accounts.google.com", "191.217.212.117")
	// Partial proxy must be demoted for accounts.google.com...
	got = tr.orderCandidates("accounts.google.com", []string{"191.217.212.117", "217.144.190.216"})
	if len(got) != 2 || got[0] != "217.144.190.216" || got[1] != "191.217.212.117" {
		t.Errorf("expected domain-bad IP demoted for accounts.google.com, got %v", got)
	}
	// ...yet remain healthy for gemini.google.com where it works.
	got = tr.orderCandidates("gemini.google.com", []string{"191.217.212.117", "217.144.190.216"})
	if len(got) != 2 || got[0] != "191.217.212.117" {
		t.Errorf("expected IP still healthy for gemini.google.com, got %v", got)
	}
}

func TestParseDotHostPort(t *testing.T) {
	h, p, err := parseDotHostPort("tls://free.pereval.top")
	if err != nil || h != "free.pereval.top" || p != "853" {
		t.Errorf("got %s:%s err=%v", h, p, err)
	}
	h, p, err = parseDotHostPort("tls://dns.example.com:8853/path")
	if err != nil || h != "dns.example.com" || p != "8853" {
		t.Errorf("got %s:%s err=%v", h, p, err)
	}
}
