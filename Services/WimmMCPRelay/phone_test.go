package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestPhone(t *testing.T) {
	m, d := strings.Repeat("a", 40), strings.Repeat("b", 40)
	ids := make(chan string, 1)
	push := func(ctx context.Context, id string) error { ids <- id; return nil }
	for _, bad := range []string{"", m, "short"} {
		if _, err := phoneHandler(m, bad, push, nil); err == nil {
			t.Fatal("accepted invalid credential")
		}
	}
	h, err := phoneHandler(m, d, push, nil)
	if err != nil {
		t.Fatal(err)
	}
	const body = `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_notes","arguments":{"query":"bicycle"}}}`
	if doMCPRequest(t, h, "POST", "/mcp", body, "Bearer "+d).Code != 401 {
		t.Fatal("device used MCP")
	}
	for _, mode := range []string{"answer", "private_mode", "cancel"} {
		ctx, cancel := context.WithCancel(context.Background())
		result := make(chan string, 1)
		go func() {
			r := httptest.NewRequest("POST", "/mcp", strings.NewReader(body)).WithContext(ctx)
			r.Header.Set("Authorization", "Bearer "+m)
			w := httptest.NewRecorder()
			h.ServeHTTP(w, r)
			result <- w.Body.String()
		}()
		var path string
		select {
		case id := <-ids:
			path = "/req/" + id
		case msg := <-result:
			cancel()
			t.Fatal(msg)
		}
		get := func(token string) *httptest.ResponseRecorder {
			return doMCPRequest(t, h, "GET", path, "", "Bearer "+token)
		}
		post := func(reply string) int { return doMCPRequest(t, h, "POST", path+"/reply", reply, "Bearer "+d).Code }
		if get(m).Code != 401 {
			t.Error("wrong token")
		}
		switch mode {
		case "cancel":
			cancel()
		case "private_mode":
			if post(`{"error":"private_mode"}`) != 204 {
				t.Error("refusal")
			}
		case "answer":
			if post(`{"text":"early"}`) != 409 || !strings.Contains(get(d).Body.String(), "bicycle") || get(d).Code != 410 {
				t.Error("fetch")
			}
			if post(`{"text":"answer"}`) != 204 {
				t.Error("reply")
			}
		}
		msg := <-result
		cancel()
		if !strings.Contains(msg, mode) || get(d).Code != 410 || post(`{}`) != 410 {
			t.Fatal(msg)
		}
	}
}

func TestAppleJWT(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	p := applePush{key: key, kid: "TEST", team: "EXAMPLE"}
	first, err := p.bearer()
	second, _ := p.bearer()
	if err != nil || first != second {
		t.Fatal("JWT refresh")
	}
	data := strings.Split(first, ".")
	sig, err := base64.RawURLEncoding.DecodeString(data[2])
	hash := sha256.Sum256([]byte(data[0] + "." + data[1]))
	if err != nil || len(sig) != 64 || !ecdsa.Verify(&key.PublicKey, hash[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		t.Fatal("signature")
	}
}

// Capture the actual HTTP request without contacting Apple or needing a key.
func TestPushContainsOnlyWakeID(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	id := rand.Text()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" || r.Header.Get("apns-topic") != "com.micha.wimm" || r.Header.Get("apns-priority") != "10" || r.Header.Get("apns-push-type") != "alert" || r.Header.Get("apns-expiration") == "" || !strings.HasPrefix(r.Header.Get("Authorization"), "bearer ") {
			t.Error("unexpected APNs headers")
		}
		var payload map[string]any
		if json.NewDecoder(r.Body).Decode(&payload) != nil || len(payload) != 2 || payload["req_id"] != id {
			t.Error("unexpected payload")
		}
		aps, ok := payload["aps"].(map[string]any)
		if !ok || len(aps) != 2 || aps["mutable-content"] != float64(1) || aps["alert"] == nil {
			t.Error("expected a silent alert with mutable-content")
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()
	push := applePush{key: key, kid: "TEST", team: "EXAMPLE", url: server.URL}
	if err := push.send(ctx, id); err != nil {
		t.Fatal(err)
	}
}

func TestSessionRegistration(t *testing.T) {
	secret := strings.Repeat("x", 43)
	p := &applePush{deviceURL: "https://example.invalid/", environment: "sandbox"}
	h := p.withRegistration(http.NotFoundHandler(), secret)
	if p.send(context.Background(), "id") != errUnregistered {
		t.Fatal("missing device")
	}
	token := strings.Repeat("ab", 32)
	register := func(auth, env, device string) int {
		data, _ := json.Marshal(map[string]string{"token": device, "environment": env})
		return doMCPRequest(t, h, "POST", "/device/token", string(data), "Bearer "+auth).Code
	}
	if register("wrong", "sandbox", token) != 401 || register(secret, "production", token) != 400 || register(secret, "sandbox", "bad") != 400 || p.url != "" {
		t.Fatal("accepted invalid device")
	}
	if register(secret, "sandbox", token) != 204 || p.url != p.deviceURL+token {
		t.Fatal("registration")
	}
}
