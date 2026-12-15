// Package promtext writes the Prometheus text exposition format without
// pulling in client_golang.
package promtext

import (
	"fmt"
	"io"
	"sort"
	"strings"
)

type Writer struct {
	w    io.Writer
	seen map[string]bool
}

func New(w io.Writer) *Writer { return &Writer{w: w, seen: map[string]bool{}} }

func (p *Writer) header(name, typ, help string) {
	if p.seen[name] {
		return
	}
	p.seen[name] = true
	fmt.Fprintf(p.w, "# HELP %s %s\n# TYPE %s %s\n", name, help, name, typ)
}

func labels(l map[string]string) string {
	if len(l) == 0 {
		return ""
	}
	keys := make([]string, 0, len(l))
	for k := range l {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, fmt.Sprintf("%s=%q", k, l[k]))
	}
	return "{" + strings.Join(parts, ",") + "}"
}

func (p *Writer) Counter(name, help string, l map[string]string, v float64) {
	p.header(name, "counter", help)
	fmt.Fprintf(p.w, "%s%s %g\n", name, labels(l), v)
}

func (p *Writer) Gauge(name, help string, l map[string]string, v float64) {
	p.header(name, "gauge", help)
	fmt.Fprintf(p.w, "%s%s %g\n", name, labels(l), v)
}
