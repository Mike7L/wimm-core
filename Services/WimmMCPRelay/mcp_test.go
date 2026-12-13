package main

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func doMCPRequest(t *testing.T, h http.Handler, method, path, body, authHeader string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if authHeader != "" {
		req.Header.Set("Authorization", authHeader)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestHealthz(t *testing.T) {
	h := NewHandler(StubSearcher{}, "", nil)
	rec := doMCPRequest(t, h, http.MethodGet, "/healthz", "", "")
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	if !strings.Contains(rec.Body.String(), `"ok"`) {
		t.Fatalf("unexpected body: %s", rec.Body.String())
	}
}

func TestInitializeNotificationPingAndToolsList(t *testing.T) {
	h := NewHandler(StubSearcher{}, "", nil)

	// initialize with supported protocol version
	initBody := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`
	rec := doMCPRequest(t, h, http.MethodPost, "/mcp", initBody, "")
	if rec.Code != http.StatusOK {
		t.Fatalf("initialize expected 200, got %d", rec.Code)
	}
	var initResp struct {
		Result struct {
			ProtocolVersion string `json:"protocolVersion"`
			ServerInfo      struct {
				Name string `json:"name"`
			} `json:"serverInfo"`
			Instructions string `json:"instructions"`
		} `json:"result"`
		Error *jsonRPCError `json:"error"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &initResp); err != nil {
		t.Fatalf("decode initialize: %v", err)
	}
	if initResp.Error != nil {
		t.Fatalf("unexpected error: %+v", initResp.Error)
	}
	if initResp.Result.ProtocolVersion != "2025-06-18" {
		t.Fatalf("expected echoed protocolVersion 2025-06-18, got %s", initResp.Result.ProtocolVersion)
	}
	if initResp.Result.ServerInfo.Name != "wimm-iphone-relay" {
		t.Fatalf("unexpected server name: %s", initResp.Result.ServerInfo.Name)
	}
	if !strings.Contains(initResp.Result.Instructions, "document_find") || !strings.Contains(initResp.Result.Instructions, "recent_notes") {
		t.Fatalf("expected instructions to mention new tools, got: %s", initResp.Result.Instructions)
	}

	// initialize with unsupported protocol version falls back to defaultProtocolVersion
	initFallback := `{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}`
	recFallback := doMCPRequest(t, h, http.MethodPost, "/mcp", initFallback, "")
	if !strings.Contains(recFallback.Body.String(), `"2025-03-26"`) {
		t.Fatalf("expected fallback version 2025-03-26, got %s", recFallback.Body.String())
	}

	// notifications/initialized -> 202 Accepted
	notifRec := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","method":"notifications/initialized"}`, "")
	if notifRec.Code != http.StatusAccepted {
		t.Fatalf("notification expected 202, got %d", notifRec.Code)
	}
	if notifRec.Body.Len() != 0 {
		t.Fatalf("notification expected empty body, got %q", notifRec.Body.String())
	}

	// ping
	pingRec := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","id":3,"method":"ping"}`, "")
	if pingRec.Code != http.StatusOK {
		t.Fatalf("ping expected 200, got %d", pingRec.Code)
	}

	// tools/list
	listRec := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","id":4,"method":"tools/list"}`, "")
	if listRec.Code != http.StatusOK {
		t.Fatalf("tools/list expected 200, got %d", listRec.Code)
	}
	var listResp struct {
		Result struct {
			Tools []struct {
				Name        string `json:"name"`
				Annotations struct {
					ReadOnlyHint    bool `json:"readOnlyHint"`
					DestructiveHint bool `json:"destructiveHint"`
					OpenWorldHint   bool `json:"openWorldHint"`
				} `json:"annotations"`
				InputSchema struct {
					Required []string `json:"required"`
				} `json:"inputSchema"`
			} `json:"tools"`
		} `json:"result"`
	}
	if err := json.Unmarshal(listRec.Body.Bytes(), &listResp); err != nil {
		t.Fatalf("decode tools/list: %v", err)
	}

	expectedRequired := map[string]string{
		"search_notes":        "query",
		"recent_notes":        "",
		"get_note":            "id",
		"document_outline":    "",
		"document_section":    "sections",
		"document_find":       "queries",
		"document_open_items": "",
	}
	if len(listResp.Result.Tools) != len(expectedRequired) {
		t.Fatalf("expected %d tools, got %d: %+v", len(expectedRequired), len(listResp.Result.Tools), listResp.Result.Tools)
	}
	seen := make(map[string]bool)
	for _, tool := range listResp.Result.Tools {
		reqField, ok := expectedRequired[tool.Name]
		if !ok {
			t.Fatalf("unexpected tool: %s", tool.Name)
		}
		seen[tool.Name] = true
		if !tool.Annotations.ReadOnlyHint || tool.Annotations.DestructiveHint || tool.Annotations.OpenWorldHint {
			t.Fatalf("unexpected annotations on %s: %+v", tool.Name, tool.Annotations)
		}
		if reqField == "" {
			if len(tool.InputSchema.Required) != 0 {
				t.Fatalf("expected no required fields for %s, got %+v", tool.Name, tool.InputSchema.Required)
			}
		} else if len(tool.InputSchema.Required) != 1 || tool.InputSchema.Required[0] != reqField {
			t.Fatalf("unexpected required fields for %s: %+v", tool.Name, tool.InputSchema.Required)
		}
	}
	if len(seen) != len(expectedRequired) {
		t.Fatalf("missing tools in tools/list: %+v", seen)
	}
}

func TestToolsCallSearchNotesDelayAndPrivacyLogs(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	delay := 50 * time.Millisecond
	h := NewHandler(StubSearcher{Delay: delay}, "", logger)

	secretQuery := "секретный велосипед"
	callBody := `{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"search_notes","arguments":{"query":"` + secretQuery + `","limit":5}}}`

	start := time.Now()
	rec := doMCPRequest(t, h, http.MethodPost, "/mcp", callBody, "")
	elapsed := time.Since(start)

	if rec.Code != http.StatusOK {
		t.Fatalf("tools/call expected 200, got %d", rec.Code)
	}
	if elapsed < delay {
		t.Fatalf("expected delay >= %v, got %v", delay, elapsed)
	}

	var resp struct {
		ID     string `json:"id"`
		Result struct {
			Content []struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"content"`
			IsError bool `json:"isError"`
		} `json:"result"`
		Error *jsonRPCError `json:"error"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode tools/call: %v", err)
	}
	if resp.Error != nil || resp.Result.IsError {
		t.Fatalf("unexpected error in response: err=%+v isError=%v", resp.Error, resp.Result.IsError)
	}
	if len(resp.Result.Content) != 1 {
		t.Fatalf("expected 1 content item, got %d", len(resp.Result.Content))
	}
	text := resp.Result.Content[0].Text
	if !strings.Contains(text, "STUB-0001") || !strings.Contains(text, secretQuery) {
		t.Fatalf("unexpected stub response text: %s", text)
	}

	// Verify server logs contain outcome and reply_bytes, and never contain query text or note body text.
	logs := logBuf.String()
	if strings.Contains(logs, secretQuery) || strings.Contains(logs, "STUB-0001") || strings.Contains(logs, "4829") {
		t.Fatalf("privacy leak in logs: %s", logs)
	}
	if !strings.Contains(logs, `"method":"tools/call"`) || !strings.Contains(logs, `"tool":"search_notes"`) ||
		!strings.Contains(logs, `"outcome":"ok"`) || !strings.Contains(logs, `"reply_bytes":`) {
		t.Fatalf("expected method, tool, outcome and reply_bytes in logs, got: %s", logs)
	}
}

func TestAllToolValidationsAndNormalization(t *testing.T) {
	var seen []ToolCall
	exec := toolFunc(func(_ context.Context, call ToolCall) (string, error) {
		seen = append(seen, call)
		return "ok", nil
	})
	var logBuf bytes.Buffer
	h := NewHandler(exec, "", slog.New(slog.NewJSONHandler(&logBuf, nil)))

	validCalls := []struct {
		name string
		args string
		want string
	}{
		{"search_notes", `{"query":"  калитка  ","limit":99}`, `"limit":8`},
		{"recent_notes", `{"days":500,"limit":20}`, `"days":365`},
		{"get_note", `{"id":"  abc-123  "}`, `"id":"abc-123"`},
		{"document_outline", `{}`, `"max_depth":3`},
		{"document_section", `{"sections":["  Люди  ","Друзья"],"limit_bytes":500}`, `"limit_bytes":1000`},
		{"document_find", `{"queries":["  друзья  "],"limit_bytes":99999}`, `"limit_bytes":18000`},
		{"document_open_items", `{"offset":2}`, `"limit_bytes":14000`},
	}
	for _, tc := range validCalls {
		body := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"` + tc.name + `","arguments":` + tc.args + `}}`
		rec := doMCPRequest(t, h, http.MethodPost, "/mcp", body, "")
		if rec.Code != 200 || strings.Contains(rec.Body.String(), `"isError":true`) {
			t.Fatalf("%s failed unexpectedly: %s", tc.name, rec.Body.String())
		}
		last := seen[len(seen)-1]
		if last.Tool != tc.name || !strings.Contains(string(last.Arguments), tc.want) {
			t.Fatalf("%s normalized args = %s, want %s", tc.name, string(last.Arguments), tc.want)
		}
	}

	invalidCalls := []struct {
		name string
		args string
	}{
		{"search_notes", `{"query":"   "}`},
		{"recent_notes", `{"days":0}`},
		{"recent_notes", `{"limit":-1}`},
		{"get_note", `{"id":"   "}`},
		{"document_outline", `{"max_depth":-1}`},
		{"document_section", `{"sections":[]}`},
		{"document_section", `{"sections":["a","b"],"offset":1}`},
		{"document_find", `{"queries":["","   "]}`},
		{"document_find", `{"queries":["1","2","3","4","5","6"]}`},
		{"document_open_items", `{"offset":-5}`},
	}
	for _, tc := range invalidCalls {
		body := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"` + tc.name + `","arguments":` + tc.args + `}}`
		rec := doMCPRequest(t, h, http.MethodPost, "/mcp", body, "")
		if rec.Code != 200 || !strings.Contains(rec.Body.String(), `"isError":true`) {
			t.Fatalf("%s %s expected isError:true, got %s", tc.name, tc.args, rec.Body.String())
		}
	}
	if !strings.Contains(logBuf.String(), `"outcome":"invalid_args"`) {
		t.Fatalf("expected invalid_args outcome in logs, got %s", logBuf.String())
	}
}

