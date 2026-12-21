package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"html"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Personal relay: a single owner and fixed redirects for ChatGPT, Claude and
// the two Antigravity surfaces. No general redirect or dynamic metadata fetching.
const callback = "https://chatgpt.com/connector_platform_oauth_redirect"
const claudeCallback = "https://claude.ai/api/mcp/auth_callback"
const antigravityCallback = "https://antigravity.google/oauth-callback"
const antigravityRemoteCallback = "https://antigravity.google.com/oauth/callback"

// Registrations are not stored: the client id itself says which redirect it belongs to.
// rand.Text is upper-case base32, so an id without the prefix can never start with it.
const claudePrefix = "claude-"
const antigravityPrefix = "antigravity-"
const antigravityRemotePrefix = "antigravity-remote-"

// Clients registered without a secret (PKCE only).
const claudePublicPrefix = "claude-pub-"
const antigravityPublicPrefix = "antigravity-pub-"
const antigravityRemotePublicPrefix = "antigravity-remote-pub-"

func publicClient(client string) bool {
	return strings.HasPrefix(client, claudePublicPrefix) ||
		strings.HasPrefix(client, antigravityPublicPrefix) || strings.HasPrefix(client, antigravityRemotePublicPrefix)
}

func antigravityClient(client string) bool {
	return strings.HasPrefix(client, antigravityPrefix)
}

func callbackOf(client string) (redirect, name, host string) {
	switch {
	case strings.HasPrefix(client, claudePrefix):
		return claudeCallback, "Claude", "claude.ai"
	case strings.HasPrefix(client, antigravityRemotePrefix):
		return antigravityRemoteCallback, "Antigravity", "antigravity.google.com"
	case antigravityClient(client):
		return antigravityCallback, "Antigravity", "antigravity.google"
	default:
		return callback, "ChatGPT", "chatgpt.com"
	}
}

const readScope = "notes:read"

const probeScope = "tasks:test"
const bothScopes = readScope + " " + probeScope

// Writing a note is its own grant: a read client never gains it by refresh.
const createScope = "notes:create"

// Saving a task draft is its own grant too. It never starts anything.
const draftScope = "tasks:draft"

type probeAccess struct{}
type createAccess struct{}
type draftAccess struct{}

// Client name, read from the token's client id.
type clientName struct{}

// Every grant includes reading; the rest is listed in this fixed order. A token names its scope
// only through its signature, so the first four strings must never change.
var grantedScopes = func() []string {
	scopes := []string{readScope, bothScopes, readScope + " " + createScope, bothScopes + " " + createScope}
	for _, scope := range scopes[:4] {
		scopes = append(scopes, scope+" "+draftScope)
	}
	return scopes
}()

func normalizeScope(raw string) string {
	fields := strings.Fields(raw)
	if len(fields) == 0 {
		return readScope
	}
	var read, probe, create, draft bool
	for _, field := range fields {
		switch field {
		case readScope:
			read = true
		case probeScope:
			probe = true
		case createScope:
			create = true
		case draftScope:
			draft = true
		default:
			return ""
		}
	}
	if !read {
		return ""
	}
	scope := readScope
	if probe {
		scope += " " + probeScope
	}
	if create {
		scope += " " + createScope
	}
	if draft {
		scope += " " + draftScope
	}
	return scope
}

func hasScope(granted, scope string) bool {
	for _, field := range strings.Fields(granted) {
		if field == scope {
			return true
		}
	}
	return false
}

type grant struct {
	scope             string
	client, challenge string
	expires           time.Time
}
type oauth struct {
	issuer, key, owner string
	mu                 sync.Mutex
	codes              map[string]grant
}

func (a *oauth) sign(parts ...string) string {
	h := hmac.New(sha256.New, []byte(a.key))
	h.Write([]byte(a.issuer))
	for _, part := range parts {
		h.Write([]byte(":" + strconv.Itoa(len(part)) + ":"))
		h.Write([]byte(part))
	}
	return base64.RawURLEncoding.EncodeToString(h.Sum(nil))
}

