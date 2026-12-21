package main

import (
	"crypto/tls"
	"encoding/pem"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestRegistryTrustVerifiesCAAndHostname(t *testing.T) {
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(upstream.Close)
	caFile := filepath.Join(t.TempDir(), "registry-ca.pem")
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: upstream.Certificate().Raw})
	if err := os.WriteFile(caFile, cert, 0600); err != nil {
		t.Fatal(err)
	}
	origin := upstream.Listener.Addr().String()
	get := func(conf *tls.Config) error {
		transport := &http.Transport{TLSClientConfig: conf}
		defer transport.CloseIdleConnections()
		resp, err := (&http.Client{Transport: transport}).Get(upstream.URL)
		if err != nil {
			return err
		}
		return resp.Body.Close()
	}
	conf, err := registryTrust(origin, caFile)
	if err != nil {
		t.Fatal(err)
	}
	if err := get(conf); err != nil {
		t.Fatalf("configured registry CA rejected: %v", err)
	}
	_, port, err := net.SplitHostPort(origin)
	if err != nil {
		t.Fatal(err)
	}
	conf, err = registryTrust(net.JoinHostPort("wrong.invalid", port), caFile)
	if err != nil {
		t.Fatal(err)
	}
	var verification *tls.CertificateVerificationError
	if err := get(conf); !errors.As(err, &verification) {
		t.Fatalf("expected certificate verification failure for the wrong hostname, got %v", err)
	}
	if err := get(&tls.Config{MinVersion: tls.VersionTLS12}); !errors.As(err, &verification) {
		t.Fatalf("expected certificate verification failure without the private CA, got %v", err)
	}
}

func TestRegistryTrustRejectsPartialConfig(t *testing.T) {
	for _, input := range [][2]string{{"registry.invalid:443", ""}, {"", "ca.pem"}, {"https://registry.invalid:443", "ca.pem"}} {
		if _, err := registryTrust(input[0], input[1]); err == nil {
			t.Fatalf("accepted invalid registry configuration %q", input)
		}
	}
}

func TestStrictFetchProxyRejectsOtherOriginsAndMissingCA(t *testing.T) {
	proxy := &fetchProxy{registryCAFile: filepath.Join(t.TempDir(), "not-published-yet.pem"), registryOrigin: "registry.invalid:443"}
	for _, tc := range []struct {
		origin string
		status int
	}{{"unexpected.invalid:443", http.StatusForbidden}, {"registry.invalid:443", http.StatusBadGateway}} {
		r := httptest.NewRequest(http.MethodConnect, tc.origin, nil)
		w := httptest.NewRecorder()
		proxy.ServeHTTP(w, r)
		if w.Code != tc.status {
			t.Fatalf("got status %d for %s, want %d", w.Code, tc.origin, tc.status)
		}
	}
}
