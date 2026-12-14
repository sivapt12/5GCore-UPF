// pmd-app is a DPDK-like poll-mode "UPF" used by the kind PoC.
//
// It reproduces the lifecycle properties that matter for autoscaling a DPDK
// data plane, without needing SR-IOV hardware:
//   - phased start-up (EAL init -> VF bind -> mempool populate -> workers),
//     with /readyz failing until every phase is done;
//   - worker threads pinned to OS threads that busy-poll non-blocking UDP
//     sockets (SO_REUSEPORT ~= RSS queues), so CPU is ~100% even at 0 PPS
//     (RX_MODE=interrupt blocks in recv instead, like VPP adaptive/interrupt
//     rx-mode, so cgroup CPU follows load);
//   - per worker thread (vCPU) accounting of thread CPU time and of the CPU
//     time spent on packet work, from which Prometheus derives the per-vCPU
//     C0 / useful utilisation that drives the HPA;
//   - a session table (one session ~= one PDU session / GTP-U tunnel);
//   - a control API with a drain mode that stops admitting new sessions
//     while existing ones are served until they finish;
//   - Prometheus metrics (PPS, sessions, queue depth, empty polls).
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"github.com/AMDEPYC/5GCore-UPF/poc/hpa-dpdk/app/internal/kube"
	"github.com/AMDEPYC/5GCore-UPF/poc/hpa-dpdk/app/internal/promtext"
	"github.com/AMDEPYC/5GCore-UPF/poc/hpa-dpdk/app/internal/proto"
)