func (a *oauth) issue(kind, client string, expiry time.Time) string {
	return a.issueScoped(kind, client, expiry, readScope)
}
func (a *oauth) issueScoped(kind, client string, expiry time.Time, scope string) string {
	payload := client + "." + strconv.FormatInt(expiry.Unix(), 10) + "." + rand.Text()
	return payload + "." + a.sign(kind, scope, payload)
}
func (a *oauth) tokenScope(kind, token, client string) string {
	p := strings.Split(token, ".")
	if len(p) != 4 || (client != "" && p[0] != client) {
		return ""
	}
	exp, err := strconv.ParseInt(p[1], 10, 64)
	if err == nil && exp > time.Now().Unix() {
		for _, scope := range grantedScopes {
			if hmac.Equal([]byte(p[3]), []byte(a.sign(kind, scope, strings.Join(p[:3], ".")))) {
				return scope
			}
		}
	}
	return ""
}

func protectMCP(next http.Handler, issuer, key, owner string) (http.Handler, error) {
	u, err := url.Parse(issuer)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || issuer != "https://"+u.Host || len(key) < 32 || len(owner) < 32 || key == owner {
		return nil, errors.New("invalid OAuth configuration")
	}
	a := &oauth{issuer: issuer, key: key, owner: owner, codes: make(map[string]grant)}
	mux := http.NewServeMux()
	metadata := func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, 200, map[string]any{"resource": issuer + "/mcp", "authorization_servers": []string{issuer}, "scopes_supported": []string{readScope, probeScope, createScope, draftScope}})
	}
	mux.HandleFunc("GET /.well-known/oauth-protected-resource", metadata)
	mux.HandleFunc("GET /.well-known/oauth-protected-resource/mcp", metadata)
	mux.HandleFunc("GET /.well-known/oauth-authorization-server", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, 200, map[string]any{
			"issuer": issuer, "authorization_endpoint": issuer + "/authorize", "token_endpoint": issuer + "/token", "registration_endpoint": issuer + "/register",
			"response_types_supported": []string{"code"}, "grant_types_supported": []string{"authorization_code", "refresh_token"},
			"token_endpoint_auth_methods_supported":          []string{"client_secret_basic", "client_secret_post"},
			"authorization_response_iss_parameter_supported": true, "code_challenge_methods_supported": []string{"S256"}, "scopes_supported": []string{readScope, probeScope, createScope, draftScope},
		})
	})
	mux.HandleFunc("POST /register", a.register)
	mux.HandleFunc("/authorize", a.authorize)
	mux.HandleFunc("POST /token", a.token)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		// Only the exact MCP path may receive an internally authenticated request.
		if r.URL.Path == "/mcp" || r.URL.Path == "/mcp/" {
			hdr := r.Header.Get("Authorization")
			token := strings.TrimPrefix(hdr, "Bearer ")
			scope := a.tokenScope("access", token, "")
			if !strings.HasPrefix(hdr, "Bearer ") || scope == "" {
				w.Header().Set("WWW-Authenticate", `Bearer resource_metadata="`+issuer+`/.well-known/oauth-protected-resource/mcp", scope="notes:read"`)
				writeJSON(w, 401, map[string]string{"error": "unauthorized"})
				return
			}
			if hasScope(scope, probeScope) {
				r = r.WithContext(context.WithValue(r.Context(), probeAccess{}, true))
			}
			if hasScope(scope, createScope) {
				r = r.WithContext(context.WithValue(r.Context(), createAccess{}, true))
			}
			if hasScope(scope, draftScope) {
				r = r.WithContext(context.WithValue(r.Context(), draftAccess{}, true))
			}
			client, _, _ := strings.Cut(token, ".")
			_, name, _ := callbackOf(client)
			r = r.WithContext(context.WithValue(r.Context(), clientName{}, strings.ToLower(name)))
			r.Header.Set("Authorization", "Bearer "+key)
		}
		next.ServeHTTP(w, r)
	})
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "same-origin")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'; base-uri 'none'")
		maxBody := int64(16384)
		if strings.HasPrefix(r.URL.Path, "/req/") {
			maxBody = 49152
		} else if strings.HasPrefix(r.URL.Path, "/mcp") {
			// A create_note call carries the whole note; its own limit is maxCreateJobBytes.
			maxBody = 2 * maxCreateJobBytes
		}
		r.Body = http.MaxBytesReader(w, r.Body, maxBody)
		mux.ServeHTTP(w, r)
	}), nil
}

