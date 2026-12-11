package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"math/big"
	"net/http/httptest"
	"strings"
	"testing"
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
