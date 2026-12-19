package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestTaskDraftAccessValidationAndDelivery(t *testing.T) {
	a := oauth{issuer: "https://relay.example", key: strings.Repeat("x", 40), owner: strings.Repeat("y", 40)}
	device := strings.Repeat("d", 40)
	ids := make(chan string, 4)
	var logBuf bytes.Buffer
	phone, err := phoneHandler(a.key, device, func(ctx context.Context, id string) error { ids <- id; return nil }, slog.New(slog.NewJSONHandler(&logBuf, nil)))
	if err != nil {
		t.Fatal(err)
	}
	h, err := protectMCP(phone, a.issuer, a.key, a.owner)
	if err != nil {
		t.Fatal(err)
	}
	expiry := time.Now().Add(time.Hour)
	const draftOnly = "notes:read tasks:draft"
	read := a.issue("access", "client", expiry)
	probe := a.issueScoped("access", "client", expiry, bothScopes)
	create := a.issueScoped("access", "client", expiry, bothScopes+" "+createScope)
	claude := a.issueScoped("access", claudePrefix+"CLIENT", expiry, draftOnly)
	post := func(token, body string) string {
		r := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Body.String()
	}
	// The arguments go in as written: a broken byte must reach the relay unrepaired.
	call := func(args string) string {
		return `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_task_draft","arguments":` + args + `}}`
	}
	const list = `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`
	const task = `{"text":"  Проверь калитку у сарая.\r\nИтог: одна строка в отчёте.\n "}`

	for _, token := range []string{read, probe, create} {
		if strings.Contains(post(token, list), "create_task_draft") || !strings.Contains(post(token, call(task)), "unknown tool") {
			t.Fatal("a client without tasks:draft can save a draft")
		}
	}
	tools := post(claude, list)
	if !strings.Contains(tools, "create_task_draft") || !strings.Contains(tools, "search_notes") ||
		strings.Contains(tools, "create_note") || strings.Contains(tools, "test_task") {
		t.Fatal(tools)
	}
	for _, bad := range []string{
		`{}`,
		`null`,
		`"Проверь калитку"`,
		`{"markdown":"Проверь калитку"}`,
		`{"text":"Проверь калитку","folder":"/tmp"}`,
		`{"text":"Проверь калитку","client":"chatgpt"}`,
		`{"text":42}`,
		`{"text":null}`,
		`{"text":["Проверь калитку"]}`,
		`{"text":" \n\t"}`,
		`{"text":"` + strings.Repeat("a", maxTaskDraftBytes+1) + `"}`,
		`{"text":"` + strings.Repeat("я", maxTaskDraftBytes/2+1) + `"}`,
		"{\"text\":\"Проверь кали\xffтку\"}",
		`{"text":"Проверь калитку\u0007"}`,
		`{"text":"Проверь\rкалитку"}`,
		`{"text":"Проверь калитку\u009b"}`,
		`{"text":"Проверь \u202eукнилак"}`,
		`{"text":"Проверь \u2066калитку\u2069"}`,
		`{"text":"Про\u200bверь калитку"}`,
		`{"text":"Проверь\ufeff калитку"}`,
		`{"text":"Проверь\u00adкалитку"}`,
		`{"text":"Проверь калитку\udb40\udc41"}`,
		`{"text":"Проверь калитку\ufe0e"}`,
		`{"text":"Проверь калитку\udb40\udd00"}`,
		`{"text":"Проверь\u3164калитку"}`,
		`{"text":"Проверь\u2800калитку"}`,
		`{"text":"Проверь\u2028калитку"}`,
		`{"text":"Проверь\u034fкалитку"}`,
		`{"text":"Проверь калитку.\n\n\nИ ещё одно."}`,
		`{"text":"Проверь калитку.\r\n \r\n\t\r\nИ ещё одно."}`,
		`{"text":"Проверь` + strings.Repeat(" ", maxTaskDraftBlankRun+1) + `калитку"}`,
		`{"text":"Проверь` + strings.Repeat("\u00a0", maxTaskDraftBlankRun+1) + `калитку"}`,
		`{"text":"Проверь калитку.` + strings.Repeat(`\n\u200d`, 30) + `\nИ ещё одно."}`,
		`{"text":"Проверь калитку.\n\ufe0f\n\ufe0f\nИ ещё одно."}`,
		`{"text":"Проверь` + strings.Repeat(" ", 20) + `\u200d` + strings.Repeat(" ", 20) + `калитку"}`,
	} {
		if reply := post(claude, call(bad)); !strings.Contains(reply, `"isError":true`) {
			t.Fatalf("accepted %.80s: %s", bad, reply)
		}
	}
	if len(ids) != 0 {
		t.Fatal("invalid input woke the phone")
	}
	// What the rule must let through: the emoji joiner and selector, a tab, one empty line, an indent.
	for _, good := range []string{
		"Проверь калитку 👨‍👩‍👧 и ❤️",
		"шаг 1:\tсверить\n\nшаг 2:\n" + strings.Repeat(" ", maxTaskDraftBlankRun-1) + "записать",
	} {
		raw, _ := json.Marshal(map[string]string{"text": good})
		if _, problem := taskDraftCall(context.Background(), raw); problem != "" {
			t.Fatalf("refused %q: %s", good, problem)
		}
	}

	// The client's name is the relay's: it comes from the token, never from the model.
	chatgpt := a.issueScoped("access", "CLIENT", expiry, draftOnly)
	public := a.issueScoped("access", claudePublicPrefix+"CLIENT", expiry, bothScopes+" "+createScope+" "+draftScope)
	result := make(chan string, 1)
	for token, client := range map[string]string{claude: "claude", public: "claude", chatgpt: "chatgpt"} {
		go func() { result <- post(token, call(task)) }()
		var path string
		select {
		case id := <-ids:
			path = "/req/" + id
		case <-time.After(time.Second):
			t.Fatal("no wake")
		}
		job := doMCPRequest(t, h, "GET", path, "", "Bearer "+device)
		want := `{"tool":"create_task_draft","arguments":{"text":"Проверь калитку у сарая.\nИтог: одна строка в отчёте.","client":"` + client + `"}}`
		if job.Code != 200 || strings.TrimSpace(job.Body.String()) != want {
			t.Fatal(job.Body.String())
		}
		if doMCPRequest(t, h, "POST", path+"/reply", `{"text":"{\"status\":\"draft_saved\",\"id\":\"ABC\",\"started\":false}"}`, "Bearer "+device).Code != 204 {
			t.Fatal("reply")
		}
		if saved := <-result; !strings.Contains(saved, `\"status\":\"draft_saved\"`) || !strings.Contains(saved, `"isError":false`) {
			t.Fatal(saved)
		}
	}
	// The longest draft the worker can take.
	go func() { result <- post(claude, call(`{"text":"`+strings.Repeat("я", maxTaskDraftBytes/2)+`"}`)) }()
	path := "/req/" + <-ids
	doMCPRequest(t, h, "GET", path, "", "Bearer "+device)
	doMCPRequest(t, h, "POST", path+"/reply", `{"text":"{\"status\":\"draft_saved\",\"id\":\"ABD\"}"}`, "Bearer "+device)
	if saved := <-result; !strings.Contains(saved, `"isError":false`) {
		t.Fatal(saved)
	}

	for reply, want := range map[string]string{
		"create_disabled": "Not saved: task drafts are switched off",
		"disabled":        "Not saved: the Wimm relay is switched off",
		"private_mode":    "Not saved: Wimm is in private mode",
		"save_failed":     "Save not confirmed",
	} {
		go func() { result <- post(claude, call(task)) }()
		path := "/req/" + <-ids
		doMCPRequest(t, h, "GET", path, "", "Bearer "+device)
		doMCPRequest(t, h, "POST", path+"/reply", `{"error":"`+reply+`"}`, "Bearer "+device)
		if text := <-result; !strings.Contains(text, want) || !strings.Contains(text, `"isError":true`) || strings.Contains(text, "draft_saved") {
			t.Fatal(text)
		}
	}

	logs := logBuf.String()
	for _, want := range []string{`"tool":"create_task_draft"`, `"outcome":"ok"`, `"outcome":"invalid_args"`, `"outcome":"create_disabled"`, `"outcome":"save_failed"`} {
		if !strings.Contains(logs, want) {
			t.Fatalf("no %s in the log: %s", want, logs)
		}
	}
	for _, leak := range []string{"калитк", "Проверь", "Итог", "сарая", "яяя", "aaa", "/tmp", "draft_saved", "ABC"} {
		if strings.Contains(logs, leak) {
			t.Fatalf("%q leaked to the log", leak)
		}
	}
}

