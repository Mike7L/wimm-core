package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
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
	// The owner leaves the boxes as the page offers them: ticked for what the client asked.
	authorize := func(secret string) *httptest.ResponseRecorder {
		form := url.Values{"owner": {secret}}
		for _, scope := range strings.Fields(q.Get("scope")) {
			if scope != readScope {
				form.Add("grant", scope)
			}
		}
		return post("/authorize?"+q.Encode(), form)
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
	if !strings.Contains(doMCPRequest(t, h, "GET", "/authorize?"+q.Encode(), "", "").Body.String(), `value="tasks:test" checked`) {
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

const testIssuer = "https://relay.example"

var testSigningKey, testOwner, testVerifier = strings.Repeat("x", 43), strings.Repeat("y", 43), strings.Repeat("a", 43)

func oauthRelay(t *testing.T) http.Handler {
	t.Helper()
	h, err := protectMCP(NewHandler(StubSearcher{}, testSigningKey, nil), testIssuer, testSigningKey, testOwner)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func registerClient(t *testing.T, h http.Handler, body string) (int, map[string]any) {
	t.Helper()
	w := doMCPRequest(t, h, "POST", "/register", body, "")
	var reply map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &reply); err != nil {
		t.Fatal(err)
	}
	return w.Code, reply
}

// A registered client: its id, and its secret unless it is a public one.
type testClient struct{ id, secret string }

func mustRegister(t *testing.T, h http.Handler, redirect, auth string) testClient {
	t.Helper()
	code, reply := registerClient(t, h, `{"redirect_uris":["`+redirect+`"],"token_endpoint_auth_method":"`+auth+`"}`)
	id, _ := reply["client_id"].(string)
	secret, _ := reply["client_secret"].(string)
	if code != 201 || id == "" || (secret == "") != (auth == "none") {
		t.Fatalf("registration %d %v", code, reply)
	}
	return testClient{id, secret}
}

func postForm(h http.Handler, path string, data url.Values) *httptest.ResponseRecorder {
	r := httptest.NewRequest("POST", path, strings.NewReader(data.Encode()))
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	r.Header.Set("Origin", testIssuer)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func authorizeQuery(client, redirect, scope string) url.Values {
	digest := sha256.Sum256([]byte(testVerifier))
	q := url.Values{"client_id": {client}, "redirect_uri": {redirect}, "state": {"state"}, "resource": {testIssuer + "/mcp"}, "response_type": {"code"}, "code_challenge_method": {"S256"}, "code_challenge": {base64.RawURLEncoding.EncodeToString(digest[:])}}
	if scope != "" {
		q.Set("scope", scope)
	}
	return q
}

// consent enters the owner's code with the given boxes ticked and returns where the page sends the browser.
func consent(t *testing.T, h http.Handler, q url.Values, grants ...string) *url.URL {
	t.Helper()
	w := postForm(h, "/authorize?"+q.Encode(), url.Values{"owner": {testOwner}, "grant": grants})
	target, err := url.Parse(w.Header().Get("Location"))
	if err != nil || w.Code != 303 || target.Query().Get("code") == "" {
		t.Fatalf("consent %d %s", w.Code, w.Body.String())
	}
	return target
}

type tokenReply struct {
	Access  string `json:"access_token"`
	Refresh string `json:"refresh_token"`
	Scope   string `json:"scope"`
	Error   string `json:"error"`
}

// token calls /token as the client, with its credentials in the form body.
func (c testClient) token(h http.Handler, data url.Values) (int, tokenReply) {
	data.Set("client_id", c.id)
	if c.secret != "" {
		data.Set("client_secret", c.secret)
	}
	w := postForm(h, "/token", data)
	var reply tokenReply
	_ = json.Unmarshal(w.Body.Bytes(), &reply)
	return w.Code, reply
}

func codeForm(target *url.URL, redirect string) url.Values {
	return url.Values{"code": {target.Query().Get("code")}, "code_verifier": {testVerifier}, "grant_type": {"authorization_code"}, "redirect_uri": {redirect}, "resource": {testIssuer + "/mcp"}}
}

func refreshForm(token string) url.Values {
	return url.Values{"grant_type": {"refresh_token"}, "refresh_token": {token}}
}

func TestRegistrationPerClient(t *testing.T) {
	h := oauthRelay(t)
	chatgpt := mustRegister(t, h, callback, "client_secret_basic")
	if strings.HasPrefix(chatgpt.id, claudePrefix) {
		t.Fatal("a ChatGPT client got Claude's prefix")
	}
	claude := mustRegister(t, h, claudeCallback, "client_secret_post")
	if !strings.HasPrefix(claude.id, claudePrefix) || strings.HasPrefix(claude.id, claudePublicPrefix) {
		t.Fatal(claude.id)
	}
	code, public := registerClient(t, h, `{"redirect_uris":["`+claudeCallback+`"],"token_endpoint_auth_method":"none"}`)
	id, _ := public["client_id"].(string)
	if _, secret := public["client_secret"]; code != 201 || !strings.HasPrefix(id, claudePublicPrefix) || secret || public["token_endpoint_auth_method"] != "none" {
		t.Fatalf("public registration %d %v", code, public)
	}
	// Every id fits /authorize and a token, whose parts are split at the dots.
	for _, id := range []string{chatgpt.id, claude.id, id} {
		if len(id) > 100 || strings.Contains(id, ".") {
			t.Fatal(id)
		}
	}
	for _, body := range []string{
		`{"redirect_uris":["https://example.org/callback"]}`,
		`{"redirect_uris":["https://claude.com/api/mcp/auth_callback"]}`,
		`{"redirect_uris":["` + callback + `","` + claudeCallback + `"]}`,
		`{"redirect_uris":["` + claudeCallback + `?next=1"]}`,
		`{"redirect_uris":["` + antigravityCallback + `?next=1"]}`,
		`{"redirect_uris":["` + antigravityCallback + `","` + antigravityRemoteCallback + `"]}`,
		`{"redirect_uris":["https://antigravity.google.com/oauth-callback"]}`,
		`{"redirect_uris":["https://antigravity.google/oauth/callback"]}`,
		`{"redirect_uris":[]}`,
	} {
		if code, reply := registerClient(t, h, body); code != 400 || reply["error"] != "invalid_redirect_uri" {
			t.Fatalf("%s: %d %v", body, code, reply)
		}
	}
	for _, body := range []string{
		`{"redirect_uris":["` + callback + `"],"token_endpoint_auth_method":"none"}`,
		`{"redirect_uris":["` + claudeCallback + `"],"token_endpoint_auth_method":"private_key_jwt"}`,
	} {
		if code, reply := registerClient(t, h, body); code != 400 || reply["error"] != "invalid_client_metadata" {
			t.Fatalf("%s: %d %v", body, code, reply)
		}
	}
}

func TestAntigravityOAuth(t *testing.T) {
	h := oauthRelay(t)
	for _, settings := range []struct{ redirect, prefix, publicPrefix, host string }{
		{antigravityCallback, antigravityPrefix, antigravityPublicPrefix, "antigravity.google"},
		{antigravityRemoteCallback, antigravityRemotePrefix, antigravityRemotePublicPrefix, "antigravity.google.com"},
	} {
		for _, auth := range []string{"client_secret_basic", "client_secret_post", "none"} {
			t.Run(settings.host+"/"+auth, func(t *testing.T) {
				client := mustRegister(t, h, settings.redirect, auth)
				redirect, name, host := callbackOf(client.id)
				if redirect != settings.redirect || name != "Antigravity" || host != settings.host || !strings.HasPrefix(client.id, settings.prefix) ||
					(publicClient(client.id) != (auth == "none")) || (auth == "none" && !strings.HasPrefix(client.id, settings.publicPrefix)) {
					t.Fatalf("incorrect client binding: %s %s %s", redirect, name, host)
				}
				q := authorizeQuery(client.id, redirect, bothScopes+" "+createScope+" "+draftScope)
				page := doMCPRequest(t, h, "GET", "/authorize?"+q.Encode(), "", "")
				if page.Code != 200 || !strings.Contains(page.Body.String(), "Подключить Wimm к Antigravity?") ||
					!strings.Contains(page.Body.String(), "вернётесь на "+host+".") || strings.Contains(page.Body.String(), `name="grant"`) {
					t.Fatal("incorrect Antigravity consent page")
				}
				for _, scope := range []string{createScope, draftScope, probeScope} {
					if w := postForm(h, "/authorize?"+q.Encode(), url.Values{"owner": {testOwner}, "grant": {scope}}); w.Code != 400 {
						t.Fatalf("unexpected Antigravity grant: %s", scope)
					}
				}
				for _, other := range []string{callback, claudeCallback, antigravityCallback, antigravityRemoteCallback} {
					if other == redirect {
						continue
					}
					wrong := authorizeQuery(client.id, other, readScope)
					if w := doMCPRequest(t, h, "GET", "/authorize?"+wrong.Encode(), "", ""); w.Code != 400 {
						t.Fatalf("accepted other callback %s", other)
					}
					if status, reply := client.token(h, codeForm(consent(t, h, q), other)); status != 400 || reply.Error != "invalid_grant" {
						t.Fatalf("redeemed code at %s: %d %s", other, status, reply.Error)
					}
				}
				bad := codeForm(consent(t, h, q), redirect)
				bad.Set("code_verifier", strings.Repeat("b", 43))
				if status, reply := client.token(h, bad); status != 400 || reply.Error != "invalid_grant" {
					t.Fatal("incorrect PKCE accepted")
				}
				status, tokens := client.token(h, codeForm(consent(t, h, q), redirect))
				if status != 200 || tokens.Scope != readScope || tokens.Access == "" {
					t.Fatal("Antigravity token exchange failed")
				}
				list := doMCPRequest(t, h, "POST", "/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, "Bearer "+tokens.Access)
				if list.Code != 200 || !strings.Contains(list.Body.String(), "search_notes") || strings.Contains(list.Body.String(), "create_note") || strings.Contains(list.Body.String(), "create_task_draft") {
					t.Fatal("incorrect read-only tools")
				}
				if status, renewed := client.token(h, refreshForm(tokens.Refresh)); status != 200 || renewed.Scope != readScope {
					t.Fatal("Antigravity refresh failed")
				}
				foreign := mustRegister(t, h, redirect, auth)
				if status, reply := foreign.token(h, refreshForm(tokens.Refresh)); status != 400 || reply.Error != "invalid_grant" {
					t.Fatal("foreign refresh accepted")
				}
				incorrect := testClient{id: client.id}
				if auth == "none" {
					incorrect.secret = "wrong"
				}
				if status, reply := incorrect.token(h, refreshForm(tokens.Refresh)); status != 400 || reply.Error != "invalid_client" {
					t.Fatal("incorrect client authentication accepted")
				}
			})
		}
	}
}

func TestClientIsBoundToItsCallback(t *testing.T) {
	h := oauthRelay(t)
	chatgpt := mustRegister(t, h, callback, "client_secret_post")
	claude := mustRegister(t, h, claudeCallback, "client_secret_post")
	public := mustRegister(t, h, claudeCallback, "none")
	for _, wrong := range []url.Values{
		authorizeQuery(chatgpt.id, claudeCallback, ""),
		authorizeQuery(claude.id, callback, ""),
		authorizeQuery(public.id, callback, ""),
	} {
		if doMCPRequest(t, h, "GET", "/authorize?"+wrong.Encode(), "", "").Code != 400 ||
			postForm(h, "/authorize?"+wrong.Encode(), url.Values{"owner": {testOwner}}).Code != 400 {
			t.Fatalf("%s took another client's callback", wrong.Get("client_id"))
		}
	}
	for client, own := range map[testClient]string{chatgpt: callback, claude: claudeCallback, public: claudeCallback} {
		other := callback
		if own == callback {
			other = claudeCallback
		}
		q := authorizeQuery(client.id, own, "")
		target := consent(t, h, q)
		if !strings.HasPrefix(target.String(), own+"?") || target.Query().Get("iss") != testIssuer || target.Query().Get("state") != "state" {
			t.Fatal(target)
		}
		if code, reply := client.token(h, codeForm(target, other)); code != 400 || reply.Error != "invalid_grant" {
			t.Fatalf("%s redeemed a code with the other callback: %d %+v", client.id, code, reply)
		}
		// A code belongs to the client it was issued to, whatever redirect the other one sends.
		for _, thief := range []testClient{chatgpt, claude, public} {
			if thief == client {
				continue
			}
			for _, redirect := range []string{own, other} {
				if code, reply := thief.token(h, codeForm(consent(t, h, q), redirect)); code != 400 || reply.Error != "invalid_grant" {
					t.Fatalf("%s redeemed the code of %s: %d %+v", thief.id, client.id, code, reply)
				}
			}
		}
		if code, reply := client.token(h, codeForm(consent(t, h, q), own)); code != 200 || reply.Scope != readScope {
			t.Fatalf("%s: %d %+v", client.id, code, reply)
		}
	}
}

func TestClaudeClientAuthentication(t *testing.T) {
	h := oauthRelay(t)
	list := func(token string) int {
		return doMCPRequest(t, h, "POST", "/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, "Bearer "+token).Code
	}
	// A client with a secret, sent in the form body.
	claude := mustRegister(t, h, claudeCallback, "client_secret_post")
	q := authorizeQuery(claude.id, claudeCallback, "")
	code, tokens := claude.token(h, codeForm(consent(t, h, q), claudeCallback))
	if code != 200 || list(tokens.Access) != 200 || list(tokens.Refresh) != 401 {
		t.Fatalf("exchange %d %+v", code, tokens)
	}
	if code, renewed := claude.token(h, refreshForm(tokens.Refresh)); code != 200 || list(renewed.Access) != 200 {
		t.Fatal("refresh")
	}
	for _, secret := range []string{"", "wrong", testOwner} {
		stranger := testClient{claude.id, secret}
		if code, reply := stranger.token(h, codeForm(consent(t, h, q), claudeCallback)); code != 400 || reply.Error != "invalid_client" {
			t.Fatalf("exchange with secret %q: %d %+v", secret, code, reply)
		}
		if code, reply := stranger.token(h, refreshForm(tokens.Refresh)); code != 400 || reply.Error != "invalid_client" {
			t.Fatalf("refresh with secret %q: %d %+v", secret, code, reply)
		}
	}

	// A public client: no secret, PKCE only.
	public := mustRegister(t, h, claudeCallback, "none")
	q = authorizeQuery(public.id, claudeCallback, "")
	bad := codeForm(consent(t, h, q), claudeCallback)
	bad.Set("code_verifier", strings.Repeat("b", 43))
	if code, reply := public.token(h, bad); code != 400 || reply.Error != "invalid_grant" {
		t.Fatalf("PKCE %d %+v", code, reply)
	}
	code, tokens = public.token(h, codeForm(consent(t, h, q), claudeCallback))
	if code != 200 || list(tokens.Access) != 200 {
		t.Fatalf("public exchange %d %+v", code, tokens)
	}
	if code, renewed := public.token(h, refreshForm(tokens.Refresh)); code != 200 || list(renewed.Access) != 200 {
		t.Fatal("public refresh")
	}
	// A secret on a public id is refused, not ignored: the id alone decides how it signs in.
	a := oauth{issuer: testIssuer, key: testSigningKey}
	for _, secret := range []string{"wrong", a.sign("client", public.id)} {
		if code, reply := (testClient{public.id, secret}).token(h, refreshForm(tokens.Refresh)); code != 400 || reply.Error != "invalid_client" {
			t.Fatalf("public id with a secret: %d %+v", code, reply)
		}
	}
	// Another client cannot use a public client's refresh token.
	if code, reply := claude.token(h, refreshForm(tokens.Refresh)); code != 400 || reply.Error != "invalid_grant" {
		t.Fatalf("foreign refresh %d %+v", code, reply)
	}
	// Without the prefix an id needs its secret, as before.
	chatgpt := mustRegister(t, h, callback, "client_secret_basic")
	q = authorizeQuery(chatgpt.id, callback, "")
	if code, reply := (testClient{id: chatgpt.id}).token(h, codeForm(consent(t, h, q), callback)); code != 400 || reply.Error != "invalid_client" {
		t.Fatalf("ChatGPT without a secret: %d %+v", code, reply)
	}
}

func TestConsentPageAndOwnerGrants(t *testing.T) {
	h := oauthRelay(t)
	chatgpt := mustRegister(t, h, callback, "client_secret_post")
	claude := mustRegister(t, h, claudeCallback, "client_secret_post")
	page := func(q url.Values) string {
		w := doMCPRequest(t, h, "GET", "/authorize?"+q.Encode(), "", "")
		if w.Code != 200 {
			t.Fatalf("consent page %d", w.Code)
		}
		return w.Body.String()
	}
	for client, want := range map[testClient][2]string{
		chatgpt: {"Подключить Wimm к ChatGPT?", "вернётесь на chatgpt.com."},
		claude:  {"Подключить Wimm к Claude?", "вернётесь на claude.ai."},
	} {
		redirect, _, _ := callbackOf(client.id)
		body := page(authorizeQuery(client.id, redirect, ""))
		if !strings.Contains(body, want[0]) || !strings.Contains(body, want[1]) || strings.Contains(body, " checked") {
			t.Fatal(body)
		}
		for _, scope := range []string{createScope, draftScope, probeScope} {
			if strings.Count(body, `name="grant" value="`+scope+`">`) != 1 {
				t.Fatalf("no box for %s: %s", scope, body)
			}
		}
	}
	// Asking for a scope ticks its box in advance, except for task drafts.
	all := authorizeQuery(claude.id, claudeCallback, "notes:read tasks:test notes:create tasks:draft")
	body := page(all)
	if !strings.Contains(body, `value="notes:create" checked>`) || !strings.Contains(body, `value="tasks:test" checked>`) ||
		!strings.Contains(body, `value="tasks:draft">`) || strings.Count(body, " checked") != 2 {
		t.Fatal(body)
	}

	granted := func(q url.Values, grants ...string) string {
		code, reply := claude.token(h, codeForm(consent(t, h, q, grants...), claudeCallback))
		if code != 200 {
			t.Fatalf("exchange %d %+v", code, reply)
		}
		return reply.Scope
	}
	read := authorizeQuery(claude.id, claudeCallback, "notes:read")
	if got := granted(read, "tasks:draft"); got != "notes:read tasks:draft" {
		t.Fatalf("ticked draft box: %q", got)
	}
	if got := granted(read, "tasks:draft", "notes:create", "tasks:test"); got != "notes:read tasks:test notes:create tasks:draft" {
		t.Fatalf("all boxes: %q", got)
	}
	// What the client asked for is only an offer: nothing ticked, nothing granted.
	if got := granted(all); got != readScope {
		t.Fatalf("no boxes: %q", got)
	}
	if got := granted(authorizeQuery(claude.id, claudeCallback, "notes:read notes:create")); got != readScope {
		t.Fatalf("no boxes: %q", got)
	}
	// A link cannot tick a box: the query string is not the form.
	linked := authorizeQuery(claude.id, claudeCallback, "notes:read")
	linked.Add("grant", "tasks:draft")
	linked.Add("owner", testOwner)
	if got := granted(linked); got != readScope {
		t.Fatalf("grant taken from the query: %q", got)
	}
	if postForm(h, "/authorize?"+linked.Encode(), url.Values{}).Code != 403 {
		t.Fatal("owner code taken from the query")
	}
	for _, unknown := range []string{"tasks:run", "notes:write", "tasks:draft tasks:run"} {
		if w := postForm(h, "/authorize?"+read.Encode(), url.Values{"owner": {testOwner}, "grant": {unknown}}); w.Code != 400 || w.Header().Get("Location") != "" {
			t.Fatalf("grant %q: %d", unknown, w.Code)
		}
	}
	if w := postForm(h, "/authorize?"+read.Encode(), url.Values{"owner": {"no"}, "grant": {"tasks:draft"}}); w.Code != 403 || w.Header().Get("Location") != "" {
		t.Fatalf("owner check %d", w.Code)
	}
}

func TestTokenScopeParameter(t *testing.T) {
	h := oauthRelay(t)
	a := oauth{issuer: testIssuer, key: testSigningKey}
	claude := mustRegister(t, h, claudeCallback, "client_secret_post")
	q := authorizeQuery(claude.id, claudeCallback, "notes:read")
	const full = "notes:read notes:create tasks:draft"
	// Claude asked for reading only and may repeat that at /token; the grant is the owner's boxes.
	form := codeForm(consent(t, h, q, "notes:create", "tasks:draft"), claudeCallback)
	form.Set("scope", "notes:read")
	code, tokens := claude.token(h, form)
	if code != 200 || tokens.Scope != full || a.tokenScope("access", tokens.Access, claude.id) != full || a.tokenScope("refresh", tokens.Refresh, claude.id) != full {
		t.Fatalf("narrower scope at exchange: %d %+v", code, tokens)
	}
	for _, narrower := range []string{"notes:read", "tasks:draft notes:read", "notes:read notes:create", full} {
		refresh := refreshForm(tokens.Refresh)
		refresh.Set("scope", narrower)
		if code, renewed := claude.token(h, refresh); code != 200 || renewed.Scope != full || a.tokenScope("access", renewed.Access, claude.id) != full {
			t.Fatalf("scope %q: %d %+v", narrower, code, renewed)
		}
	}
	for _, wider := range []string{bothScopes, full + " tasks:test", "notes:read tasks:run", "tasks:draft"} {
		refresh := refreshForm(tokens.Refresh)
		refresh.Set("scope", wider)
		if code, reply := claude.token(h, refresh); code != 400 || reply.Error != "invalid_scope" || reply.Access != "" {
			t.Fatalf("scope %q: %d %+v", wider, code, reply)
		}
		form := codeForm(consent(t, h, q, "notes:create", "tasks:draft"), claudeCallback)
		form.Set("scope", wider)
		if code, reply := claude.token(h, form); code != 400 || reply.Error != "invalid_scope" || reply.Access != "" {
			t.Fatalf("scope %q at exchange: %d %+v", wider, code, reply)
		}
	}
}

func TestMetadataAndChallengeStayNarrow(t *testing.T) {
	h := oauthRelay(t)
	var metadata struct {
		Scopes  []string `json:"scopes_supported"`
		Methods []string `json:"token_endpoint_auth_methods_supported"`
	}
	const scopes = "notes:read tasks:test notes:create tasks:draft"
	for _, path := range []string{"/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-authorization-server"} {
		metadata.Scopes = nil
		w := doMCPRequest(t, h, "GET", path, "", "")
		if err := json.Unmarshal(w.Body.Bytes(), &metadata); err != nil || w.Code != 200 || strings.Join(metadata.Scopes, " ") != scopes {
			t.Fatalf("%s: %d %s", path, w.Code, w.Body.String())
		}
	}
	// Claude registers without a secret only if "none" is offered; it is not.
	if strings.Join(metadata.Methods, " ") != "client_secret_basic client_secret_post" {
		t.Fatal(metadata.Methods)
	}
	// A client that takes its scope from the challenge asks for reading only.
	w := doMCPRequest(t, h, "POST", "/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, "")
	if challenge := w.Header().Get("WWW-Authenticate"); w.Code != 401 || !strings.HasSuffix(challenge, `, scope="notes:read"`) {
		t.Fatalf("%d %s", w.Code, challenge)
	}
}

func TestGrantedScopesKeepOldTokens(t *testing.T) {
	// A token carries its scope only inside its signature: these four strings are the tokens
	// already issued, byte for byte.
	old := []string{"notes:read", "notes:read tasks:test", "notes:read notes:create", "notes:read tasks:test notes:create"}
	if len(grantedScopes) != 8 {
		t.Fatal(grantedScopes)
	}
	seen := map[string]bool{}
	for i, scope := range grantedScopes {
		if i < 4 && scope != old[i] || i >= 4 && scope != old[i-4]+" tasks:draft" || normalizeScope(scope) != scope || seen[scope] {
			t.Fatalf("%d: %q", i, scope)
		}
		seen[scope] = true
	}
	a := oauth{issuer: testIssuer, key: testSigningKey}
	for _, scope := range grantedScopes {
		token := a.issueScoped("access", "client", time.Now().Add(time.Hour), scope)
		if a.tokenScope("access", token, "") != scope || a.tokenScope("refresh", token, "") != "" {
			t.Fatalf("%q does not verify as itself", scope)
		}
	}
}
