package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

type resolverEntry struct {
	Proto  string // "doh" or "dot"
	Target string // https://... for doh, host:port for dot
}

func (r resolverEntry) String() string {
	if r.Proto == "dot" {
		return "tls://" + r.Target
	}
	return r.Target
}

type dnsRecord struct {
	IP  string
	TTL uint32
}

var (
	dohClientsMu sync.Mutex
	dohClients   = map[string]*http.Client{}
)

// parseDNSARecords parses A records and returns (records, minTTLSeconds, error).
// For DoH (RFC 8484) respID == 0 is allowed when id != 0.
func parseDNSARecords(b []byte, id uint16) ([]dnsRecord, uint32, error) {
	if len(b) < 12 {
		return nil, 0, errors.New("short DNS response")
	}
	respID := binary.BigEndian.Uint16(b[:2])
	if id != 0 && respID != id && respID != 0 {
		return nil, 0, errors.New("invalid DNS response ID")
	}
	flags := binary.BigEndian.Uint16(b[2:4])
	if flags&0x8000 == 0 || flags&0x000F != 0 {
		return nil, 0, errors.New("DNS response error")
	}
	qd := int(binary.BigEndian.Uint16(b[4:6]))
	an := int(binary.BigEndian.Uint16(b[6:8]))
	p := 12
	var err error
	for i := 0; i < qd; i++ {
		p, err = skipDNSName(b, p)
		if err != nil || p+4 > len(b) {
			return nil, 0, errors.New("bad DNS question")
		}
		p += 4
	}
	out := make([]dnsRecord, 0, an)
	var minTTL uint32
	for i := 0; i < an; i++ {
		p, err = skipDNSName(b, p)
		if err != nil || p+10 > len(b) {
			return nil, 0, errors.New("bad DNS answer")
		}
		typ := binary.BigEndian.Uint16(b[p : p+2])
		class := binary.BigEndian.Uint16(b[p+2 : p+4])
		ttl := binary.BigEndian.Uint32(b[p+4 : p+8])
		rdlen := int(binary.BigEndian.Uint16(b[p+8 : p+10]))
		p += 10
		if p+rdlen > len(b) {
			return nil, 0, errors.New("bad DNS rdata")
		}
		if typ == 1 && class == 1 && rdlen == 4 {
			ip := net.IPv4(b[p], b[p+1], b[p+2], b[p+3])
			if !ip.IsUnspecified() && !ip.IsLoopback() && !ip.IsMulticast() {
				out = append(out, dnsRecord{IP: ip.String(), TTL: ttl})
				if minTTL == 0 || ttl < minTTL {
					minTTL = ttl
				}
			}
		}
		p += rdlen
	}
	if len(out) == 0 {
		return nil, 0, errors.New("DNS response has no A records")
	}
	if minTTL == 0 {
		minTTL = 300
	}
	return out, minTTL, nil
}

func getDoHHTTPClient(bootstrapServers []string, timeout time.Duration) (*http.Client, error) {
	roots, err := androidRootPool()
	if err != nil {
		return nil, err
	}
	key := strings.Join(bootstrapServers, ",") + "|" + timeout.String()
	dohClientsMu.Lock()
	if c, ok := dohClients[key]; ok {
		dohClientsMu.Unlock()
		return c, nil
	}
	// Keep cache small so changing bootstrap lists never leaks transports.
	if len(dohClients) > 8 {
		for k, old := range dohClients {
			old.CloseIdleConnections()
			delete(dohClients, k)
		}
	}
	tr := &http.Transport{
		Proxy:             nil,
		ForceAttemptHTTP2: true,
		MaxIdleConns:      32,
		IdleConnTimeout:   90 * time.Second,
		TLSClientConfig: &tls.Config{
			RootCAs:    roots,
			MinVersion: tls.VersionTLS12,
		},
		TLSHandshakeTimeout: timeout,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, port, serr := net.SplitHostPort(addr)
			if serr != nil {
				return nil, serr
			}
			ips, rerr := resolveViaBootstrap(host, bootstrapServers, timeout/2)
			if rerr != nil {
				return nil, rerr
			}
			var lastErr error
			dialer := net.Dialer{Timeout: timeout, KeepAlive: 30 * time.Second}
			for _, ip := range ips {
				conn, derr := dialer.DialContext(ctx, "tcp4", net.JoinHostPort(ip, port))
				if derr == nil {
					return conn, nil
				}
				lastErr = derr
			}
			if lastErr == nil {
				lastErr = errors.New("no resolved IPv4")
			}
			return nil, lastErr
		},
	}
	client := &http.Client{
		Transport: tr,
		Timeout:   timeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	dohClients[key] = client
	dohClientsMu.Unlock()
	return client, nil
}