type config struct {
	dataPort       int
	mgmtAddr       string
	workers        int
	ealDelay       time.Duration
	vfBindDelay    time.Duration
	mempoolMB      int
	idleTimeout    time.Duration
	drainTimeout   time.Duration
	deletionCost   bool
	podName, podNS string
	statsLogEvery  time.Duration
	drainLogEvery  time.Duration
	workPerPacket  time.Duration
	polling        bool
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

func loadConfig() config {
	return config{
		dataPort:      envInt("DATA_PORT", 2152),
		mgmtAddr:      envStr("MGMT_ADDR", ":8080"),
		workers:       envInt("WORKERS", 1),
		ealDelay:      envDur("EAL_INIT_DELAY", 3*time.Second),
		vfBindDelay:   envDur("VF_BIND_DELAY", 1*time.Second),
		mempoolMB:     envInt("MEMPOOL_MB", 64),
		idleTimeout:   envDur("SESSION_IDLE_TIMEOUT", 10*time.Second),
		drainTimeout:  envDur("DRAIN_TIMEOUT", 100*time.Second),
		deletionCost:  envStr("POD_DELETION_COST_SYNC", "true") == "true",
		podName:       os.Getenv("POD_NAME"),
		podNS:         kube.Namespace(),
		statsLogEvery: envDur("STATS_LOG_EVERY", 10*time.Second),
		drainLogEvery: envDur("DRAIN_LOG_EVERY", 2*time.Second),
		workPerPacket: envDur("WORK_PER_PACKET", 0),
		polling:       envStr("RX_MODE", "polling") != "interrupt",
	}
}

type worker struct {
	id         int
	fd         int
	rxPackets  atomic.Uint64
	txPackets  atomic.Uint64
	emptyPolls atomic.Uint64
	busyPolls  atomic.Uint64
	seqGaps    atomic.Uint64
	rejected   atomic.Uint64
	busyNs     atomic.Int64
	tid        atomic.Int32
	_          [64]byte
}

// threadCPUNs returns the calling OS thread's CPU time
// (CLOCK_THREAD_CPUTIME_ID); workers are locked to their thread.
func threadCPUNs() int64 {
	var ts syscall.Timespec
	syscall.Syscall(syscall.SYS_CLOCK_GETTIME, 3, uintptr(unsafe.Pointer(&ts)), 0)
	return ts.Nano()
}

// cpuNs is the worker thread's total on-CPU time from schedstat, readable
// from any thread.
func (w *worker) cpuNs() int64 {
	b, err := os.ReadFile(fmt.Sprintf("/proc/self/task/%d/schedstat", w.tid.Load()))
	if err != nil {
		return 0
	}
	f := strings.Fields(string(b))
	if len(f) == 0 {
		return 0
	}
	v, _ := strconv.ParseInt(f[0], 10, 64)
	return v
}

type session struct {
	lastSeen int64
	rx       uint64
	nextSeq  uint64
}

type shard struct {
	mu sync.Mutex
	m  map[uint64]*session
}

const nShards = 64

type app struct {
	cfg     config
	workers []*worker
	pool    []byte
	shards  [nShards]shard

	phases     sync.Map // phase name -> time.Time completed
	ready      atomic.Bool
	draining   atomic.Bool
	drainSince atomic.Int64
	stop       atomic.Bool
	workersWG  sync.WaitGroup

	active       atomic.Int64
	created      atomic.Uint64
	closedFin    atomic.Uint64
	closedIdle   atomic.Uint64
	closedForced atomic.Uint64

	rxPPS     atomic.Uint64
	drainedCh chan struct{}
	drainOnce sync.Once
	doneOnce  sync.Once
}

var phaseOrder = []string{"eal_init", "vf_bind", "mempool", "workers"}

func main() {
	log.SetFlags(log.LstdFlags | log.Lmicroseconds | log.LUTC)
	if len(os.Args) > 1 && os.Args[1] == "drain" {
		os.Exit(drainClient(os.Args[2:]))
	}
	a := &app{cfg: loadConfig(), drainedCh: make(chan struct{})}
	for i := range a.shards {
		a.shards[i].m = map[uint64]*session{}
	}
	a.run()
}

// drainClient is what the preStop hook executes: it calls the control API
// (POST /drain) and blocks until in-flight sessions are gone or it times out.
func drainClient(args []string) int {
	fs := flag.NewFlagSet("drain", flag.ExitOnError)
	addr := fs.String("addr", "http://127.0.0.1:8080", "control API base URL")
	wait := fs.Bool("wait", true, "block until drained")
	timeout := fs.Duration("timeout", 100*time.Second, "max time to wait for sessions to finish")
	fs.Parse(args)
	url := fmt.Sprintf("%s/drain?wait=%t&timeout=%s", *addr, *wait, *timeout)
	c := &http.Client{Timeout: *timeout + 10*time.Second}
	resp, err := c.Post(url, "application/json", nil)
	if err != nil {
		log.Printf("preStop: drain request failed: %v", err)
		return 1
	}
	defer resp.Body.Close()
	var body map[string]any
	json.NewDecoder(resp.Body).Decode(&body)
	log.Printf("preStop: drain finished status=%d body=%v", resp.StatusCode, body)
	if resp.StatusCode != http.StatusOK {
		return 1
	}
	return 0
}

func (a *app) markPhase(name, msg string, args ...any) {
	a.phases.Store(name, time.Now())
	log.Printf("INIT %-8s done: "+msg, append([]any{name}, args...)...)
}

func (a *app) run() {
	cfg := a.cfg
	log.Printf("pmd-app starting pod=%s workers=%d rx_mode=%s work_per_packet=%s data_port=udp/%d mgmt=%s",
		cfg.podName, cfg.workers, map[bool]string{true: "polling", false: "interrupt"}[cfg.polling], cfg.workPerPacket, cfg.dataPort, cfg.mgmtAddr)

	srv := &http.Server{Addr: cfg.mgmtAddr, Handler: a.routes()}
	go func() {
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatalf("mgmt server: %v", err)
		}
	}()

	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)

	// Phase 1: EAL init (simulated latency of hugepage mapping, lcore setup).
	log.Printf("INIT eal_init  : EAL init, main lcore + %d worker lcores (readiness=503 until all phases complete)", cfg.workers)
	time.Sleep(cfg.ealDelay)
	a.markPhase("eal_init", "lcores=%d", cfg.workers+1)

	// Phase 2: "VF bind" = open one RX queue (socket) per worker.
	for i := 0; i < cfg.workers; i++ {
		fd, err := openQueue(cfg.dataPort, cfg.polling)
		if err != nil {
			log.Fatalf("vf_bind: queue %d: %v", i, err)
		}
		a.workers = append(a.workers, &worker{id: i, fd: fd})
	}
	time.Sleep(cfg.vfBindDelay)
	a.markPhase("vf_bind", "port udp/%d bound with %d RX queues (SO_REUSEPORT ~ RSS)", cfg.dataPort, cfg.workers)

	// Phase 3: mempool populate; touch every page like rte_mempool_populate.
	a.pool = make([]byte, cfg.mempoolMB<<20)
	for i := 0; i < len(a.pool); i += 4096 {
		a.pool[i] = 1
	}
	a.markPhase("mempool", "%d MiB populated (%d x 2KiB mbufs)", cfg.mempoolMB, len(a.pool)/2048)

	// Phase 4: launch poll-mode workers.
	var started sync.WaitGroup
	for _, w := range a.workers {
		started.Add(1)
		a.workersWG.Add(1)
		go a.poll(w, &started)
	}
	started.Wait()
	a.markPhase("workers", "%d poll-mode workers spinning", cfg.workers)
	a.ready.Store(true)
	log.Printf("READY: all init phases complete; /readyz now 200")

	go a.sweeper()
	go a.ppsMeter()
	go a.statsLogger()
	if cfg.deletionCost && cfg.podName != "" {
		go a.deletionCostSync()
	}

	sig := <-sigs
	log.Printf("SIGNAL %v received (active_sessions=%d draining=%t)", sig, a.active.Load(), a.draining.Load())
	a.startDrain("sigterm")
	select {
	case <-a.drainedCh:
	case <-time.After(a.remainingDrain()):
		n := a.active.Load()
		a.closedForced.Add(uint64(n))
		log.Printf("DRAIN: timeout, %d sessions still active and will be dropped", n)
	}
	a.stop.Store(true)
	a.workersWG.Wait()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	srv.Shutdown(ctx)
	rx, tx, _, _, gaps, rej := a.totals()
	log.Printf("EXIT: active_sessions=%d sessions_created=%d closed_fin=%d closed_idle=%d closed_forced=%d rx=%d tx=%d seq_gaps=%d rejected_new=%d",
		a.active.Load(), a.created.Load(), a.closedFin.Load(), a.closedIdle.Load(), a.closedForced.Load(), rx, tx, gaps, rej)
}

