package main

import (
	"bufio"
	"log"
	"net"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	dnsCacheMinTTL       = 30 * time.Second
	dnsCacheMaxTTL       = 30 * time.Minute
	dnsNegativeCacheTTL  = 30 * time.Second
	upstreamCooldownTime = 3 * time.Minute
	failoverDialTimeout  = 2500 * time.Millisecond
	maxCacheEntries      = 512
	maxTrackedUpstreams  = 256
)

type cachedDNS struct {
	ips       []string
	expiresAt time.Time
	source    string
}

type inflightCall struct {
	done chan struct{}
	ips  []string
}

type smartDNSCache struct {
	mu           sync.RWMutex
	cache        map[string]cachedDNS
	negCache     map[string]time.Time
	inflightMu   sync.Mutex
	inflight     map[string]*inflightCall
	queryTimeout time.Duration
}

func newSmartDNSCache(queryTimeout time.Duration) *smartDNSCache {
	if queryTimeout <= 0 {
		queryTimeout = 2500 * time.Millisecond
	}
	return &smartDNSCache{
		cache:        map[string]cachedDNS{},
		negCache:     map[string]time.Time{},
		inflight:     map[string]*inflightCall{},
		queryTimeout: queryTimeout,
	}
}

func (c *smartDNSCache) resolve(domain string, resolvers []resolverEntry, bootstrap []string) []string {
	d := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(domain), "."))
	if d == "" || len(resolvers) == 0 || len(bootstrap) == 0 {
		return nil
	}
	now := time.Now()
	c.mu.RLock()
	entry, ok := c.cache[d]
	negExp, negOK := c.negCache[d]
	c.mu.RUnlock()

	if ok && len(entry.ips) > 0 {
		if now.After(entry.expiresAt) {
			// Stale-while-revalidate: return cached IPs immediately, refresh in background.
			go c.resolveSingleFlight(d, resolvers, bootstrap)
		}
		out := make([]string, len(entry.ips))
		copy(out, entry.ips)
		return out
	}
	if negOK && now.Before(negExp) {
		return nil
	}
	return c.resolveSingleFlight(d, resolvers, bootstrap)
}

func (c *smartDNSCache) resolveSingleFlight(domain string, resolvers []resolverEntry, bootstrap []string) []string {
	c.inflightMu.Lock()
	if call, ok := c.inflight[domain]; ok {
		c.inflightMu.Unlock()
		<-call.done
		return call.ips
	}
	call := &inflightCall{done: make(chan struct{})}
	c.inflight[domain] = call
	c.inflightMu.Unlock()

	ips := c.raceResolvers(domain, resolvers, bootstrap)

	c.mu.Lock()
	if len(c.cache) > maxCacheEntries {
		c.cache = map[string]cachedDNS{}
	}
	if len(c.negCache) > maxCacheEntries {
		c.negCache = map[string]time.Time{}
	}
	if len(ips) > 0 {
		delete(c.negCache, domain)
	} else {
		c.negCache[domain] = time.Now().Add(dnsNegativeCacheTTL)
	}
	c.mu.Unlock()

	call.ips = ips
	close(call.done)
	c.inflightMu.Lock()
	delete(c.inflight, domain)
	c.inflightMu.Unlock()
	return ips
}

func (c *smartDNSCache) raceResolvers(domain string, resolvers []resolverEntry, bootstrap []string) []string {
	// Cap concurrent upstream DNS requests per miss so slow mobile links stay light.
	limit := len(resolvers)
	if limit > 6 {
		limit = 6
	}
	type raceResult struct {
		ips    []string
		ttl    uint32
		source string
	}
	ch := make(chan raceResult, limit)
	filterGoogle := isGoogleDomain(domain)
	for i := 0; i < limit; i++ {
		go func(e resolverEntry) {
			recs, ttl, err := queryResolverRecords(e, domain, bootstrap, c.queryTimeout)
			if err != nil {
				ch <- raceResult{}
				return
			}
			ips := make([]string, 0, len(recs))
			for _, r := range recs {
				if filterGoogle && isGoogleOriginIp(r.IP) {
					continue
				}
				ips = append(ips, r.IP)
			}
			ch <- raceResult{ips: ips, ttl: ttl, source: e.String()}
		}(resolvers[i])
	}
	for i := 0; i < limit; i++ {
		r := <-ch
		if len(r.ips) > 0 {
			ttlDur := time.Duration(r.ttl) * time.Second
			if ttlDur < dnsCacheMinTTL {
				ttlDur = dnsCacheMinTTL
			}
			if ttlDur > dnsCacheMaxTTL {
				ttlDur = dnsCacheMaxTTL
			}
			c.mu.Lock()
			c.cache[domain] = cachedDNS{
				ips:       r.ips,
				expiresAt: time.Now().Add(ttlDur),
				source:    r.source,
			}
			c.mu.Unlock()
			return r.ips
		}
	}
	return nil
}