type toolFunc func(context.Context, ToolCall) (string, error)

func (f toolFunc) CallTool(ctx context.Context, call ToolCall) (string, error) {
	return f(ctx, call)
}

func TestStubSearcherContextCancellation(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()

	start := time.Now()
	_, err := StubSearcher{Delay: 2 * time.Second}.CallTool(ctx, ToolCall{Tool: "search_notes", Arguments: json.RawMessage(`{"query":"test"}`)})
	elapsed := time.Since(start)
	if err == nil {
		t.Fatalf("expected context error, got nil")
	}
	if elapsed > 300*time.Millisecond {
		t.Fatalf("expected prompt cancellation, took %v", elapsed)
	}
}

func TestErrorsAndHTTPMethods(t *testing.T) {
	h := NewHandler(StubSearcher{}, "", nil)

	// Empty query -> tool isError: true
	emptyRec := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_notes","arguments":{"query":"   "}}}`, "")
	if emptyRec.Code != http.StatusOK || !strings.Contains(emptyRec.Body.String(), `"isError":true`) {
		t.Fatalf("expected tool error for empty query, got %d %s", emptyRec.Code, emptyRec.Body.String())
	}

	// Unknown tool -> -32602
	unknownToolRec := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"delete_all","arguments":{}}}`, "")
	if !strings.Contains(unknownToolRec.Body.String(), `"code":-32602`) {
		t.Fatalf("expected -32602 for unknown tool, got %s", unknownToolRec.Body.String())
	}

	// Unknown method -> -32601
	unknownMethodRec := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","id":3,"method":"resources/list"}`, "")
	if !strings.Contains(unknownMethodRec.Body.String(), `"code":-32601`) {
		t.Fatalf("expected -32601 for unknown method, got %s", unknownMethodRec.Body.String())
	}

	// Invalid JSON -> -32700
	badJSONRec := doMCPRequest(t, h, http.MethodPost, "/mcp", `{not json`, "")
	if badJSONRec.Code != http.StatusBadRequest || !strings.Contains(badJSONRec.Body.String(), `"code":-32700`) {
		t.Fatalf("expected 400 and -32700 for invalid json, got %d %s", badJSONRec.Code, badJSONRec.Body.String())
	}

	// GET /mcp -> 405
	getRec := doMCPRequest(t, h, http.MethodGet, "/mcp", "", "")
	if getRec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("GET /mcp expected 405, got %d", getRec.Code)
	}

	// DELETE /mcp -> 204
	delRec := doMCPRequest(t, h, http.MethodDelete, "/mcp", "", "")
	if delRec.Code != http.StatusNoContent {
		t.Fatalf("DELETE /mcp expected 204, got %d", delRec.Code)
	}

	// OPTIONS /mcp -> 204 with CORS
	optRec := doMCPRequest(t, h, http.MethodOptions, "/mcp", "", "")
	if optRec.Code != http.StatusNoContent {
		t.Fatalf("OPTIONS /mcp expected 204, got %d", optRec.Code)
	}
	if optRec.Header().Get("Access-Control-Allow-Origin") != "*" {
		t.Fatalf("missing CORS allow-origin header")
	}
}

func TestBearerAuth(t *testing.T) {
	h := NewHandler(StubSearcher{}, "secret-token-123", nil)

	missing := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","id":1,"method":"ping"}`, "")
	if missing.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 when missing auth, got %d", missing.Code)
	}

	wrong := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","id":1,"method":"ping"}`, "Bearer wrong")
	if wrong.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 when wrong auth, got %d", wrong.Code)
	}

	valid := doMCPRequest(t, h, http.MethodPost, "/mcp", `{"jsonrpc":"2.0","id":1,"method":"ping"}`, "Bearer secret-token-123")
	if valid.Code != http.StatusOK {
		t.Fatalf("expected 200 when valid auth, got %d", valid.Code)
	}
}