func (a *oauth) register(w http.ResponseWriter, r *http.Request) {
	var request struct {
		Redirects []string `json:"redirect_uris"`
		Auth      string   `json:"token_endpoint_auth_method"`
		Scope     string   `json:"scope"`
	}
	if json.NewDecoder(r.Body).Decode(&request) != nil || len(request.Redirects) != 1 {
		writeJSON(w, 400, map[string]string{"error": "invalid_redirect_uri"})
		return
	}
	var prefix, publicPrefix string
	switch request.Redirects[0] {
	case callback:
	case claudeCallback:
		prefix, publicPrefix = claudePrefix, claudePublicPrefix
	case antigravityCallback:
		prefix, publicPrefix = antigravityPrefix, antigravityPublicPrefix
	case antigravityRemoteCallback:
		prefix, publicPrefix = antigravityRemotePrefix, antigravityRemotePublicPrefix
	default:
		writeJSON(w, 400, map[string]string{"error": "invalid_redirect_uri"})
		return
	}
	if request.Auth == "" {
		request.Auth = "client_secret_basic"
	}
	public := request.Auth == "none" && publicPrefix != ""
	if !public && request.Auth != "client_secret_basic" && request.Auth != "client_secret_post" {
		writeJSON(w, 400, map[string]string{"error": "invalid_client_metadata"})
		return
	}
	scope := normalizeScope(request.Scope)
	if scope == "" {
		writeJSON(w, 400, map[string]string{"error": "invalid_scope"})
		return
	}
	if public {
		prefix = publicPrefix
	}
	client := prefix + rand.Text()
	if antigravityClient(client) {
		scope = readScope
	}
	reply := map[string]any{"client_id": client, "redirect_uris": request.Redirects, "token_endpoint_auth_method": request.Auth, "grant_types": []string{"authorization_code", "refresh_token"}, "response_types": []string{"code"}, "scope": scope}
	if !public {
		reply["client_secret"] = a.sign("client", client)
		reply["client_secret_expires_at"] = 0
	}
	writeJSON(w, 201, reply)
}

func (a *oauth) authorize(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	client, challenge := q.Get("client_id"), q.Get("code_challenge")
	redirect, name, host := callbackOf(client)
	digest, err := base64.RawURLEncoding.DecodeString(challenge)
	if err != nil || len(digest) != 32 || q.Get("code_challenge_method") != "S256" || q.Get("redirect_uri") != redirect ||
		q.Get("resource") != a.issuer+"/mcp" || q.Get("response_type") != "code" || q.Get("state") == "" ||
		normalizeScope(q.Get("scope")) == "" || client == "" || len(client) > 100 || strings.Contains(client, ".") {
		http.Error(w, "Invalid authorization request", 400)
		return
	}
	if r.Method == "GET" {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		requested := normalizeScope(q.Get("scope"))
		writeNotice := `<p>Для заметок и черновиков нужен ещё свой переключатель в Wimm на iPhone.</p>`
		if antigravityClient(client) {
			writeNotice = ""
		}
		// The owner picks the write grants here. A box is ticked in advance only when the client
		// asked for that scope, and the draft box never is.
		box := func(scope, text string, offered bool) string {
			if antigravityClient(client) {
				return ""
			}
			checked := ""
			if offered && hasScope(requested, scope) {
				checked = " checked"
			}
			return `<p><label><input type="checkbox" name="grant" value="` + scope + `"` + checked + `> ` + text + `</label></p>`
		}
		w.Write([]byte(`<!DOCTYPE html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Wimm</title>` +
			`<h2>Подключить Wimm к ` + html.EscapeString(name) + `?</h2><p>После подтверждения вы вернётесь на ` + html.EscapeString(host) + `.</p>` +
			`<p>Разрешить чтение заметок и личного документа Wimm на iPhone без подтверждения каждого запроса.</p><form method="post">` +
			box(createScope, "Сохранять новые текстовые заметки в библиотеку на iPhone по вашей просьбе. Существующие заметки не изменяются.", true) +
			box(draftScope, "Сохранять черновики поручений. Черновик ничего не запускает: запуск только вашей кнопкой «Запустить» в Wimm Studio.", false) +
			box(probeScope, "Создание и чтение временных тестовых поручений «Проверить связь». Они не запускают исполнителя и не изменяют заметки.", true) +
			writeNotice +
			`<label>Код владельца Wimm <input name="owner" type="password" required autocomplete="off"></label> <button>Разрешить</button></form></html>`))
		return
	}
	if r.Method != "POST" || r.Header.Get("Origin") != a.issuer || !hmac.Equal([]byte(r.PostFormValue("owner")), []byte(a.owner)) {
		http.Error(w, "Access denied", 403)
		return
	}
	// The grant is what the owner ticked, read from the form body only: a link can prefill the
	// query, never the boxes.
	granted := normalizeScope(readScope + " " + strings.Join(r.PostForm["grant"], " "))
	if granted == "" || (antigravityClient(client) && granted != readScope) {
		http.Error(w, "Invalid authorization request", 400)
		return
	}
	code := rand.Text()
	a.mu.Lock()
	for k, g := range a.codes {
		if time.Now().After(g.expires) {
			delete(a.codes, k)
		}
	}
	a.codes[code] = grant{granted, client, challenge, time.Now().Add(2 * time.Minute)}
	a.mu.Unlock()
	values := url.Values{"code": {code}, "state": {q.Get("state")}, "iss": {a.issuer}}
	http.Redirect(w, r, redirect+"?"+values.Encode(), http.StatusSeeOther)
}