type upstreamTracker struct {
	mu            sync.RWMutex
	lastGood      map[string]string    // domain -> IP
	failures      map[string]time.Time // IP -> last dial failure time
	domainBad     map[string]time.Time // domain|IP -> last pre-ServerHello EOF/failure time
}

func newUpstreamTracker() *upstreamTracker {
	return &upstreamTracker{
		lastGood:  map[string]string{},
		failures:  map[string]time.Time{},
		domainBad: map[string]time.Time{},
	}
}

func (u *upstreamTracker) getLastGood(domain string) string {
	u.mu.RLock()
	ip := u.lastGood[domain]
	failedAt, bad := u.failures[ip]
	domAt, domBad := u.domainBad[domain+"|"+ip]
	u.mu.RUnlock()
	if ip == "" {
		return ""
	}
	if bad && time.Since(failedAt) < upstreamCooldownTime {
		return ""
	}
	if domBad && time.Since(domAt) < upstreamCooldownTime {
		return ""
	}
	return ip
}

func (u *upstreamTracker) markGood(domain, ip string) {
	u.mu.Lock()
	if len(u.lastGood) > maxTrackedUpstreams {
		u.lastGood = map[string]string{}
	}
	u.lastGood[domain] = ip
	delete(u.failures, ip)
	delete(u.domainBad, domain+"|"+ip)
	u.mu.Unlock()
}

func (u *upstreamTracker) markBad(ip string) {
	u.mu.Lock()
	if len(u.failures) > maxTrackedUpstreams {
		u.failures = map[string]time.Time{}
	}
	u.failures[ip] = time.Now()
	u.mu.Unlock()
}

// markBadDomain records that an upstream accepted TCP but dropped/failed TLS
// for this specific SNI before returning any ServerHello bytes. The IP stays
// eligible for other domains that it supports.
func (u *upstreamTracker) markBadDomain(domain, ip string) {
	u.mu.Lock()
	if len(u.domainBad) > maxTrackedUpstreams*2 {
		u.domainBad = map[string]time.Time{}
	}
	u.domainBad[domain+"|"+ip] = time.Now()
	u.mu.Unlock()
}

func (u *upstreamTracker) isCoolingDownFor(domain, ip string) bool {
	u.mu.RLock()
	t, ok := u.failures[ip]
	dt, dok := u.domainBad[domain+"|"+ip]
	u.mu.RUnlock()
	if ok && time.Since(t) < upstreamCooldownTime {
		return true
	}
	if dok && time.Since(dt) < upstreamCooldownTime {
		return true
	}
	return false
}

func (u *upstreamTracker) orderCandidates(domain string, lists ...[]string) []string {
	seen := map[string]bool{}
	healthy := make([]string, 0, 8)
	cooling := make([]string, 0, 4)
	add := func(ip string) {
		p := net.ParseIP(strings.TrimSpace(ip))
		if p == nil || p.To4() == nil {
			return
		}
		s := p.To4().String()
		if seen[s] {
			return
		}
		seen[s] = true
		if u.isCoolingDownFor(domain, s) {
			cooling = append(cooling, s)
		} else {
			healthy = append(healthy, s)
		}
	}
	if lg := u.getLastGood(domain); lg != "" {
		add(lg)
	}
	for _, list := range lists {
		for _, ip := range list {
			add(ip)
		}
	}
	return append(healthy, cooling...)
}

