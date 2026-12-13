package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func TestOwnerAuthorization(t *testing.T) {
	const issuer = "https://relay.example"
	key, owner := strings.Repeat("x", 43), strings.Repeat("y", 43)
	h, err := protectMCP(NewHandler(StubSearcher{}, key, nil), issuer, key, owner)
	if err != nil {
		t.Fatal(err)
	}
	call := func(token string) int {
		return doMCPRequest(t, h, "POST", "/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, "Bearer "+token).Code
	}
	if call("") != 401 || call(key) != 401 || call(owner) != 401 {
		t.Fatal("unprotected MCP")
	}
	reg := func(uri string) *httptest.ResponseRecorder {
		return doMCPRequest(t, h, "POST", "/register", `{"redirect_uris":["`+uri+`"]}`, "")
	}
	if reg("https://example.org").Code != 400 {
		t.Fatal("redirect check")
	}
	var client struct {
		ID     string `json:"client_id"`
		Secret string `json:"client_secret"`
	}
	if json.Unmarshal(reg(callback).Body.Bytes(), &client) != nil || client.Secret == "" {
		t.Fatal("registration")
	}
	verifier := strings.Repeat("a", 43)
	digest := sha256.Sum256([]byte(verifier))
	q := url.Values{"client_id": {client.ID}, "redirect_uri": {callback}, "state": {"state"}, "resource": {issuer + "/mcp"}, "response_type": {"code"}, "code_challenge_method": {"S256"}, "code_challenge": {base64.RawURLEncoding.EncodeToString(digest[:])}}
	post := func(path string, data url.Values) *httptest.ResponseRecorder {
		r := httptest.NewRequest("POST", path, strings.NewReader(data.Encode()))
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		r.Header.Set("Origin", issuer)
		if path == "/token" {
			r.SetBasicAuth(client.ID, client.Secret)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
	authorize := func(secret string) *httptest.ResponseRecorder {
		return post("/authorize?"+q.Encode(), url.Values{"owner": {secret}})
	}
	if authorize("no").Code != 403 {
		t.Fatal("owner check")
	}
	exchange := func() url.Values {
		response := authorize(owner)
		target, err := url.Parse(response.Header().Get("Location"))
		if err != nil || response.Code != 303 || target.Query().Get("iss") != issuer || target.Query().Get("state") != "state" {
			t.Fatal("consent")
		}
		return url.Values{"code": {target.Query().Get("code")}, "code_verifier": {verifier}, "grant_type": {"authorization_code"}, "redirect_uri": {callback}, "resource": {issuer + "/mcp"}}
	}
	bad := exchange()
	bad.Set("code_verifier", strings.Repeat("b", 43))
	if post("/token", bad).Code != 400 {
		t.Fatal("PKCE")
	}
	form := exchange()
	var tokens struct {
		Access  string `json:"access_token"`
		Refresh string `json:"refresh_token"`
	}
	if json.Unmarshal(post("/token", form).Body.Bytes(), &tokens) != nil || call(tokens.Access) != 200 || call(tokens.Refresh) != 401 || post("/token", form).Code != 400 {
		t.Fatal("exchange or replay")
	}
	if post("/token", url.Values{"grant_type": {"refresh_token"}, "refresh_token": {tokens.Refresh}}).Code != 200 {
		t.Fatal("refresh")
	}

	refresh := url.Values{"grant_type": {"refresh_token"}, "refresh_token": {tokens.Refresh}, "scope": {bothScopes}}
	if post("/token", refresh).Code != 400 {
		t.Fatal("read token gained task access")
	}
	q.Set("scope", "notes:read tasks:run")
	if authorize(owner).Code != 400 {
		t.Fatal("unexpected permission")
	}
	q.Set("scope", bothScopes)
	if !strings.Contains(doMCPRequest(t, h, "GET", "/authorize?"+q.Encode(), "", "").Body.String(), "тестовых поручений") {
		t.Fatal("missing consent")
	}
	if err := json.Unmarshal(post("/token", exchange()).Body.Bytes(), &tokens); err != nil {
		t.Fatal(err)
	}
	refresh.Set("refresh_token", tokens.Refresh)
	var issued struct {
		Access string `json:"access_token"`
		Scope  string `json:"scope"`
	}
	if err := json.Unmarshal(post("/token", refresh).Body.Bytes(), &issued); err != nil || issued.Scope != bothScopes || call(issued.Access) != 200 {
		t.Fatal("test grant not preserved")
	}
}