// dohQueryRecords executes RFC 8484 DoH POST over HTTP/2 (preferred) or HTTP/1.1.
// Native HTTP/2 unlocks servers such as dns.malw.link that reject HTTP/1.1 with 505.
func dohQueryRecords(resolver, domain string, bootstrapServers []string, timeout time.Duration) ([]dnsRecord, uint32, error) {
	u, err := url.Parse(resolver)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" {
		return nil, 0, errors.New("invalid DoH URL")
	}
	if len(bootstrapServers) == 0 {
		return nil, 0, errors.New("no bootstrap DNS servers")
	}
	qid := randomID()
	q, err := dnsPacket(domain, qid)
	if err != nil {
		return nil, 0, err
	}
	client, err := getDoHHTTPClient(bootstrapServers, timeout)
	if err != nil {
		return nil, 0, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, resolver, bytes.NewReader(q))
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	req.Header.Set("User-Agent", "AIUnblock/"+version)

	resp, err := client.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, 0, fmt.Errorf("DoH HTTP %d (%s)", resp.StatusCode, resp.Proto)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 65536))
	if err != nil {
		return nil, 0, err
	}
	return parseDNSARecords(body, qid)
}

// dotQueryRecords executes RFC 7858 DNS-over-TLS on port 853 (or custom port).
func dotQueryRecords(rawTarget, domain string, bootstrapServers []string, timeout time.Duration) ([]dnsRecord, uint32, error) {
	host, port, err := parseDotHostPort(rawTarget)
	if err != nil {
		return nil, 0, err
	}
	if len(bootstrapServers) == 0 {
		return nil, 0, errors.New("no bootstrap DNS servers")
	}
	ips, err := resolveViaBootstrap(host, bootstrapServers, timeout/2)
	if err != nil {
		return nil, 0, err
	}
	qid := randomID()
	q, err := dnsPacket(domain, qid)
	if err != nil {
		return nil, 0, err
	}
	roots, err := androidRootPool()
	if err != nil {
		return nil, 0, err
	}
	var lastErr error = errors.New("no DoT server answered")
	for _, ip := range ips {
		d := net.Dialer{Timeout: timeout, KeepAlive: 15 * time.Second}
		raw, e := d.Dial("tcp4", net.JoinHostPort(ip, port))
		if e != nil {
			lastErr = e
			continue
		}
		tc := tls.Client(raw, &tls.Config{
			ServerName: host,
			RootCAs:    roots,
			MinVersion: tls.VersionTLS12,
		})
		_ = tc.SetDeadline(time.Now().Add(timeout))
		if e = tc.Handshake(); e != nil {
			raw.Close()
			lastErr = e
			continue
		}
		frame := make([]byte, 2+len(q))
		binary.BigEndian.PutUint16(frame[:2], uint16(len(q)))
		copy(frame[2:], q)
		if _, e = tc.Write(frame); e != nil {
			tc.Close()
			lastErr = e
			continue
		}
		var lenBuf [2]byte
		if _, e = io.ReadFull(tc, lenBuf[:]); e != nil {
			tc.Close()
			lastErr = e
			continue
		}
		respLen := int(binary.BigEndian.Uint16(lenBuf[:]))
		if respLen <= 0 || respLen > 8192 {
			tc.Close()
			lastErr = errors.New("invalid DoT response length")
			continue
		}
		body := make([]byte, respLen)
		if _, e = io.ReadFull(tc, body); e != nil {
			tc.Close()
			lastErr = e
			continue
		}
		tc.Close()
		recs, ttl, pe := parseDNSARecords(body, qid)
		if pe != nil {
			lastErr = pe
			continue
		}
		return recs, ttl, nil
	}
	return nil, 0, lastErr
}

