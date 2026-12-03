package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/nvidia/doca-platform/test/mock/dpuagent/pkg/redfish"
)

func TestHostPrivilegeSettings(t *testing.T) {
	const resource = "/redfish/v1/Chassis/Card1/NetworkAdapters/NvidiaNetworkAdapter/Oem/Nvidia/HostPrivilegeConfig"
	const settings = resource + "/Settings"
	state := newState("MT2643S2562D")
	bmc, err := redfish.NewServer(state, nil)
	if err != nil {
		t.Fatal(err)
	}
	addr, err := bmc.Listen("127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- bmc.Serve(ctx) }()
	t.Cleanup(func() {
		cancel()
		if err := <-done; err != nil {
			t.Error(err)
		}
	})
	// The mock presents a self-signed BMC certificate. Use the local test client.
	transport := &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}}
	t.Cleanup(transport.CloseIdleConnections)
	client := &http.Client{Transport: transport, Timeout: 5 * time.Second}
	request := func(method, path, body string, status int) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, "https://"+addr.String()+path, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		res, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = res.Body.Close() })
		if res.StatusCode != status {
			t.Fatalf("%s %s: status %d, want %d", method, path, res.StatusCode, status)
		}
		return res
	}
	check := func(path, want string) {
		t.Helper()
		res := request(http.MethodGet, path, "", http.StatusOK)
		// Some ancillary settings are booleans, so decode only the granular values below.
		var result struct{ PrivilegeSettings map[string]json.RawMessage }
		if err := json.NewDecoder(res.Body).Decode(&result); err != nil {
			t.Fatal(err)
		}
		for _, key := range []string{"FirmwareUpdate", "FlashAccess", "GlobalParametersAccess", "HostParametersAccess", "InternalCPUAccess", "NicReset", "PccUpdate", "PortAccess"} {
			var got string
			if err := json.Unmarshal(result.PrivilegeSettings[key], &got); err != nil || got != want {
				t.Fatalf("%s %s = %s, want %q", path, key, result.PrivilegeSettings[key], want)
			}
		}
	}
	power := func(event string) {
		t.Helper()
		w := httptest.NewRecorder()
		controlHandler(state).ServeHTTP(w, httptest.NewRequest(http.MethodPost, "/state/"+event, nil))
		if w.Code != http.StatusNoContent {
			t.Fatalf("%s: power event returned %d", event, w.Code)
		}
	}
	check(resource, "Default")
	check(settings, "Default")
	request(http.MethodPatch, settings, `{"PrivilegeMode":"Privileged"}`, http.StatusOK)
	check(settings, "Enabled")
	power("power-on") // Already on: no host power transition.
	check(resource, "Default")
	power("apply-activated-bundle") // dpusimaas's explicit host reset/cycle event.
	check(resource, "Enabled")
	request(http.MethodPatch, settings, `{"PrivilegeSettings":{"FirmwareUpdate":"Default","FlashAccess":"Default","GlobalParametersAccess":"Default","HostParametersAccess":"Default","InternalCPUAccess":"Default","NicReset":"Default","PccUpdate":"Default","PortAccess":"Default","ManagementInterfaceEnabled":true}}`, http.StatusOK)
	check(settings, "Default")
	check(resource, "Enabled")
	request(http.MethodPatch, settings, `{"PrivilegeMode":"Restricted"}`, http.StatusConflict)
	power("power-off")
	power("power-on")
	check(resource, "Default")
	request(http.MethodPatch, settings, `{"PrivilegeMode":"Restricted"}`, http.StatusOK)
	if got := state.HostPrivilegeMode(); got != "Restricted" {
		t.Fatalf("mode = %s, want Restricted", got)
	}
}
