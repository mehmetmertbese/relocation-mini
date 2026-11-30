package proxy

import (
	"encoding/json"
	"net/http"
	"sort"
	"time"
)

func sortedKeys[V any](m map[uint32]V) []uint32 {
	k := make([]uint32, 0, len(m))
	for id := range m {
		k = append(k, id)
	}
	sort.Slice(k, func(a, b int) bool { return k[a] < k[b] })
	return k
}

type LegStatus struct {
	UPF     string   `json:"upf"`
	UPFSEID string   `json:"upf_seid"`
	State   LegState `json:"state"`
}

type SessionStatus struct {
	ProxySEID string         `json:"proxy_seid"`
	SMFSEID   string         `json:"smf_seid"`
	SMFAddr   string         `json:"smf_addr"`
	Created   time.Time      `json:"created"`
	Legs      []LegStatus    `json:"legs"`
	Rules     JournalSummary `json:"rules"`
}

type UPFStatus struct {
	Name       string     `json:"name"`
	Addr       string     `json:"addr"`
	Associated bool       `json:"associated"`
	Active     bool       `json:"active"`
	Since      *time.Time `json:"since,omitempty"`
}

func hex(v uint64) string {
	const digits = "0123456789abcdef"
	if v == 0 {
		return "0x0"
	}
	var b []byte
	for v > 0 {
		b = append([]byte{digits[v&0xf]}, b...)
		v >>= 4
	}
	return "0x" + string(b)
}

// Sessions returns the journal of every session, sorted by proxy SEID.
func (p *Proxy) Sessions() []SessionStatus {
	p.mu.Lock()
	defer p.mu.Unlock()
	var out []SessionStatus
	for _, s := range p.sessions {
		if len(s.legs) == 0 {
			continue // establishment still in flight
		}
		st := SessionStatus{
			ProxySEID: hex(s.proxySEID),
			SMFSEID:   hex(s.smfSEID),
			SMFAddr:   s.smfAddr.String(),
			Created:   s.created,
			Rules:     s.journal.Summary(),
		}
		for _, l := range s.legs {
			st.Legs = append(st.Legs, LegStatus{UPF: l.upf.name, UPFSEID: hex(l.upfSEID), State: l.state})
		}
		sort.Slice(st.Legs, func(a, b int) bool { return st.Legs[a].UPF < st.Legs[b].UPF })
		out = append(out, st)
	}
	sort.Slice(out, func(a, b int) bool { return out[a].ProxySEID < out[b].ProxySEID })
	return out
}

func (p *Proxy) UPFs() []UPFStatus {
	p.mu.Lock()
	defer p.mu.Unlock()
	var out []UPFStatus
	for _, n := range p.upfNames() {
		u := p.upfs[n]
		st := UPFStatus{Name: n, Addr: u.addr.String(), Associated: u.associated, Active: n == p.active}
		if u.associated {
			since := u.since
			st.Since = &since
		}
		out = append(out, st)
	}
	return out
}

// Handler serves GET /v1/sessions and GET /v1/upfs.
func (p *Proxy) Handler() http.Handler {
	mux := http.NewServeMux()
	writeJSON := func(w http.ResponseWriter, v any) {
		w.Header().Set("Content-Type", "application/json")
		enc := json.NewEncoder(w)
		enc.SetIndent("", "  ")
		_ = enc.Encode(v)
	}
	mux.HandleFunc("GET /v1/sessions", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, p.Sessions())
	})
	mux.HandleFunc("GET /v1/upfs", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, p.UPFs())
	})
	return mux
}
