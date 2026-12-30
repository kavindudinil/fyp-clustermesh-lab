package snapshot

import (
	"encoding/json"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

type FilePayload struct {
	Service     string   `json:"service"`
	Port        int      `json:"port"`
	CapturedUTC string   `json:"captured_utc"`
	Endpoints   []string `json:"endpoints"`
}

type Selection struct {
	Endpoints  []string
	Frozen     bool
	Age        time.Duration
	SkipReason string // "" | "snapshot_cold_start" | "snapshot_expired" | "all_endpoints_quarantined"
}

type Store struct {
	mu            sync.Mutex
	filePath      string
	defaultPort   int
	ttl           time.Duration
	quarantineTTL time.Duration
	now           func() time.Time

	endpoints   []string
	capturedAt  time.Time
	hasSnapshot bool
	frozen      bool
	cursor      int
	quarantined map[string]time.Time
	lastHealthy map[string]time.Time
}

func NewStore(filePath string, defaultPort int, ttl time.Duration, quarantineTTL time.Duration) *Store {
	if defaultPort <= 0 {
		defaultPort = 8443
	}
	return &Store{
		filePath:      strings.TrimSpace(filePath),
		defaultPort:   defaultPort,
		ttl:           ttl,
		quarantineTTL: quarantineTTL,
		now:           func() time.Time { return time.Now().UTC() },
		quarantined:   make(map[string]time.Time),
		lastHealthy:   make(map[string]time.Time),
	}
}

func (s *Store) Refresh() error {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.filePath == "" {
		if s.hasSnapshot {
			s.frozen = true
		}
		return nil
	}

	raw, err := os.ReadFile(s.filePath)
	if err != nil {
		if s.hasSnapshot {
			s.frozen = true
		}
		return err
	}

	var payload FilePayload
	if err := json.Unmarshal(raw, &payload); err != nil {
		if s.hasSnapshot {
			s.frozen = true
		}
		return fmt.Errorf("parse snapshot %q: %w", s.filePath, err)
	}

	port := payload.Port
	if port <= 0 {
		port = s.defaultPort
	}

	clean := normalizeEndpoints(payload.Endpoints, port)
	if len(clean) == 0 {
		if s.hasSnapshot {
			s.frozen = true
		}
		return nil
	}

	capturedAt := s.now()
	if strings.TrimSpace(payload.CapturedUTC) != "" {
		if parsed, err := time.Parse(time.RFC3339Nano, payload.CapturedUTC); err == nil {
			capturedAt = parsed.UTC()
		}
	}

	s.endpoints = clean
	s.capturedAt = capturedAt
	s.hasSnapshot = true
	s.frozen = false
	if s.cursor >= len(s.endpoints) {
		s.cursor = 0
	}
	return nil
}

func normalizeEndpoints(raw []string, defaultPort int) []string {
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, ep := range raw {
		ep = strings.TrimSpace(ep)
		if ep == "" {
			continue
		}
		if _, _, err := net.SplitHostPort(ep); err != nil {
			ep = net.JoinHostPort(ep, strconv.Itoa(defaultPort))
		}
		if _, dup := seen[ep]; dup {
			continue
		}
		seen[ep] = struct{}{}
		out = append(out, ep)
	}
	return out
}

func (s *Store) AllEndpoints() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.hasSnapshot || len(s.endpoints) == 0 {
		return nil
	}
	out := make([]string, len(s.endpoints))
	copy(out, s.endpoints)
	return out
}

