package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"os"
	"strconv"
	"sync"
	"time"
)

type applePush struct {
	mu                  sync.Mutex
	key                 *ecdsa.PrivateKey
	kid, team, url, jwt string
	issued              time.Time
	deviceURL           string
	environment         string
}

func configuredPush() (*applePush, error) {
	bad := errors.New("invalid APNs configuration")
	block, _ := pem.Decode([]byte(os.Getenv("APNS_P8")))
	if block == nil {
		return nil, bad
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	key, ok := parsed.(*ecdsa.PrivateKey)
	if err != nil || !ok || key.Curve != elliptic.P256() {
		return nil, bad
	}
	host := "api.push.apple.com"
	switch os.Getenv("APNS_ENV") {
	case "sandbox":
		host = "api.sandbox.push.apple.com"
	case "production":
	default:
		return nil, bad
	}
	token := os.Getenv("APNS_DEVICE_TOKEN")
	if token != "" && !validDeviceToken(token) {
		return nil, bad
	}
	p := &applePush{key: key, team: os.Getenv("APNS_TEAM_ID"), kid: os.Getenv("APNS_KEY_ID"), url: "https://" + host + "/3/device/" + token}
	p.environment = os.Getenv("APNS_ENV")
	if token == "" {
		p.deviceURL = p.url
		p.url = ""
	}
	if p.team == "" || p.kid == "" {
		return nil, bad
	}
	return p, nil
}

func validDeviceToken(token string) bool {
	_, err := hex.DecodeString(token)
	return err == nil && len(token) >= 32 && len(token) <= 512
}

// No write access to Secret Manager. When no fixed device token is configured,
// a signed-in device registers the current token in this process only.
func (p *applePush) withRegistration(next http.Handler, secret string) http.Handler {
	if p.deviceURL == "" {
		return next
	}
	mux := http.NewServeMux()
	mux.Handle("/", next)
	mux.HandleFunc("POST /device/token", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		if !authorized(r.Header.Get("Authorization"), secret) {
			w.WriteHeader(401)
			return
		}
		var input struct {
			Token       string `json:"token"`
			Environment string `json:"environment"`
		}
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024)).Decode(&input) != nil || !validDeviceToken(input.Token) || input.Environment != p.environment {
			w.WriteHeader(400)
			return
		}
		p.mu.Lock()
		p.url = p.deviceURL + input.Token
		p.mu.Unlock()
		w.WriteHeader(204)
	})
	return mux
}

func (p *applePush) bearer() (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if time.Since(p.issued) < 45*time.Minute {
		return p.jwt, nil
	}
	now := time.Now()
	header, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": p.kid})
	claims, _ := json.Marshal(map[string]any{"iss": p.team, "iat": now.Unix()})
	enc := base64.RawURLEncoding.EncodeToString
	data := enc(header) + "." + enc(claims)
	hash := sha256.Sum256([]byte(data))
	r, s, err := ecdsa.Sign(rand.Reader, p.key, hash[:])
	if err != nil {
		return "", err
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	p.jwt = data + "." + enc(sig)
	p.issued = now
	return p.jwt, nil
}

func (p *applePush) send(ctx context.Context, id string) error {
	p.mu.Lock()
	destination := p.url
	p.mu.Unlock()
	if destination == "" {
		return errUnregistered
	}
	token, err := p.bearer()
	if err != nil {
		return err
	}
	deadline, _ := ctx.Deadline()
	body, _ := json.Marshal(map[string]any{"req_id": id, "aps": map[string]any{"mutable-content": 1, "alert": map[string]string{"title": "Wimm", "body": "Запрос к заметкам…"}}})
	req, err := http.NewRequestWithContext(ctx, "POST", destination, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("authorization", "bearer "+token)
	req.Header.Set("apns-topic", "com.micha.wimm")
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-priority", "10")
	req.Header.Set("apns-expiration", strconv.FormatInt(deadline.Unix(), 10))
	req.Header.Set("Content-Type", "application/json")
	client := http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	res, err := client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	_, _ = io.Copy(io.Discard, res.Body)
	if res.StatusCode != 200 {
		return errors.New("APNs refused")
	}
	return nil
}
