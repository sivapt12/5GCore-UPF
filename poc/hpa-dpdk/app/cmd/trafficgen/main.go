// trafficgen plays two roles in the kind PoC:
//
//  1. The upstream steering layer (stand-in for BGP ECMP with resilient
//     hashing / Maglev): it watches the pmd-app EndpointSlice, steers each
//     NEW session to a ready backend by rendezvous (consistent) hashing, and
//     keeps every existing session pinned to the backend it started on, even
//     after that backend turns not-ready/terminating.
//  2. The load generator: N concurrent sessions, each sending R packets/s
//     for a random lifetime, then FIN. Every packet is acked by pmd-app, so
//     per-session loss = sent - acked is end-to-end zero-drop evidence.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"hash/fnv"
	"log"
	"math/rand"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/AMDEPYC/5GCore-UPF/poc/hpa-dpdk/app/internal/kube"
	"github.com/AMDEPYC/5GCore-UPF/poc/hpa-dpdk/app/internal/promtext"
	"github.com/AMDEPYC/5GCore-UPF/poc/hpa-dpdk/app/internal/proto"
)

type backend struct {
	ip, pod     string
	order       int
	ready       bool
	terminating bool
	gone        bool

	active   int64
	sessions uint64
	sent     uint64
	acked    uint64
	lost     uint64
	rejected uint64
}

type gen struct {
	svc     string
	port    int
	minLife time.Duration
	maxLife time.Duration

	target    atomic.Int64
	pps       atomic.Int64
	pin       atomic.Bool
	nextOrder int

	mu       sync.Mutex
	backends map[string]*backend

	nextID    atomic.Uint64
	active    atomic.Int64
	sent      atomic.Uint64
	acked     atomic.Uint64
	lost      atomic.Uint64
	completed atomic.Uint64
	rejectedS atomic.Uint64
	noBackend atomic.Uint64
}

func envStr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func envInt(k string, d int) int {
	if v, err := strconv.Atoi(os.Getenv(k)); err == nil {
		return v
	}
	return d
}

func envDur(k string, d time.Duration) time.Duration {
	if v, err := time.ParseDuration(os.Getenv(k)); err == nil {
		return v
	}
	return d
}

func main() {
	log.SetFlags(log.LstdFlags | log.Lmicroseconds | log.LUTC)
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "load":
			os.Exit(ctlLoad(os.Args[2:]))
		case "stats":
			os.Exit(ctlStats())
		}
	}
	g := &gen{
		svc:      envStr("SERVICE_NAME", "pmd-app"),
		port:     envInt("DATA_PORT", 2152),
		minLife:  envDur("SESSION_MIN", 20*time.Second),
		maxLife:  envDur("SESSION_MAX", 60*time.Second),
		backends: map[string]*backend{},
	}
	g.target.Store(int64(envInt("SESSIONS", 0)))
	g.pps.Store(int64(envInt("PPS_PER_SESSION", 30)))
	g.nextID.Store(uint64(time.Now().UnixNano()) & 0xffffffff << 20)

	kc, err := kube.InCluster()
	if err != nil {
		log.Fatalf("kube: %v", err)
	}
	go g.watchEndpoints(kc, kube.Namespace())
	go g.manager()
	go g.reporter()
	log.Printf("trafficgen: service=%s port=udp/%d sessions=%d pps_per_session=%d lifetime=%s..%s",
		g.svc, g.port, g.target.Load(), g.pps.Load(), g.minLife, g.maxLife)
	log.Fatal(http.ListenAndServe(envStr("CTL_ADDR", ":8081"), g.routes()))
}