func TestTaskDraftFailureNeverImpliesAStart(t *testing.T) {
	for _, err := range []error{
		errCreateDisabled, errDisabled, errPrivateMode, errUnregistered, errPhoneBusy, errPushUnavailable,
		errSaveFailed, errSearchUnavailable, errInvalidReply, context.DeadlineExceeded, context.Canceled, errors.New("other"),
	} {
		text := taskDraftFailure(err)
		if !strings.HasPrefix(text, "Not saved: ") && !strings.HasPrefix(text, "Save not confirmed: ") {
			t.Fatalf("%v: %s", err, text)
		}
		rest := strings.ToLower(strings.ReplaceAll(text, "Nothing was started.", ""))
		for _, word := range []string{"start", "launch", "running", "handed", "draft_saved"} {
			if strings.Contains(rest, word) {
				t.Fatalf("%v: %q in %s", err, word, text)
			}
		}
	}
	// A failure the phone may have half finished is never reported as a plain "not saved".
	for _, err := range []error{errSaveFailed, errInvalidReply, context.DeadlineExceeded} {
		if text := taskDraftFailure(err); !strings.HasPrefix(text, "Save not confirmed: ") || !strings.Contains(text, "Nothing was started.") {
			t.Fatalf("%v: %s", err, text)
		}
	}
}