func (a *app) remainingDrain() time.Duration {
	since := time.Unix(0, a.drainSince.Load())
	d := a.cfg.drainTimeout - time.Since(since)
	if d < 0 {
		return 0
	}
	return d
}

func openQueue(port int, polling bool) (int, error) {
	typ := syscall.SOCK_DGRAM | syscall.SOCK_CLOEXEC
	if polling {
		typ |= syscall.SOCK_NONBLOCK
	}
	fd, err := syscall.Socket(syscall.AF_INET, typ, 0)
	if err != nil {
		return -1, err
	}
	if !polling {
		tv := syscall.Timeval{Usec: 200000}
		syscall.SetsockoptTimeval(fd, syscall.SOL_SOCKET, syscall.SO_RCVTIMEO, &tv)
	}
	const soReusePort = 0xf
	if err := syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, soReusePort, 1); err != nil {
		return -1, err
	}
	syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_RCVBUF, 4<<20)
	if err := syscall.Bind(fd, &syscall.SockaddrInet4{Port: port}); err != nil {
		return -1, err
	}
	return fd, nil
}

// poll is the PMD loop. In polling mode it never blocks or sleeps; in
// interrupt mode recv blocks (200ms timeout) until a packet arrives.
// Thread-CPU time spent handling a packet, including WORK_PER_PACKET (the
// modelled GTP-U/PDR processing cost), is accounted as busy time.
func (a *app) poll(w *worker, started *sync.WaitGroup) {
	defer a.workersWG.Done()
	runtime.LockOSThread()
	w.tid.Store(int32(syscall.Gettid()))
	buf := a.pool[w.id*2048 : w.id*2048+2048]
	out := make([]byte, proto.Size)
	flags := 0
	if a.cfg.polling {
		flags = syscall.MSG_DONTWAIT
	}
	work := a.cfg.workPerPacket.Nanoseconds()
	started.Done()
	var p proto.Packet
	for !a.stop.Load() {
		n, from, err := syscall.Recvfrom(w.fd, buf, flags)
		if err != nil {
			if a.cfg.polling {
				w.emptyPolls.Add(1)
			}
			continue
		}
		t0 := threadCPUNs()
		w.busyPolls.Add(1)
		if p.Unmarshal(buf[:n]) != nil {
			continue
		}
		w.rxPackets.Add(1)
		for work > 0 && threadCPUNs()-t0 < work {
		}
		reply := a.handle(w, &p)
		if syscall.Sendto(w.fd, reply.Marshal(out), 0, from) == nil {
			w.txPackets.Add(1)
		}
		w.busyNs.Add(threadCPUNs() - t0)
	}
}

