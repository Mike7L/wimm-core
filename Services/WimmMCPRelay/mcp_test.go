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
	if len(listResp.Result.Tools) != 1 || listResp.Result.Tools[0].Name != "search_notes" {
		t.Fatalf("unexpected tools list: %+v", listResp.Result.Tools)
	}
	tool := listResp.Result.Tools[0]
	if !tool.Annotations.ReadOnlyHint || tool.Annotations.DestructiveHint || tool.Annotations.OpenWorldHint {
		t.Fatalf("unexpected annotations: %+v", tool.Annotations)
	}
	if len(tool.InputSchema.Required) != 1 || tool.InputSchema.Required[0] != "query" {
		t.Fatalf("unexpected required fields: %+v", tool.InputSchema.Required)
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

	// Verify server logs never contain query text or note body text.
	logs := logBuf.String()
	if strings.Contains(logs, secretQuery) || strings.Contains(logs, "STUB-0001") || strings.Contains(logs, "4829") {
		t.Fatalf("privacy leak in logs: %s", logs)
	}
	if !strings.Contains(logs, `"method":"tools/call"`) || !strings.Contains(logs, `"tool":"search_notes"`) {
		t.Fatalf("expected method and tool metadata in logs, got: %s", logs)
	}
}

func TestStubSearcherContextCancellation(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()

	start := time.Now()
	_, err := StubSearcher{Delay: 2 * time.Second}.SearchNotes(ctx, SearchArgs{Query: "test"})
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