func parseDotHostPort(raw string) (string, string, error) {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(s, "tls://")
	s = strings.TrimPrefix(s, "https://")
	if idx := strings.IndexByte(s, '/'); idx >= 0 {
		s = s[:idx]
	}
	if s == "" {
		return "", "", errors.New("empty DoT host")
	}
	if host, port, err := net.SplitHostPort(s); err == nil {
		if !validHostname(strings.ToLower(host)) {
			return "", "", errors.New("invalid DoT host")
		}
		return strings.ToLower(host), port, nil
	}
	if !validHostname(strings.ToLower(s)) {
		return "", "", errors.New("invalid DoT host")
	}
	return strings.ToLower(s), "853", nil
}

func queryResolverRecords(entry resolverEntry, domain string, bootstrapServers []string, timeout time.Duration) ([]dnsRecord, uint32, error) {
	switch entry.Proto {
	case "doh":
		return dohQueryRecords(entry.Target, domain, bootstrapServers, timeout)
	case "dot":
		return dotQueryRecords(entry.Target, domain, bootstrapServers, timeout)
	default:
		return nil, 0, fmt.Errorf("unsupported resolver proto %q", entry.Proto)
	}
}

func parseResolverSpec(raw string) (resolverEntry, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return resolverEntry{}, false
	}
	lower := strings.ToLower(s)
	if strings.HasPrefix(lower, "https://") {
		if u, err := url.Parse(s); err == nil && u.Hostname() != "" {
			return resolverEntry{Proto: "doh", Target: s}, true
		}
		return resolverEntry{}, false
	}
	if strings.HasPrefix(lower, "tls://") {
		host, port, err := parseDotHostPort(s)
		if err != nil {
			return resolverEntry{}, false
		}
		return resolverEntry{Proto: "dot", Target: net.JoinHostPort(host, port)}, true
	}
	return resolverEntry{}, false
}

func loadResolversFromFiles(files []string) []resolverEntry {
	seen := map[string]bool{}
	out := make([]resolverEntry, 0, 16)
	for _, path := range files {
		path = strings.TrimSpace(path)
		if path == "" {
			continue
		}
		f, err := os.Open(path)
		if err != nil {
			continue
		}
		s := bufio.NewScanner(f)
		for s.Scan() {
			line := strings.TrimSpace(s.Text())
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			fields := strings.Fields(line)
			if len(fields) != 2 {
				continue
			}
			switch strings.ToUpper(fields[0]) {
			case "DOH":
				if e, ok := parseResolverSpec(fields[1]); ok && e.Proto == "doh" && !seen[e.String()] {
					seen[e.String()] = true
					out = append(out, e)
				}
			case "DOT":
				val := fields[1]
				if !strings.HasPrefix(strings.ToLower(val), "tls://") {
					val = "tls://" + val
				}
				if e, ok := parseResolverSpec(val); ok && e.Proto == "dot" && !seen[e.String()] {
					seen[e.String()] = true
					out = append(out, e)
				}
			}
		}
		f.Close()
	}
	return out
}

func dohQuery(resolver, domain string, bootstrapServers []string, timeout time.Duration) ([]string, error) {
	recs, _, err := dohQueryRecords(resolver, domain, bootstrapServers, timeout)
	if err != nil {
		return nil, err
	}
	ips := make([]string, 0, len(recs))
	for _, r := range recs {
		ips = append(ips, r.IP)
	}
	return ips, nil
}
