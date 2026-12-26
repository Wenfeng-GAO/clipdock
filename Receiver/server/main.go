// Mac helper. Control and pairing data travel only over pipes to the native app.
package main

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type settings struct {
	Folder, State, Host string
	Port                int
	Rotate, Loopback    bool
}

type identity struct {
	Host, Token      string
	Certificate, Key []byte
}

func randomID() string {
	var b [32]byte
	rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func newIdentity(host string) (identity, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return identity{}, err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 126))
	if err != nil {
		return identity{}, err
	}
	template := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               pkix.Name{CommonName: host},
		NotBefore:             time.Now().Add(-24 * time.Hour),
		NotAfter:              time.Now().AddDate(1, 0, 0),
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		KeyUsage:              x509.KeyUsageDigitalSignature,
		BasicConstraintsValid: true,
	}
	if ip := net.ParseIP(host); ip != nil {
		template.IPAddresses = []net.IP{ip}
	} else {
		template.DNSNames = []string{host}
	}
	cert, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return identity{}, err
	}
	der, err := x509.MarshalECPrivateKey(key)
	return identity{host, randomID(), cert, der}, err
}

func loadIdentity(s settings, library string) (identity, error) {
	if err := os.MkdirAll(s.State, 0700); err != nil {
		return identity{}, err
	}
	root, err := os.OpenRoot(s.State)
	if err != nil {
		return identity{}, err
	}
	defer root.Close()
	name := library + ".json"
	raw, err := root.ReadFile(name)
	if err == nil && !s.Rotate {
		var id identity
		if json.Unmarshal(raw, &id) != nil || !digestText.MatchString(id.Token) {
			return identity{}, errConflict
		}
		cert, err := x509.ParseCertificate(id.Certificate)
		if err != nil {
			return identity{}, err
		}
		if id.Host == s.Host && time.Now().Before(cert.NotAfter) {
			return id, nil
		}
	} else if err != nil && !errors.Is(err, os.ErrNotExist) {
		return identity{}, err
	}
	id, err := newIdentity(s.Host)
	if err != nil {
		return identity{}, err
	}
	raw, err = json.Marshal(id)
	if err != nil {
		return identity{}, err
	}
	temp := randomID()
	if err = writeExclusive(root, temp, raw); err != nil {
		return identity{}, err
	}
	return id, root.Rename(temp, name)
}

type event = map[string]any

func available(path string) int64 {
	var stat syscall.Statfs_t
	if syscall.Statfs(path, &stat) != nil {
		return -1
	}
	return int64(stat.Bavail) * int64(stat.Bsize)
}

func localClient(remote string) bool {
	host, _, err := net.SplitHostPort(remote)
	ip := net.ParseIP(host)
	return err == nil && (ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast())
}

func receiver(v *volume, token string, notify func(event)) http.Handler {
	mux := http.NewServeMux()
	fail := func(w http.ResponseWriter, err error) {
		code := http.StatusInternalServerError
		switch {
		case errors.Is(err, syscall.ENOSPC), errors.Is(err, syscall.EDQUOT):
			code = http.StatusInsufficientStorage
		case errors.Is(err, errOffline):
			code = http.StatusServiceUnavailable
		case errors.Is(err, errConflict):
			code = http.StatusConflict
		case errors.Is(err, errDigest):
			code = http.StatusUnprocessableEntity
		}
		notify(event{"kind": "error", "status": code})
		http.Error(w, http.StatusText(code), code)
	}
	mux.HandleFunc("GET /v1/status", func(w http.ResponseWriter, r *http.Request) {
		root, err := v.open()
		if err != nil {
			fail(w, err)
			return
		}
		root.Close()
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(event{"version": 1, "library": v.id,
			"folder": filepath.Base(v.path), "available": available(v.path)})
	})
	mux.HandleFunc("PUT /v1/videos/{name}/{index}", func(w http.ResponseWriter, r *http.Request) {
		c, ok := parseChunk(r)
		if !ok {
			http.Error(w, "Invalid video part", http.StatusBadRequest)
			return
		}
		complete, published, err := v.receive(c, r.Body)
		if err != nil {
			fail(w, err)
			return
		}
		w.Header().Set("X-ClipDock-SHA256", c.digest)
		w.Header().Set("X-ClipDock-Complete", strconv.FormatBool(complete))
		w.Header().Set("X-ClipDock-Library", v.id)
		w.WriteHeader(http.StatusNoContent)
		notify(event{"kind": "received", "published": published, "bytes": c.total, "available": available(v.path)})
	})
	auth := []byte("Bearer " + token)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		if !localClient(r.RemoteAddr) || subtle.ConstantTimeCompare(auth, []byte(r.Header.Get("Authorization"))) != 1 {
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

func serve(s settings, control io.Reader, notify func(event)) error {
	if !s.Loopback && !strings.HasSuffix(s.Host, ".local") {
		return errors.New("local hostname required")
	}
	address := ""
	if s.Loopback {
		address = "127.0.0.1"
	}
	listener, err := net.Listen("tcp4", net.JoinHostPort(address, strconv.Itoa(s.Port)))
	if err != nil {
		return err
	}
	defer listener.Close()
	v, err := selectVolume(s.Folder)
	if err != nil {
		return err
	}
	id, err := loadIdentity(s, v.id)
	if err != nil {
		return err
	}
	key, err := x509.ParseECPrivateKey(id.Key)
	if err != nil {
		return err
	}
	// Writes are serialized. Give each in-flight request its own flow control
	// so a waiting part cannot exhaust the active part's HTTP/2 window.
	protocols := new(http.Protocols)
	protocols.SetHTTP1(true)
	server := &http.Server{
		Protocols: protocols,
		Handler:   receiver(v, id.Token, notify),
		TLSConfig: &tls.Config{
			Certificates: []tls.Certificate{{Certificate: [][]byte{id.Certificate}, PrivateKey: key}},
			MinVersion:   tls.VersionTLS12,
		},
		ReadHeaderTimeout: 15 * time.Second, ReadTimeout: 15 * time.Minute,
		IdleTimeout: 90 * time.Second, MaxHeaderBytes: 16384,
		ErrorLog: log.New(io.Discard, "", 0),
	}
	pin := sha256.Sum256(id.Certificate)
	notify(event{"kind": "ready", "available": available(v.path), "pairing": event{
		"version": 1, "host": s.Host, "port": listener.Addr().(*net.TCPAddr).Port,
		"pin": hex.EncodeToString(pin[:]), "token": id.Token, "library": v.id,
	}})
	go func() {
		// The helper has no independent lifecycle or login item.
		io.Copy(io.Discard, control)
		server.Close()
	}()
	return server.ServeTLS(listener, "", "")
}

func main() {
	input := bufio.NewReader(os.Stdin)
	line, err := input.ReadBytes('\n')
	var s settings
	if err != nil || json.Unmarshal(line, &s) != nil || s.Folder == "" || s.State == "" {
		os.Exit(2)
	}
	notify := func(e event) {
		data, err := json.Marshal(e)
		if err == nil {
			fmt.Fprintln(os.Stdout, string(data))
		}
	}
	if err := serve(s, input, notify); err != nil && !errors.Is(err, http.ErrServerClosed) {
		code := 503
		if errors.Is(err, syscall.EADDRINUSE) {
			code = 409
		} else if errors.Is(err, syscall.ENOSPC) {
			code = 507
		}
		notify(event{"kind": "error", "status": code})
		os.Exit(1)
	}
}