func loadDomainSet(path string) map[string]bool {
	out := map[string]bool{}
	if strings.TrimSpace(path) == "" {
		return out
	}
	f, err := os.Open(path)
	if err != nil {
		return out
	}
	defer f.Close()
	s := bufio.NewScanner(f)
	for s.Scan() {
		line := strings.TrimSpace(s.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		d := strings.ToLower(strings.TrimSuffix(line, "."))
		if validHostname(d) {
			out[d] = true
		}
	}
	return out
}

func mergeRoutesFromFiles(files []string) (routeTable, error) {
	merged := make(routeTable)
	loadedAny := false
	for _, path := range files {
		path = strings.TrimSpace(path)
		if path == "" {
			continue
		}
		rt, err := loadRoutes(path)
		if err != nil {
			if os.IsNotExist(err) {
				continue
			}
			log.Printf("routes: skipping %s: %v", path, err)
			continue
		}
		loadedAny = true
		for d, g := range rt {
			merged[d] = g
		}
	}
	if !loadedAny || len(merged) == 0 {
		return nil, os.ErrNotExist
	}
	return merged, nil
}

type routerRuntime struct {
	mu            sync.RWMutex
	routeFiles    []string
	directFile    string
	resolverFiles []string
	routes        routeTable
	directOnly    map[string]bool
	resolvers     []resolverEntry
	lastCheck     time.Time
	fileMtimes    map[string]time.Time
}

func newRouterRuntime(routeFiles []string, directFile string, resolverFiles []string, staticResolvers []resolverEntry) (*routerRuntime, error) {
	rt, err := mergeRoutesFromFiles(routeFiles)
	if err != nil {
		return nil, err
	}
	res := staticResolvers
	if len(resolverFiles) > 0 {
		loaded := loadResolversFromFiles(resolverFiles)
		if len(loaded) > 0 {
			res = loaded
		}
	}
	rr := &routerRuntime{
		routeFiles:    routeFiles,
		directFile:    directFile,
		resolverFiles: resolverFiles,
		routes:        rt,
		directOnly:    loadDomainSet(directFile),
		resolvers:     res,
		lastCheck:     time.Now(),
		fileMtimes:    map[string]time.Time{},
	}
	rr.snapshotMtimes()
	return rr, nil
}

func (rr *routerRuntime) trackedFiles() []string {
	out := make([]string, 0, len(rr.routeFiles)+len(rr.resolverFiles)+1)
	out = append(out, rr.routeFiles...)
	if rr.directFile != "" {
		out = append(out, rr.directFile)
	}
	out = append(out, rr.resolverFiles...)
	return out
}

func (rr *routerRuntime) snapshotMtimes() {
	for _, f := range rr.trackedFiles() {
		if st, err := os.Stat(f); err == nil {
			rr.fileMtimes[f] = st.ModTime()
		}
	}
}

func (rr *routerRuntime) maybeReload() {
	rr.mu.RLock()
	due := time.Since(rr.lastCheck) >= 10*time.Second
	rr.mu.RUnlock()
	if !due {
		return
	}
	rr.mu.Lock()
	defer rr.mu.Unlock()
	if time.Since(rr.lastCheck) < 10*time.Second {
		return
	}
	rr.lastCheck = time.Now()
	changed := false
	for _, f := range rr.trackedFiles() {
		if st, err := os.Stat(f); err == nil {
			if prev, ok := rr.fileMtimes[f]; !ok || !st.ModTime().Equal(prev) {
				changed = true
				rr.fileMtimes[f] = st.ModTime()
			}
		}
	}
	if !changed {
		return
	}
	if rt, err := mergeRoutesFromFiles(rr.routeFiles); err == nil {
		rr.routes = rt
		log.Printf("routes reloaded: %d exact domains", len(rt))
	}
	if rr.directFile != "" {
		rr.directOnly = loadDomainSet(rr.directFile)
	}
	if len(rr.resolverFiles) > 0 {
		if res := loadResolversFromFiles(rr.resolverFiles); len(res) > 0 {
			rr.resolvers = res
			log.Printf("resolvers reloaded: %d endpoints", len(res))
		}
	}
}

func (rr *routerRuntime) lookup(sni string) (string, bool, []resolverEntry) {
	rr.maybeReload()
	rr.mu.RLock()
	defer rr.mu.RUnlock()
	d := strings.ToLower(strings.TrimSuffix(sni, "."))
	if rr.directOnly[d] {
		return "", true, rr.resolvers
	}
	return rr.routes[d], false, rr.resolvers
}

func (rr *routerRuntime) stats() (int, int, int) {
	rr.mu.RLock()
	defer rr.mu.RUnlock()
	return len(rr.routes), len(rr.directOnly), len(rr.resolvers)
}