func (a *app) handle(w *worker, p *proto.Packet) proto.Packet {
	sh := &a.shards[p.Session%nShards]
	reply := proto.Packet{Session: p.Session, Seq: p.Seq, SentNs: p.SentNs}
	sh.mu.Lock()
	defer sh.mu.Unlock()
	s := sh.m[p.Session]
	switch p.Type {
	case proto.TypeData:
		if s == nil {
			if a.draining.Load() {
				w.rejected.Add(1)
				reply.Type = proto.TypeData | proto.FlagReject
				return reply
			}
			s = &session{nextSeq: p.Seq}
			sh.m[p.Session] = s
			a.active.Add(1)
			a.created.Add(1)
		}
		if p.Seq > s.nextSeq {
			w.seqGaps.Add(p.Seq - s.nextSeq)
		}
		if p.Seq >= s.nextSeq {
			s.nextSeq = p.Seq + 1
		}
		s.rx++
		s.lastSeen = time.Now().UnixNano()
		reply.Type = proto.TypeData | proto.FlagAck
	case proto.TypeFin:
		if s != nil {
			delete(sh.m, p.Session)
			a.closedFin.Add(1)
			a.sessionGone()
		}
		reply.Type = proto.TypeFin | proto.FlagAck
	}
	return reply
}

func (a *app) sessionGone() {
	if a.active.Add(-1) == 0 && a.draining.Load() {
		a.finishDrain()
	}
}

func (a *app) sweeper() {
	for range time.Tick(time.Second) {
		cutoff := time.Now().Add(-a.cfg.idleTimeout).UnixNano()
		for i := range a.shards {
			sh := &a.shards[i]
			sh.mu.Lock()
			for id, s := range sh.m {
				if s.lastSeen < cutoff {
					delete(sh.m, id)
					a.closedIdle.Add(1)
					a.sessionGone()
				}
			}
			sh.mu.Unlock()
		}
	}
}

func (a *app) totals() (rx, tx, empty, busy, gaps, rej uint64) {
	for _, w := range a.workers {
		rx += w.rxPackets.Load()
		tx += w.txPackets.Load()
		empty += w.emptyPolls.Load()
		busy += w.busyPolls.Load()
		gaps += w.seqGaps.Load()
		rej += w.rejected.Load()
	}
	return
}

func (a *app) ppsMeter() {
	var last uint64
	for range time.Tick(time.Second) {
		rx, _, _, _, _, _ := a.totals()
		a.rxPPS.Store(rx - last)
		last = rx
	}
}

// vcpuC0 mirrors the Prometheus recording rule: polling mode uses the
// useful-work share of the worker's CPU time (the core itself never leaves
// C0), interrupt mode uses on-CPU time over wall time.
func vcpuC0(polling bool, busyNs, cpuNs, wallNs int64) float64 {
	switch {
	case polling && cpuNs > 0:
		return 100 * float64(busyNs) / float64(cpuNs)
	case !polling && wallNs > 0:
		return 100 * float64(cpuNs) / float64(wallNs)
	}
	return 0
}

func (a *app) statsLogger() {
	var lastEmpty uint64
	lastBusy := make([]int64, len(a.workers))
	lastCPU := make([]int64, len(a.workers))
	lastT := time.Now()
	for range time.Tick(a.cfg.statsLogEvery) {
		_, _, empty, _, _, _ := a.totals()
		eps := float64(empty-lastEmpty) / a.cfg.statsLogEvery.Seconds()
		lastEmpty = empty
		now := time.Now()
		wall := now.Sub(lastT).Nanoseconds()
		lastT = now
		var c0 []string
		for i, w := range a.workers {
			busy, cpu := w.busyNs.Load(), w.cpuNs()
			c0 = append(c0, fmt.Sprintf("%.2f%%", vcpuC0(a.cfg.polling, busy-lastBusy[i], cpu-lastCPU[i], wall)))
			lastBusy[i], lastCPU[i] = busy, cpu
		}
		if a.draining.Load() {
			continue
		}
		log.Printf("stats: ready=%t active_sessions=%d rx_pps=%d empty_polls_per_s=%.0f vcpu_c0=[%s]",
			a.ready.Load(), a.active.Load(), a.rxPPS.Load(), eps, strings.Join(c0, " "))
	}
}