func (s *Store) SelectProbeTargets(maxCount int) []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.hasSnapshot || len(s.endpoints) == 0 {
		return nil
	}
	n := len(s.endpoints)
	if maxCount <= 0 || maxCount >= n {
		out := make([]string, n)
		copy(out, s.endpoints)
		return out
	}

	now := s.now()
	for addr, until := range s.quarantined {
		if !now.Before(until) {
			delete(s.quarantined, addr)
		}
	}

	chosen := make([]string, 0, maxCount)
	picked := make(map[string]struct{}, maxCount)

	// 1) Keep probing currently verified healthy endpoints so their status stays fresh.
	for _, addr := range s.endpoints {
		if len(chosen) >= maxCount {
			break
		}
		if until, blocked := s.quarantined[addr]; blocked && now.Before(until) {
			continue
		}
		if _, ok := s.lastHealthy[addr]; ok {
			chosen = append(chosen, addr)
			picked[addr] = struct{}{}
		}
	}
	// 2) Fill remaining slots from non-quarantined endpoints (replaces any newly dead pod).
	for _, addr := range s.endpoints {
		if len(chosen) >= maxCount {
			break
		}
		if _, ok := picked[addr]; ok {
			continue
		}
		if until, blocked := s.quarantined[addr]; blocked && now.Before(until) {
			continue
		}
		chosen = append(chosen, addr)
		picked[addr] = struct{}{}
	}
	// 3) If all endpoints are quarantined (e.g. full outage), still probe up to maxCount for recovery.
	for _, addr := range s.endpoints {
		if len(chosen) >= maxCount {
			break
		}
		if _, ok := picked[addr]; ok {
			continue
		}
		chosen = append(chosen, addr)
		picked[addr] = struct{}{}
	}
	return chosen
}
func (s *Store) Quarantine(addr string) {
	if addr == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.lastHealthy, addr)
	if s.quarantineTTL > 0 {
		s.quarantined[addr] = s.now().Add(s.quarantineTTL)
	}
}

func (s *Store) MarkHealthy(addr string) {
	if addr == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.quarantined, addr)
	s.lastHealthy[addr] = s.now()
}

func (s *Store) SelectCandidates(maxCount int) Selection {
	return s.selectCandidates(maxCount, false)
}

func (s *Store) SelectCandidatesPreferHealthy(maxCount int) Selection {
	return s.selectCandidates(maxCount, true)
}

func (s *Store) selectCandidates(maxCount int, preferHealthy bool) Selection {
	s.mu.Lock()
	defer s.mu.Unlock()

	if !s.hasSnapshot || len(s.endpoints) == 0 {
		return Selection{SkipReason: "snapshot_cold_start"}
	}

	now := s.now()
	age := now.Sub(s.capturedAt)
	if age < 0 {
		age = 0
	}
	if s.ttl > 0 && age > s.ttl {
		return Selection{
			Frozen:     s.frozen,
			Age:        age,
			SkipReason: "snapshot_expired",
		}
	}

	for addr, until := range s.quarantined {
		if !now.Before(until) {
			delete(s.quarantined, addr)
		}
	}

	n := len(s.endpoints)
	if maxCount <= 0 || maxCount > n {
		maxCount = n
	}

	start := s.cursor % n
	verified := make([]string, 0, n)
	unverified := make([]string, 0, n)

	for i := 0; i < n; i++ {
		addr := s.endpoints[(start+i)%n]
		if until, blocked := s.quarantined[addr]; blocked && now.Before(until) {
			continue
		}
		if preferHealthy {
			if _, ok := s.lastHealthy[addr]; ok {
				verified = append(verified, addr)
				continue
			}
		}
		unverified = append(unverified, addr)
	}

	chosen := make([]string, 0, maxCount)
	if preferHealthy {
		chosen = append(chosen, verified...)
	}
	chosen = append(chosen, unverified...)
	if len(chosen) > maxCount {
		chosen = chosen[:maxCount]
	}

	if len(chosen) == 0 {
		return Selection{
			Frozen:     s.frozen,
			Age:        age,
			SkipReason: "all_endpoints_quarantined",
		}
	}

	s.cursor = (start + 1) % n
	return Selection{
		Endpoints: chosen,
		Frozen:    s.frozen,
		Age:       age,
	}
}