// The relay's whole surface. No tool here starts, resumes, cancels or reads a run, whatever
// the grant; a name that is not in this list needs the owner's decision, not a longer list.
func TestNoToolStartsARun(t *testing.T) {
	known := map[string]bool{
		"search_notes": true, "recent_notes": true, "get_note": true, "document_outline": true,
		"document_section": true, "document_find": true, "document_open_items": true,
		"create_test_task": true, "get_test_task": true, "create_note": true, "create_task_draft": true,
	}
	a := oauth{issuer: "https://relay.example", key: strings.Repeat("x", 40), owner: strings.Repeat("y", 40)}
	phone, err := phoneHandler(a.key, strings.Repeat("d", 40), func(context.Context, string) error { return nil }, nil)
	if err != nil {
		t.Fatal(err)
	}
	h, err := protectMCP(phone, a.issuer, a.key, a.owner)
	if err != nil {
		t.Fatal(err)
	}
	if len(known) != 11 || len(grantedScopes) != 8 {
		t.Fatal("the fixed lists changed")
	}
	for _, scope := range grantedScopes {
		want := 7
		if hasScope(scope, probeScope) {
			want += 2
		}
		if hasScope(scope, createScope) {
			want++
		}
		if hasScope(scope, draftScope) {
			want++
		}
		for _, client := range []string{"CLIENT", claudePrefix + "CLIENT", claudePublicPrefix + "CLIENT"} {
			token := a.issueScoped("access", client, time.Now().Add(time.Hour), scope)
			w := doMCPRequest(t, h, "POST", "/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, "Bearer "+token)
			var reply struct {
				Result struct {
					Tools []struct {
						Name string `json:"name"`
					} `json:"tools"`
				} `json:"result"`
			}
			if err := json.Unmarshal(w.Body.Bytes(), &reply); err != nil || w.Code != 200 || len(reply.Result.Tools) != want {
				t.Fatalf("%q as %s: %d %s", scope, client, w.Code, w.Body.String())
			}
			seen := map[string]bool{}
			for _, tool := range reply.Result.Tools {
				if !known[tool.Name] || seen[tool.Name] {
					t.Fatalf("%q as %s lists %s", scope, client, tool.Name)
				}
				seen[tool.Name] = true
			}
		}
	}
}