func (a *app) startDrain(reason string) {
	a.drainOnce.Do(func() {
		a.drainSince.Store(time.Now().UnixNano())
		a.draining.Store(true)
		n := a.active.Load()
		log.Printf("DRAIN: entering drain mode (reason=%s): /readyz -> 503, upstream stops steering NEW sessions; %d in-flight sessions continue to be served", reason, n)
		if n == 0 {
			a.finishDrain()
			return
		}
		go func() {
			t := time.NewTicker(a.cfg.drainLogEvery)
			defer t.Stop()
			for {
				select {
				case <-a.drainedCh:
					return
				case <-t.C:
					log.Printf("DRAIN: waiting for in-flight sessions: active_sessions=%d rx_pps=%d", a.active.Load(), a.rxPPS.Load())
				}
			}
		}()
	})
}

func (a *app) finishDrain() {
	a.doneOnce.Do(func() {
		since := time.Unix(0, a.drainSince.Load())
		log.Printf("DRAIN: complete after %s: all in-flight sessions finished (active_sessions=0); safe to release VF", time.Since(since).Round(100*time.Millisecond))
		close(a.drainedCh)
	})
}

func (a *app) deletionCostSync() {
	kc, err := kube.InCluster()
	if err != nil {
		log.Printf("pod-deletion-cost sync disabled: %v", err)
		return
	}
	path := fmt.Sprintf("/api/v1/namespaces/%s/pods/%s", a.cfg.podNS, a.cfg.podName)
	last := int64(-1)
	warned := false
	for range time.Tick(5 * time.Second) {
		n := a.active.Load()
		if n == last || a.draining.Load() {
			continue
		}
		patch := map[string]any{"metadata": map[string]any{"annotations": map[string]string{
			"controller.kubernetes.io/pod-deletion-cost": strconv.FormatInt(n, 10),
		}}}
		if err := kc.MergePatch(path, patch); err != nil {
			if !warned {
				log.Printf("pod-deletion-cost sync failed (continuing): %v", err)
				warned = true
			}
			continue
		}
		last = n
	}
}

type queueStat struct{ rxQueueBytes, drops uint64 }

// udpQueueStats reads per-socket RX queue occupancy and overflow drops from
// /proc/net/udp: the analogue of DPDK RX ring depth and imissed/rx-miss.
func udpQueueStats(port int) []queueStat {
	f, err := os.Open("/proc/net/udp")
	if err != nil {
		return nil
	}
	defer f.Close()
	want := fmt.Sprintf(":%04X", port)
	var out []queueStat
	sc := bufio.NewScanner(f)
	sc.Scan()
	for sc.Scan() {
		fl := strings.Fields(sc.Text())
		if len(fl) < 13 || !strings.HasSuffix(fl[1], want) {
			continue
		}
		q := strings.SplitN(fl[4], ":", 2)
		if len(q) != 2 {
			continue
		}
		rxq, _ := strconv.ParseUint(q[1], 16, 64)
		drops, _ := strconv.ParseUint(fl[len(fl)-1], 10, 64)
		out = append(out, queueStat{rxq, drops})
	}
	return out
}

func (a *app) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("/readyz", func(w http.ResponseWriter, r *http.Request) {
		switch {
		case a.draining.Load():
			http.Error(w, "draining", http.StatusServiceUnavailable)
		case !a.ready.Load():
			var pending []string
			for _, p := range phaseOrder {
				if _, ok := a.phases.Load(p); !ok {
					pending = append(pending, p)
				}
			}
			http.Error(w, "initializing: pending="+strings.Join(pending, ","), http.StatusServiceUnavailable)
		default:
			w.Write([]byte("ready\n"))
		}
	})
	mux.HandleFunc("/status", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, a.status())
	})
	mux.HandleFunc("/drain", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		a.startDrain("control-api")
		if r.URL.Query().Get("wait") != "true" {
			writeJSON(w, http.StatusAccepted, a.status())
			return
		}
		timeout, err := time.ParseDuration(r.URL.Query().Get("timeout"))
		if err != nil {
			timeout = a.cfg.drainTimeout
		}
		select {
		case <-a.drainedCh:
			writeJSON(w, http.StatusOK, a.status())
		case <-time.After(timeout):
			writeJSON(w, http.StatusGatewayTimeout, a.status())
		case <-r.Context().Done():
		}
	})
	mux.HandleFunc("/metrics", a.metrics)
	return mux
}

