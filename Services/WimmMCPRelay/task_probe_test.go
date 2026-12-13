package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestPhoneProbeAccessAndDelivery(t *testing.T) {
	a := oauth{issuer: "https://relay.example", key: strings.Repeat("x", 40), owner: strings.Repeat("y", 40)}
	device := strings.Repeat("d", 40)
	ids := make(chan string, 2)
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
	test := a.issueScoped("access", "client", expiry, bothScopes)
	post := func(token, body string) string {
		r := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Body.String()
	}
	const list = `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`
	const create = `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_test_task","arguments":{"fixture":"ping"}}}`
	if strings.Contains(post(read, list), "test_task") || !strings.Contains(post(read, create), `"error"`) {
		t.Fatal("read client can access test")
	}
	tools := post(test, list)
	if !strings.Contains(tools, `"readOnlyHint":false`) || !strings.Contains(tools, "get_test_task") || !strings.Contains(tools, "search_notes") {
		t.Fatal(tools)
	}
	bad := strings.Replace(create, `"ping"`, `"ping","text":"private"`, 1)
	if !strings.Contains(post(test, bad), `"isError":true`) || len(ids) != 0 {
		t.Fatal("bad input reached phone")
	}
	for _, body := range []string{create, strings.NewReplacer("create_test_task", "get_test_task", `"fixture":"ping"`, `"id":123456`).Replace(create)} {
		result := make(chan string, 1)
		go func() { result <- post(test, body) }()
		var path string
		select {
		case id := <-ids:
			path = "/req/" + id
		case <-time.After(time.Second):
			t.Fatal("no wake")
		}
		job := doMCPRequest(t, h, "GET", path, "", "Bearer "+device)
		if job.Code != 200 || (!strings.Contains(job.Body.String(), "ping") && !strings.Contains(job.Body.String(), "123456")) {
			t.Fatal(job.Body.String())
		}
		if doMCPRequest(t, h, "POST", path+"/reply", `{"text":"fixture-response"}`, "Bearer "+device).Code != 204 {
			t.Fatal("fixture reply")
		}
		if !strings.Contains(<-result, "fixture-response") {
			t.Fatal("missing response")
		}
	}
}