func ctlLoad(args []string) int {
	fs := flag.NewFlagSet("load", flag.ExitOnError)
	sessions := fs.Int("sessions", -1, "target concurrent sessions")
	pps := fs.Int("pps", -1, "packets/s per new session")
	steer := fs.String("steer", "", "hash (consistent hashing) or pin (all new sessions to the oldest ready pod)")
	fs.Parse(args)
	q := url.Values{}
	if *sessions >= 0 {
		q.Set("sessions", strconv.Itoa(*sessions))
	}
	if *pps >= 0 {
		q.Set("pps", strconv.Itoa(*pps))
	}
	if *steer != "" {
		q.Set("steer", *steer)
	}
	resp, err := http.Post("http://127.0.0.1:8081/load?"+q.Encode(), "", nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer resp.Body.Close()
	var out map[string]any
	json.NewDecoder(resp.Body).Decode(&out)
	b, _ := json.Marshal(out)
	fmt.Println(string(b))
	return 0
}

func ctlStats() int {
	resp, err := http.Get("http://127.0.0.1:8081/stats")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer resp.Body.Close()
	var out any
	json.NewDecoder(resp.Body).Decode(&out)
	b, _ := json.MarshalIndent(out, "", "  ")
	fmt.Println(string(b))
	return 0
}

func (g *gen) watchEndpoints(kc *kube.Client, ns string) {
	path := fmt.Sprintf("/apis/discovery.k8s.io/v1/namespaces/%s/endpointslices?labelSelector=%s",
		ns, url.QueryEscape("kubernetes.io/service-name="+g.svc))
	for {
		var list kube.EndpointSliceList
		if err := kc.Get(path, &list); err != nil {
			log.Printf("endpointslices: %v", err)
			time.Sleep(time.Second)
			continue
		}
		seen := map[string]bool{}
		g.mu.Lock()
		for _, it := range list.Items {
			for _, ep := range it.Endpoints {
				if len(ep.Addresses) == 0 {
					continue
				}
				ip := ep.Addresses[0]
				seen[ip] = true
				pod := ip
				if ep.TargetRef != nil {
					pod = ep.TargetRef.Name
				}
				b := g.backends[ip]
				if b == nil || b.gone {
					g.nextOrder++
					b = &backend{ip: ip, pod: pod, order: g.nextOrder}
					g.backends[ip] = b
					log.Printf("STEER: backend discovered pod=%s ip=%s ready=%t", pod, ip, ep.IsReady())
				}
				ready, term := ep.IsReady(), ep.IsTerminating()
				if b.ready && !ready {
					log.Printf("STEER: backend pod=%s NOT READY (terminating=%t): no new sessions steered to it; %d in-flight sessions stay pinned", pod, term, b.active)
				} else if !b.ready && ready {
					log.Printf("STEER: backend pod=%s READY: now receives new sessions", pod)
				}
				b.ready, b.terminating = ready, term
			}
		}
		for ip, b := range g.backends {
			if !seen[ip] && !b.gone {
				b.gone, b.ready = true, false
				log.Printf("STEER: backend pod=%s REMOVED from EndpointSlice. lifetime totals: sessions=%d sent=%d acked=%d lost=%d rejected_sessions=%d active_now=%d",
					b.pod, b.sessions, b.sent, b.acked, b.lost, b.rejected, b.active)
			}
		}
		g.mu.Unlock()
		time.Sleep(time.Second)
	}
}

// pick returns the ready backend with the highest rendezvous hash for sid.
// Adding/removing a backend only remaps the sessions that hash to it, and
// since sessions are pinned once started, only NEW sessions ever move.
// In pin mode every new session goes to the oldest ready backend, which
// creates a hot spot (one busy pod, the others idle).
func (g *gen) pick(sid uint64) *backend {
	g.mu.Lock()
	defer g.mu.Unlock()
	var best *backend
	var bestScore uint64
	for _, b := range g.backends {
		if !b.ready || b.gone {
			continue
		}
		if g.pin.Load() {
			if best == nil || b.order < best.order {
				best = b
			}
			continue
		}
		h := fnv.New64a()
		fmt.Fprintf(h, "%d|%s", sid, b.ip)
		if s := h.Sum64(); best == nil || s > bestScore {
			best, bestScore = b, s
		}
	}
	if best != nil {
		best.active++
		best.sessions++
	}
	return best
}

func (g *gen) manager() {
	for range time.Tick(50 * time.Millisecond) {
		for g.active.Load() < g.target.Load() {
			sid := g.nextID.Add(1)
			b := g.pick(sid)
			if b == nil {
				g.noBackend.Add(1)
				break
			}
			life := g.minLife + time.Duration(rand.Int63n(int64(g.maxLife-g.minLife)+1))
			g.active.Add(1)
			go g.session(sid, b, life, int(g.pps.Load()))
		}
	}
}

func (g *gen) session(sid uint64, b *backend, life time.Duration, pps int) {
	defer g.active.Add(-1)
	var sent, acked uint64
	var rejected, finAcked atomic.Bool
	var ackedA atomic.Uint64
	conn, err := net.ListenUDP("udp4", nil)
	if err != nil {
		log.Printf("session %d: %v", sid, err)
		g.finish(b, 0, 0, false)
		return
	}
	defer conn.Close()
	dst := &net.UDPAddr{IP: net.ParseIP(b.ip), Port: g.port}
	go func() {
		buf := make([]byte, 64)
		var p proto.Packet
		for {
			n, err := conn.Read(buf)
			if err != nil {
				return
			}
			if p.Unmarshal(buf[:n]) != nil || p.Session != sid {
				continue
			}
			switch {
			case p.Type&proto.FlagReject != 0:
				rejected.Store(true)
			case p.Type == proto.TypeData|proto.FlagAck:
				ackedA.Add(1)
				g.acked.Add(1)
			case p.Type == proto.TypeFin|proto.FlagAck:
				finAcked.Store(true)
			}
		}
	}()

	out := make([]byte, proto.Size)
	tick := time.NewTicker(time.Second / time.Duration(pps))
	defer tick.Stop()
	deadline := time.Now().Add(life)
	var seq uint64
	for now := range tick.C {
		if now.After(deadline) || rejected.Load() {
			break
		}
		p := proto.Packet{Type: proto.TypeData, Session: sid, Seq: seq, SentNs: now.UnixNano()}
		if _, err := conn.WriteToUDP(p.Marshal(out), dst); err == nil {
			sent++
			seq++
			g.sent.Add(1)
		}
	}
	// Let in-flight acks land, then close the session explicitly.
	time.Sleep(500 * time.Millisecond)
	fin := proto.Packet{Type: proto.TypeFin, Session: sid, Seq: seq}
	for i := 0; i < 10 && !finAcked.Load() && !rejected.Load(); i++ {
		conn.WriteToUDP(fin.Marshal(out), dst)
		for j := 0; j < 30 && !finAcked.Load(); j++ {
			time.Sleep(10 * time.Millisecond)
		}
	}
	acked = ackedA.Load()
	if rejected.Load() {
		log.Printf("SESSION %d on pod=%s REJECTED by draining backend", sid, b.pod)
	} else if acked < sent {
		log.Printf("SESSION %d on pod=%s LOSS: sent=%d acked=%d lost=%d fin_acked=%t", sid, b.pod, sent, acked, sent-acked, finAcked.Load())
	}
	g.finish(b, sent, acked, rejected.Load())
}

func (g *gen) finish(b *backend, sent, acked uint64, rejected bool) {
	lost := uint64(0)
	if acked < sent {
		lost = sent - acked
	}
	g.lost.Add(lost)
	g.completed.Add(1)
	if rejected {
		g.rejectedS.Add(1)
	}
	g.mu.Lock()
	b.active--
	b.sent += sent
	b.acked += acked
	b.lost += lost
	if rejected {
		b.rejected++
	}
	g.mu.Unlock()
}

func (g *gen) backendSummary() string {
	g.mu.Lock()
	defer g.mu.Unlock()
	var parts []string
	for _, b := range g.backends {
		if b.gone && b.active == 0 {
			continue
		}
		state := "ready"
		switch {
		case b.gone:
			state = "GONE"
		case b.terminating:
			state = "DRAINING"
		case !b.ready:
			state = "not-ready"
		}
		parts = append(parts, fmt.Sprintf("%s(%s,active=%d,lost=%d)", shortPod(b.pod), state, b.active, b.lost))
	}
	sort.Strings(parts)
	return strings.Join(parts, " ")
}

func shortPod(p string) string {
	if i := strings.LastIndex(p, "-"); i > 0 {
		return p[i+1:]
	}
	return p
}

func (g *gen) reporter() {
	var lastSent, lastAcked uint64
	const every = 5 * time.Second
	for range time.Tick(every) {
		s, a := g.sent.Load(), g.acked.Load()
		log.Printf("LOAD: target=%d active=%d tx_pps=%d ack_pps=%d completed=%d lost_pkts=%d rejected_sessions=%d | backends: %s",
			g.target.Load(), g.active.Load(), (s-lastSent)/uint64(every.Seconds()), (a-lastAcked)/uint64(every.Seconds()),
			g.completed.Load(), g.lost.Load(), g.rejectedS.Load(), g.backendSummary())
		lastSent, lastAcked = s, a
	}
}

func (g *gen) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/load", func(w http.ResponseWriter, r *http.Request) {
		if v, err := strconv.Atoi(r.URL.Query().Get("sessions")); err == nil {
			g.target.Store(int64(v))
		}
		if v, err := strconv.Atoi(r.URL.Query().Get("pps")); err == nil && v > 0 {
			g.pps.Store(int64(v))
		}
		switch r.URL.Query().Get("steer") {
		case "pin":
			g.pin.Store(true)
		case "hash":
			g.pin.Store(false)
		}
		steer := map[bool]string{true: "pin", false: "hash"}[g.pin.Load()]
		log.Printf("LOAD: profile changed -> target_sessions=%d pps_per_session=%d steer=%s (existing sessions run to completion)", g.target.Load(), g.pps.Load(), steer)
		json.NewEncoder(w).Encode(map[string]any{"sessions": g.target.Load(), "pps": g.pps.Load(), "steer": steer})
	})
	mux.HandleFunc("/stats", func(w http.ResponseWriter, r *http.Request) {
		g.mu.Lock()
		bs := []map[string]any{}
		for _, b := range g.backends {
			bs = append(bs, map[string]any{"pod": b.pod, "ip": b.ip, "ready": b.ready, "terminating": b.terminating, "gone": b.gone,
				"active": b.active, "sessions": b.sessions, "sent": b.sent, "acked": b.acked, "lost": b.lost, "rejected_sessions": b.rejected})
		}
		g.mu.Unlock()
		sort.Slice(bs, func(i, j int) bool { return bs[i]["pod"].(string) < bs[j]["pod"].(string) })
		json.NewEncoder(w).Encode(map[string]any{
			"target": g.target.Load(), "active": g.active.Load(), "sent": g.sent.Load(), "acked": g.acked.Load(),
			"lost": g.lost.Load(), "completed": g.completed.Load(), "rejected_sessions": g.rejectedS.Load(), "backends": bs,
		})
	})
	mux.HandleFunc("/metrics", func(w http.ResponseWriter, r *http.Request) {
		p := promtext.New(w)
		p.Counter("tg_sent_packets_total", "Packets sent.", nil, float64(g.sent.Load()))
		p.Counter("tg_acked_packets_total", "Packets acked by pmd-app.", nil, float64(g.acked.Load()))
		p.Counter("tg_lost_packets_total", "Packets sent but never acked (completed sessions).", nil, float64(g.lost.Load()))
		p.Counter("tg_sessions_completed_total", "Sessions completed.", nil, float64(g.completed.Load()))
		p.Counter("tg_sessions_rejected_total", "Sessions rejected by a draining backend.", nil, float64(g.rejectedS.Load()))
		p.Gauge("tg_active_sessions", "Sessions in flight.", nil, float64(g.active.Load()))
		p.Gauge("tg_target_sessions", "Target concurrent sessions.", nil, float64(g.target.Load()))
		g.mu.Lock()
		for _, b := range g.backends {
			l := map[string]string{"backend_pod": b.pod}
			p.Gauge("tg_backend_active_sessions", "In-flight sessions pinned to backend.", l, float64(b.active))
			p.Counter("tg_backend_lost_packets_total", "Packets lost per backend.", l, float64(b.lost))
		}
		g.mu.Unlock()
	})
	return mux
}
