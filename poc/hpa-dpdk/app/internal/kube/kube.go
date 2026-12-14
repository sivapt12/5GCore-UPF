// Package kube is a minimal in-cluster Kubernetes REST client (stdlib only)
// so the PoC images build without fetching client-go.
package kube

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

const saDir = "/var/run/secrets/kubernetes.io/serviceaccount"

type Client struct {
	base  string
	token string
	http  *http.Client
}

func InCluster() (*Client, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" {
		return nil, fmt.Errorf("not running in a cluster")
	}
	ca, err := os.ReadFile(saDir + "/ca.crt")
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(ca)
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	return &Client{
		base: "https://" + host + ":" + port,
		http: &http.Client{
			Timeout:   5 * time.Second,
			Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}},
		},
	}, nil
}

func Namespace() string {
	if ns := os.Getenv("POD_NAMESPACE"); ns != "" {
		return ns
	}
	b, _ := os.ReadFile(saDir + "/namespace")
	return strings.TrimSpace(string(b))
}

func (c *Client) do(method, path, contentType string, body []byte, out any) error {
	// Token is re-read every call because projected tokens rotate.
	tok, err := os.ReadFile(saDir + "/token")
	if err != nil {
		return err
	}
	req, err := http.NewRequest(method, c.base+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(tok)))
	req.Header.Set("Accept", "application/json")
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	if resp.StatusCode/100 != 2 {
		return fmt.Errorf("%s %s: %s: %s", method, path, resp.Status, bytes.TrimSpace(data))
	}
	if out != nil {
		return json.Unmarshal(data, out)
	}
	return nil
}

func (c *Client) Get(path string, out any) error { return c.do(http.MethodGet, path, "", nil, out) }

func (c *Client) MergePatch(path string, patch any) error {
	b, err := json.Marshal(patch)
	if err != nil {
		return err
	}
	return c.do(http.MethodPatch, path, "application/merge-patch+json", b, nil)
}

type EndpointSliceList struct {
	Items []struct {
		Endpoints []Endpoint `json:"endpoints"`
	} `json:"items"`
}

type Endpoint struct {
	Addresses  []string `json:"addresses"`
	Conditions struct {
		Ready       *bool `json:"ready"`
		Serving     *bool `json:"serving"`
		Terminating *bool `json:"terminating"`
	} `json:"conditions"`
	TargetRef *struct {
		Name string `json:"name"`
	} `json:"targetRef"`
}

func (e Endpoint) IsReady() bool {
	return e.Conditions.Ready == nil || *e.Conditions.Ready
}

func (e Endpoint) IsTerminating() bool {
	return e.Conditions.Terminating != nil && *e.Conditions.Terminating
}
