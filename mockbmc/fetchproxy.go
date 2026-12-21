package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"fmt"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The BMC sends HTTPS downloads through a loopback proxy to add simulator
// inventory to a BFB. When a registry origin and CA are configured, the
// proxy requires verified HTTPS to that origin and does not probe plaintext.
const (
	bfbRegistryOriginEnv = "DPUSIMAAS_BFB_REGISTRY_ORIGIN"
	bfbRegistryCAEnv     = "DPUSIMAAS_BFB_REGISTRY_CA_FILE"
)

func registryHostname(origin, caFile string) (string, error) {
	if origin == "" && caFile == "" {
		return "", nil
	}
	if origin == "" || caFile == "" {
		return "", fmt.Errorf("configure both %s and %s", bfbRegistryOriginEnv, bfbRegistryCAEnv)
	}
	host, port, err := net.SplitHostPort(origin)
	p, portErr := strconv.Atoi(port)
	if err != nil || portErr != nil || p < 1 || p > 65535 || host == "" || strings.ContainsAny(host, "/?#@ \t\r\n") {
		return "", fmt.Errorf("%s must be a host:port authority", bfbRegistryOriginEnv)
	}
	return host, nil
}

func registryTrust(origin, caFile string) (*tls.Config, error) {
	host, err := registryHostname(origin, caFile)
	if host == "" || err != nil {
		return nil, err
	}
	pem, err := os.ReadFile(caFile)
	if err != nil {
		return nil, fmt.Errorf("read BFB registry CA: %w", err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(pem) {
		return nil, fmt.Errorf("BFB registry CA file contains no certificates")
	}
	return &tls.Config{RootCAs: roots, ServerName: host, MinVersion: tls.VersionTLS12}, nil
}

func startFetchProxy(versions BFBVersions) error {
	origin, caFile := os.Getenv(bfbRegistryOriginEnv), os.Getenv(bfbRegistryCAEnv)
	if _, err := registryHostname(origin, caFile); err != nil {
		return err
	}
	cert, err := selfSignedCert()
	if err != nil {
		return err
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	p := &fetchProxy{
		tlsConfig:      &tls.Config{Certificates: []tls.Certificate{cert}},
		registryCAFile: caFile, registryOrigin: origin,
		schemes: map[string]string{}, inventory: inventoryImage(versions),
	}
	go func() { _ = http.Serve(ln, p) }()
	// Read once, at the mock's first download (net/http's ProxyFromEnvironment).
	return os.Setenv("HTTPS_PROXY", "http://"+ln.Addr().String())
}

type fetchProxy struct {
	tlsConfig      *tls.Config
	registryCAFile string // loaded on download; DPF publishes its CA after leasing
	registryOrigin string
	inventory      []byte // added to BFBs without one
	mu             sync.Mutex
	schemes        map[string]string // origin host:port -> http or https
}

func (p *fetchProxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodConnect {
		http.Error(w, "only CONNECT", http.StatusMethodNotAllowed)
		return
	}
	origin := r.Host
	var upstreamTLS *tls.Config
	if p.registryOrigin != "" {
		if origin != p.registryOrigin {
			http.Error(w, "BFB registry origin is not allowed", http.StatusForbidden)
			return
		}
		var err error
		upstreamTLS, err = registryTrust(origin, p.registryCAFile)
		if err != nil {
			slog.Error("BFB registry CA is not ready", "error", err)
			http.Error(w, "BFB registry CA is not ready", http.StatusBadGateway)
			return
		}
	}
	conn, _, err := w.(http.Hijacker).Hijack()
	if err != nil {
		return
	}
	_, _ = conn.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n"))
	tlsConn := tls.Server(conn, p.tlsConfig)
	scheme := "https"
	if p.registryOrigin == "" {
		// Preserve the existing simulator behavior for unconfigured callers.
		scheme = p.scheme(origin)
		upstreamTLS = &tls.Config{InsecureSkipVerify: true} //nolint:gosec // legacy, unconfigured simulator path
	}
	slog.Info("fetching for a mock BMC", "origin", origin, "scheme", scheme)
	rp := &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.Out.URL.Scheme = scheme
			pr.Out.URL.Host = origin
			pr.Out.Host = origin
		},
		Transport: &http.Transport{TLSClientConfig: upstreamTLS, ResponseHeaderTimeout: 2 * time.Minute},
		ModifyResponse: func(resp *http.Response) error {
			if resp.StatusCode == http.StatusOK && strings.Contains(resp.Request.URL.Path, "/bfb/") {
				// The length changes when an inventory is added; the mock doesn't need it.
				resp.Body = withInventory(resp.Body, p.inventory)
				resp.ContentLength = -1
				resp.Header.Del("Content-Length")
			}
			return nil
		},
	}
	srv := &http.Server{Handler: rp, ReadHeaderTimeout: time.Minute}
	_ = srv.Serve(&oneConn{conn: tlsConn, done: make(chan struct{})})
}

// scheme finds out (once per origin) whether it speaks TLS.
func (p *fetchProxy) scheme(origin string) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	if s, ok := p.schemes[origin]; ok {
		return s
	}
	s := "http"
	if c, err := tls.DialWithDialer(&net.Dialer{Timeout: 10 * time.Second}, "tcp", origin, &tls.Config{InsecureSkipVerify: true}); err == nil { //nolint:gosec
		_ = c.Close()
		s = "https"
	}
	p.schemes[origin] = s
	return s
}

// oneConn is a listener that hands out one connection, then waits for it to close.
type oneConn struct {
	conn net.Conn
	once sync.Once
	done chan struct{}
}

func (l *oneConn) Accept() (net.Conn, error) {
	var c net.Conn
	l.once.Do(func() { c = &closeNotify{Conn: l.conn, done: l.done} })
	if c != nil {
		return c, nil
	}
	<-l.done
	return nil, net.ErrClosed
}

func (l *oneConn) Close() error   { return nil }
func (l *oneConn) Addr() net.Addr { return l.conn.LocalAddr() }

type closeNotify struct {
	net.Conn
	done chan struct{}
	once sync.Once
}

func (c *closeNotify) Close() error {
	c.once.Do(func() { close(c.done) })
	return c.Conn.Close()
}

func selfSignedCert() (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "dpusimaas fetch proxy"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(10 * 365 * 24 * time.Hour),
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, nil
}
