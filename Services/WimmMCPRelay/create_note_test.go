package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestCreateNoteAccessValidationAndDelivery(t *testing.T) {
	a := oauth{issuer: "https://relay.example", key: strings.Repeat("x", 40), owner: strings.Repeat("y", 40)}
	device := strings.Repeat("d", 40)
	ids := make(chan string, 4)
	phone, err := phoneHandler(a.key, device, func(ctx context.Context, id string) error { ids <- id; return nil }, nil)
	if err != nil {
		t.Fatal(err)
	}
	h, err := protectMCP(phone, a.issuer, a.key, a.owner)
	if err != nil {
		t.Fatal(err)
	}
	expiry := time.Now().Add(time.Hour)
	read := a.issue("access", "client", expiry)
	probe := a.issueScoped("access", "client", expiry, bothScopes)
	write := a.issueScoped("access", "client", expiry, normalizeScope("notes:create notes:read"))
	post := func(token, body string) string {
		r := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Body.String()
	}
	call := func(args any) string {
		data, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 2, "method": "tools/call",
			"params": map[string]any{"name": "create_note", "arguments": args}})
		return string(data)
	}
	const list = `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`
	// About 100 KB: a long conversation must fit in one note.
	note := map[string]string{"title": "Калитка", "markdown": strings.Repeat("У зелёной калитки семь ступеней.\n", 1800)}

	for _, token := range []string{read, probe} {
		if strings.Contains(post(token, list), "create_note") || !strings.Contains(post(token, call(note)), "unknown tool") {
			t.Fatal("a client without notes:create can save")
		}
	}
	tools := post(write, list)
	if !strings.Contains(tools, "create_note") || !strings.Contains(tools, "search_notes") || strings.Contains(tools, "test_task") {
		t.Fatal(tools)
	}
	for _, bad := range []any{
		map[string]string{"title": " ", "markdown": "text"},
		map[string]string{"title": "T", "markdown": " \n"},
		map[string]string{"title": strings.Repeat("т", 101), "markdown": "text"},
		map[string]string{"title": "T", "markdown": "text", "confirmed": "true"},
		map[string]string{"title": "T", "markdown": strings.Repeat("я", 130000)},
	} {
		if !strings.Contains(post(write, call(bad)), `"isError":true`) {
			t.Fatalf("accepted %v", bad)
		}
	}
	if len(ids) != 0 {
		t.Fatal("invalid input woke the phone")
	}

	result := make(chan string, 1)
	go func() { result <- post(write, call(note)) }()
	var path string
	select {
	case id := <-ids:
		path = "/req/" + id
	case <-time.After(time.Second):
		t.Fatal("no wake")
	}
	job := doMCPRequest(t, h, "GET", path, "", "Bearer "+device)
	var fetched struct {
		Tool      string
		Arguments CreateNoteArgs
	}
	if job.Code != 200 || job.Body.Len() > 262144 || json.Unmarshal(job.Body.Bytes(), &fetched) != nil ||
		fetched.Tool != "create_note" || fetched.Arguments.Markdown != note["markdown"] {
		t.Fatal(job.Body.String())
	}
	if doMCPRequest(t, h, "POST", path+"/reply", `{"text":"{\"status\":\"saved\",\"id\":\"ABC\"}"}`, "Bearer "+device).Code != 204 {
		t.Fatal("reply")
	}
	if saved := <-result; !strings.Contains(saved, `\"status\":\"saved\"`) || !strings.Contains(saved, `"isError":false`) {
		t.Fatal(saved)
	}

	for reply, want := range map[string]string{"create_disabled": "Not saved: saving notes is switched off", "save_failed": "Save not confirmed"} {
		go func() { result <- post(write, call(note)) }()
		path = "/req/" + <-ids
		doMCPRequest(t, h, "GET", path, "", "Bearer "+device)
		doMCPRequest(t, h, "POST", path+"/reply", `{"error":"`+reply+`"}`, "Bearer "+device)
		if text := <-result; !strings.Contains(text, want) || !strings.Contains(text, `"isError":true`) || strings.Contains(text, "saved\"") {
			t.Fatal(text)
		}
	}
}

func TestScopesAreExactSets(t *testing.T) {
	for raw, want := range map[string]string{
		"":                                   readScope,
		"notes:read":                         readScope,
		"tasks:test notes:read":              bothScopes,
		"notes:create notes:read":            "notes:read notes:create",
		"notes:read notes:create tasks:test": "notes:read tasks:test notes:create",
		"notes:create":                       "",
		"tasks:test":                         "",
		"notes:read notes:write":             "",

		"tasks:draft notes:read":                         "notes:read tasks:draft",
		"tasks:draft tasks:test notes:read":              "notes:read tasks:test tasks:draft",
		"tasks:draft notes:create notes:read":            "notes:read notes:create tasks:draft",
		"tasks:draft notes:create tasks:test notes:read": "notes:read tasks:test notes:create tasks:draft",
		"tasks:draft": "",
	} {
		if got := normalizeScope(raw); got != want {
			t.Fatalf("%q: %q", raw, got)
		}
	}
	a := oauth{issuer: "https://relay.example", key: strings.Repeat("x", 40)}
	token := a.issueScoped("refresh", "client", time.Now().Add(time.Hour), readScope)
	if a.tokenScope("refresh", token, "client") != readScope {
		t.Fatal("a read grant changed scope")
	}
}