func (a *app) status() map[string]any {
	rx, tx, empty, _, gaps, rej := a.totals()
	return map[string]any{
		"pod": a.cfg.podName, "ready": a.ready.Load(), "draining": a.draining.Load(),
		"active_sessions": a.active.Load(), "sessions_created": a.created.Load(),
		"closed_fin": a.closedFin.Load(), "closed_idle": a.closedIdle.Load(), "closed_forced": a.closedForced.Load(),
		"rx_packets": rx, "tx_packets": tx, "empty_polls": empty, "seq_gaps": gaps, "rejected_new": rej,
		"rx_pps": a.rxPPS.Load(),
	}
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func b2f(b bool) float64 {
	if b {
		return 1
	}
	return 0
}

func (a *app) metrics(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/plain; version=0.0.4")
	p := promtext.New(w)
	p.Gauge("pmd_ready", "1 when EAL, VF bind, mempool and workers are up and not draining.", nil, b2f(a.ready.Load() && !a.draining.Load()))
	p.Gauge("pmd_draining", "1 while in drain mode.", nil, b2f(a.draining.Load()))
	p.Gauge("pmd_rx_mode_polling", "1 = busy-poll workers (cgroup CPU pinned at 100%), 0 = interrupt mode.", nil, b2f(a.cfg.polling))
	for _, ph := range phaseOrder {
		_, ok := a.phases.Load(ph)
		p.Gauge("pmd_init_phase_complete", "Init phase completion.", map[string]string{"phase": ph}, b2f(ok))
	}
	for _, wk := range a.workers {
		l := map[string]string{"queue": strconv.Itoa(wk.id)}
		p.Counter("pmd_rx_packets_total", "Packets received by poll-mode workers.", l, float64(wk.rxPackets.Load()))
		p.Counter("pmd_tx_packets_total", "Packets transmitted by poll-mode workers.", l, float64(wk.txPackets.Load()))
		p.Counter("pmd_empty_polls_total", "Polls that returned no packet (CPU burned while idle).", l, float64(wk.emptyPolls.Load()))
		p.Counter("pmd_busy_polls_total", "Polls that returned a packet.", l, float64(wk.busyPolls.Load()))
		p.Counter("pmd_rx_seq_gaps_total", "Sequence gaps observed on ingress (packets lost before the app).", l, float64(wk.seqGaps.Load()))
		p.Counter("pmd_rejected_new_session_packets_total", "Packets for new sessions refused while draining.", l, float64(wk.rejected.Load()))
		p.Counter("pmd_worker_cpu_seconds_total", "On-CPU time of the worker thread (one vCPU).", l, float64(wk.cpuNs())/1e9)
		p.Counter("pmd_worker_busy_seconds_total", "Worker thread CPU time spent on packet work (useful CPU).", l, float64(wk.busyNs.Load())/1e9)
	}
	for i, q := range udpQueueStats(a.cfg.dataPort) {
		l := map[string]string{"queue": strconv.Itoa(i)}
		p.Gauge("pmd_rx_queue_bytes", "Bytes waiting in the RX queue (ring depth analogue).", l, float64(q.rxQueueBytes))
		p.Counter("pmd_rx_queue_drops_total", "RX queue overflow drops (imissed analogue).", l, float64(q.drops))
	}
	p.Gauge("pmd_active_sessions", "Sessions currently installed.", nil, float64(a.active.Load()))
	p.Counter("pmd_sessions_created_total", "Sessions created.", nil, float64(a.created.Load()))
	p.Counter("pmd_sessions_closed_total", "Sessions closed.", map[string]string{"reason": "fin"}, float64(a.closedFin.Load()))
	p.Counter("pmd_sessions_closed_total", "Sessions closed.", map[string]string{"reason": "idle_timeout"}, float64(a.closedIdle.Load()))
	p.Counter("pmd_sessions_closed_total", "Sessions closed.", map[string]string{"reason": "forced"}, float64(a.closedForced.Load()))
}
