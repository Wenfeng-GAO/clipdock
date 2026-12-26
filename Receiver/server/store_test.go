package main

import (
	"bytes"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

type fixture struct {
	volume      *volume
	token, name string
	handler     http.Handler
}

func testReceiver(t *testing.T) fixture {
	t.Helper()
	v, err := selectVolume(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	token := randomID()
	return fixture{v, token, "ClipDock_20261114_142232_" + randomID() + ".mov", receiver(v, token, func(event) {})}
}

func sum(data []byte) string {
	digest := sha256.Sum256(data)
	return hex.EncodeToString(digest[:])
}

func (f fixture) request(index int, data []byte, total int64) *http.Request {
	path := fmt.Sprintf("/v1/videos/%s/%d", f.name, index)
	r := httptest.NewRequest(http.MethodPut, path, bytes.NewReader(data))
	r.RemoteAddr = "192.168.1.45:30500"
	r.Header.Set("Authorization", "Bearer "+f.token)
	r.Header.Set("X-ClipDock-Bytes", strconv.FormatInt(total, 10))
	r.Header.Set("X-ClipDock-SHA256", sum(data))
	return r
}

func (f fixture) send(r *http.Request) *httptest.ResponseRecorder {
	response := httptest.NewRecorder()
	f.handler.ServeHTTP(response, r)
	return response
}

func (f fixture) path() string {
	return filepath.Join(f.volume.path, "2026-11", f.name)
}

func TestPublishOnceAndPreserveExistingFile(t *testing.T) {
	f := testReceiver(t)
	data := []byte("original bytes")
	for i := 0; i < 2; i++ {
		r := f.send(f.request(0, data, int64(len(data))))
		if r.Code != 204 || r.Header().Get("X-ClipDock-Complete") != "true" ||
			r.Header().Get("X-ClipDock-Library") != f.volume.id || r.Header().Get("X-ClipDock-SHA256") != sum(data) {
			t.Fatalf("missing receipt on pass %d, HTTP %d", i, r.Code)
		}
	}
	other := bytes.Repeat([]byte{8}, len(data))
	if r := f.send(f.request(0, other, int64(len(other)))); r.Code != 409 {
		t.Fatal("accepted conflicting data")
	}
	if got, err := os.ReadFile(f.path()); err != nil || !bytes.Equal(data, got) {
		t.Fatal("original file changed")
	}
}

func TestOutOfOrderRestartAndRecovery(t *testing.T) {
	f := testReceiver(t)
	head := bytes.Repeat([]byte{31}, int(partBytes))
	tail := []byte("last block")
	total := partBytes + int64(len(tail))
	r := f.send(f.request(1, tail, total))
	if r.Code != 204 || r.Header().Get("X-ClipDock-Complete") != "false" {
		t.Fatal("premature completion")
	}
	if _, err := os.Stat(f.path()); !os.IsNotExist(err) {
		t.Fatal("partial became visible")
	}
	restored, err := selectVolume(f.volume.path)
	if err != nil || restored.id != f.volume.id {
		t.Fatal("failed to find original destination")
	}
	f.handler = receiver(restored, f.token, func(event) {})
	file, err := os.OpenFile(filepath.Join(f.volume.path, ".clipdock", f.name+".part"), os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.WriteAt([]byte("!"), partBytes); err != nil {
		t.Fatal(err)
	}
	file.Close()
	if r := f.send(f.request(0, head, total)); r.Code != 422 {
		t.Fatalf("corrupt part was accepted: %d", r.Code)
	}
	if _, err = os.Stat(f.path()); !os.IsNotExist(err) {
		t.Fatal("bad file became visible")
	}
	r = f.send(f.request(1, tail, total))
	if r.Code != 204 || r.Header().Get("X-ClipDock-Complete") != "true" {
		t.Fatalf("resume failed: %d", r.Code)
	}
	actual, err := os.Open(f.path())
	if err != nil {
		t.Fatal(err)
	}
	defer actual.Close()
	expected := sha256.New()
	expected.Write(head)
	expected.Write(tail)
	got := sha256.New()
	n, err := io.Copy(got, actual)
	if err != nil || n != total || !bytes.Equal(got.Sum(nil), expected.Sum(nil)) {
		t.Fatal("resumed file differs")
	}
}

func TestRejectUntrustedOrDamagedParts(t *testing.T) {
	f := testReceiver(t)
	for _, tc := range []struct {
		change func(*http.Request)
		code   int
	}{
		{func(r *http.Request) { r.Header.Del("Authorization") }, 401},
		{func(r *http.Request) { r.RemoteAddr = "203.0.113.47:6552" }, 401},
		{func(r *http.Request) { r.Header.Set("X-ClipDock-Bytes", "-1") }, 400},
		{func(r *http.Request) { r.Header.Set("X-ClipDock-Bytes", "20") }, 400},
		{func(r *http.Request) { r.URL.Path = "/v1/videos/malicious.mov/0" }, 400},
		{func(r *http.Request) { r.Header.Set("X-ClipDock-SHA256", strings.Repeat("0", 64)) }, 422},
		{func(r *http.Request) { r.Body = io.NopCloser(strings.NewReader("a")) }, 500},
	} {
		request := f.request(0, []byte("abc"), 3)
		tc.change(request)
		if r := f.send(request); r.Code != tc.code {
			t.Errorf("got %d, expected %d", r.Code, tc.code)
		}
	}
	if _, err := os.Stat(f.path()); !os.IsNotExist(err) {
		t.Fatal("unverified file visible")
	}
}

func TestMissingOrReplacedDiskCannotReceive(t *testing.T) {
	f := testReceiver(t)
	moved := filepath.Join(t.TempDir(), "removed")
	if err := os.Rename(f.volume.path, moved); err != nil {
		t.Fatal(err)
	}
	if r := f.send(f.request(0, []byte("abc"), 3)); r.Code != 503 {
		t.Fatal("accepted on missing disk")
	}
	if _, err := os.Stat(f.volume.path); !os.IsNotExist(err) {
		t.Fatal("recreated missing mount")
	}
	if err := os.Mkdir(f.volume.path, 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := selectVolume(f.volume.path); err != nil {
		t.Fatal(err)
	}
	if r := f.send(f.request(0, []byte("abc"), 3)); r.Code != 503 {
		t.Fatal("accepted on different disk")
	}
}

func TestParallelRequestsPublishOneFile(t *testing.T) {
	f := testReceiver(t)
	var mu sync.Mutex
	published := 0
	f.handler = receiver(f.volume, f.token, func(e event) {
		mu.Lock()
		defer mu.Unlock()
		if e["published"] == true {
			published++
		}
	})
	var group sync.WaitGroup
	for range 6 {
		group.Go(func() {
			if r := f.send(f.request(0, []byte("abc"), 3)); r.Code != 204 {
				t.Errorf("invalid retry status %d", r.Code)
			}
		})
	}
	group.Wait()
	if published != 1 {
		t.Fatal("duplicate publication")
	}
}

func TestPairingSurvivesRelaunchAndCanBeRevoked(t *testing.T) {
	settings := settings{Host: "test.local", State: t.TempDir()}
	library := randomID()
	first, err := loadIdentity(settings, library)
	if err != nil {
		t.Fatal(err)
	}
	second, err := loadIdentity(settings, library)
	if err != nil || first.Token != second.Token || !bytes.Equal(first.Certificate, second.Certificate) {
		t.Fatal("identity changed on restart")
	}
	settings.Rotate = true
	third, err := loadIdentity(settings, library)
	if err != nil || third.Token == second.Token || bytes.Equal(third.Certificate, second.Certificate) {
		t.Fatal("pairing was not revoked")
	}
}

func TestReceiverTLSAndIndependentUploadConnections(t *testing.T) {
	s := settings{Host: "127.0.0.1", Folder: t.TempDir(), State: t.TempDir(), Loopback: true}
	reader, control := io.Pipe()
	ready := make(chan event, 1)
	stopped := make(chan error, 1)
	go func() {
		stopped <- serve(s, reader, func(e event) {
			if e["kind"] == "ready" {
				ready <- e["pairing"].(event)
			}
		})
	}()
	defer control.Close()
	var code event
	select {
	case code = <-ready:
	case err := <-stopped:
		t.Fatalf("start: %v", err)
	case <-time.After(10 * time.Second):
		t.Fatal("timed out starting receiver")
	}
	id, err := loadIdentity(s, code["library"].(string))
	if err != nil || sum(id.Certificate) != code["pin"] {
		t.Fatal("unexpected pairing identity")
	}
	cert, err := x509.ParseCertificate(id.Certificate)
	if err != nil {
		t.Fatal(err)
	}
	roots := x509.NewCertPool()
	roots.AddCert(cert)
	client := &http.Client{
		Transport: &http.Transport{
			ForceAttemptHTTP2: true,
			TLSClientConfig:   &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12},
		},
		Timeout: 10 * time.Second,
	}
	defer client.CloseIdleConnections()
	req, err := http.NewRequest("GET", fmt.Sprintf("https://127.0.0.1:%d/v1/status", code["port"]), nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+code["token"].(string))
	response, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	var status event
	if response.StatusCode != 200 || response.ProtoMajor != 1 ||
		json.NewDecoder(response.Body).Decode(&status) != nil || status["library"] != code["library"] {
		t.Fatal("unexpected handshake or shared flow-control window")
	}
	control.Close()
	select {
	case err = <-stopped:
		if err != http.ErrServerClosed {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("helper kept listening after parent closed")
	}
}
