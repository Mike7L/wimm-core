package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"log/slog"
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
			if post(`{"text":"early"}`) != 409 {
				t.Error("expected 409 before fetch")
			}
			fetched := get(d)
			var payload ToolCall
			if fetched.Code != 200 || json.Unmarshal(fetched.Body.Bytes(), &payload) != nil ||
				payload.Tool != "search_notes" || !strings.Contains(string(payload.Arguments), "bicycle") ||
				get(d).Code != 410 {
				t.Errorf("unexpected fetch payload: %d %s", fetched.Code, fetched.Body.String())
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

func TestPhoneConcurrencyAndLargeReplyThroughOAuth(t *testing.T) {
	m, d, owner := strings.Repeat("a", 40), strings.Repeat("b", 40), strings.Repeat("c", 40)
	ids := make(chan string, 10)
	push := func(ctx context.Context, id string) error { ids <- id; return nil }
	var logBuf bytes.Buffer
	phone, err := phoneHandler(m, d, push, slog.New(slog.NewJSONHandler(&logBuf, nil)))
	if err != nil {
		t.Fatal(err)
	}
	h, err := protectMCP(phone, "https://relay.example", m, owner)
	if err != nil {
		t.Fatal(err)
	}

	// Issue a valid access token using oauth helper directly.
	a := &oauth{issuer: "https://relay.example", key: m, owner: owner}
	access := a.issue("access", "client-1", time.Now().Add(time.Hour))

	const callBody = `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"document_find","arguments":{"queries":["friends"]}}}`
	results := make(chan string, 6)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	for range 6 {
		go func() {
			r := httptest.NewRequest("POST", "/mcp", strings.NewReader(callBody)).WithContext(ctx)
			r.Header.Set("Authorization", "Bearer "+access)
			w := httptest.NewRecorder()
			h.ServeHTTP(w, r)
			results <- w.Body.String()
		}()
	}

	pendingIDs := make([]string, 0, 6)
	for range 6 {
		pendingIDs = append(pendingIDs, <-ids)
	}

	// 7th concurrent request must fail fast with phone busy.
	rec7 := doMCPRequest(t, h, "POST", "/mcp", callBody, "Bearer "+access)
	if !strings.Contains(rec7.Body.String(), "phone busy") {
		t.Fatalf("expected 7th concurrent call to fail with phone busy, got: %s", rec7.Body.String())
	}

	// Reply to the first pending call with a 20 KB payload (> 16 KB old OAuth cap).
	bigText := strings.Repeat("я", 10000) // 20000 UTF-8 bytes
	firstID := pendingIDs[0]
	if code := doMCPRequest(t, h, "GET", "/req/"+firstID, "", "Bearer "+d).Code; code != 200 {
		t.Fatalf("GET /req/%s = %d", firstID, code)
	}
	replyJSON, _ := json.Marshal(map[string]string{"text": bigText})
	if code := doMCPRequest(t, h, "POST", "/req/"+firstID+"/reply", string(replyJSON), "Bearer "+d).Code; code != 204 {
		t.Fatalf("POST large reply through OAuth middleware = %d, expected 204", code)
	}

	// Finish the remaining 5 calls cleanly.
	for _, id := range pendingIDs[1:] {
		_ = doMCPRequest(t, h, "GET", "/req/"+id, "", "Bearer "+d)
		_ = doMCPRequest(t, h, "POST", "/req/"+id+"/reply", `{"text":"ok"}`, "Bearer "+d)
	}

	var sawBig bool
	for range 6 {
		res := <-results
		if strings.Contains(res, bigText) {
			sawBig = true
		}
	}
	if !sawBig {
		t.Fatal("did not observe 20KB reply")
	}
	logs := logBuf.String()
	if !strings.Contains(logs, `"outcome":"phone_busy"`) || !strings.Contains(logs, `"reply_bytes":20000`) {
		t.Fatalf("expected phone_busy and reply_bytes:20000 in logs, got: %s", logs)
	}
	if strings.Contains(logs, "я") {
		t.Fatal("reply text leaked to logs")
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