func (a *oauth) token(w http.ResponseWriter, r *http.Request) {
	fail := func(msg string) { writeJSON(w, 400, map[string]string{"error": msg}) }
	id, secret, basic := r.BasicAuth()
	if !basic {
		id = r.PostFormValue("client_id")
		secret = r.PostFormValue("client_secret")
	}
	// Public clients have no secret and must send none; every other id needs its own.
	if public := publicClient(id); id == "" || (public && secret != "") ||
		(!public && !hmac.Equal([]byte(secret), []byte(a.sign("client", id)))) {
		fail("invalid_client")
		return
	}
	redirect, _, _ := callbackOf(id)
	resource := r.PostFormValue("resource")
	if resource != "" && resource != a.issuer+"/mcp" {
		fail("invalid_target")
		return
	}
	var scope string
	reply := map[string]any{"token_type": "Bearer", "expires_in": 3600}
	switch r.PostFormValue("grant_type") {
	case "authorization_code":
		code := r.PostFormValue("code")
		a.mu.Lock()
		g, ok := a.codes[code]
		delete(a.codes, code)
		a.mu.Unlock()
		verifier := r.PostFormValue("code_verifier")
		digest := sha256.Sum256([]byte(verifier))
		if !ok || resource == "" || len(verifier) < 43 || len(verifier) > 128 || g.client != id || time.Now().After(g.expires) ||
			r.PostFormValue("redirect_uri") != redirect || base64.RawURLEncoding.EncodeToString(digest[:]) != g.challenge {
			fail("invalid_grant")
			return
		}
		scope = g.scope
		reply["refresh_token"] = a.issueScoped("refresh", id, time.Now().Add(30*24*time.Hour), scope)
	case "refresh_token":
		scope = a.tokenScope("refresh", r.PostFormValue("refresh_token"), id)
		if scope == "" {
			fail("invalid_grant")
			return
		}
	default:
		fail("unsupported_grant_type")
		return
	}
	// A client may name fewer scopes than its grant; the token still carries the whole grant.
	if requested := r.PostFormValue("scope"); requested != "" {
		narrowed := normalizeScope(requested)
		for _, field := range strings.Fields(narrowed) {
			if !hasScope(scope, field) {
				narrowed = ""
			}
		}
		if narrowed == "" {
			fail("invalid_scope")
			return
		}
	}
	reply["scope"] = scope
	reply["access_token"] = a.issueScoped("access", id, time.Now().Add(time.Hour), scope)
	writeJSON(w, 200, reply)
}
