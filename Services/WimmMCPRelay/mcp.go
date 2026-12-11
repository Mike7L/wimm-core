package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"time"
)

const (
	defaultProtocolVersion = "2025-03-26"
	maxBodyBytes           = 1 << 20 // 1 MB
)

var supportedProtocolVersions = map[string]bool{
	"2025-06-18": true,
	"2025-03-26": true,
	"2024-11-05": true,
}

// SearchArgs holds the arguments accepted by the search_notes MCP tool.
type SearchArgs struct {
	Query string `json:"query"`
	Since string `json:"since,omitempty"`
	Until string `json:"until,omitempty"`
	Limit int    `json:"limit,omitempty"`
}

// Searcher executes a note search on behalf of an MCP tool call.
// Step 2 swaps StubSearcher for an APNs-backed iPhone NSE relay.
type Searcher interface {
	SearchNotes(ctx context.Context, args SearchArgs) (string, error)
}

// StubSearcher simulates the iPhone NSE round-trip with an artificial delay
// and returns an invented fixture note for Step 1 voice verification.
type StubSearcher struct {
	Delay time.Duration
}

// SearchNotes waits for Delay (respecting ctx cancellation) and returns an invented note snippet.
func (s StubSearcher) SearchNotes(ctx context.Context, args SearchArgs) (string, error) {
	if s.Delay > 0 {
		timer := time.NewTimer(s.Delay)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}

	delayMS := s.Delay.Milliseconds()
	return fmt.Sprintf(
		"1 note(s) match %q:\n\n"+
			"[STUB-0001] 2026-12-10 14:30 · voice · Тестовая заметка для проверки связи с Викой\n"+
			"  source: stub-relay (no iPhone connected)\n"+
			"  Пароль от синего велосипедного замка — 4829; встреча в кафе \"Северный ветер\" в пятницу в 18:00.\n\n"+
			"stub_query=%q simulated_delay_ms=%d",
		args.Query,
		args.Query,
		delayMS,
	), nil
}

type jsonRPCRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type jsonRPCResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *jsonRPCError   `json:"error,omitempty"`
}

type jsonRPCError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type initializeParams struct {
	ProtocolVersion string `json:"protocolVersion"`
}

type toolsCallParams struct {
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

// NewHandler constructs the HTTP handler for the MCP relay (/healthz and /mcp).
func NewHandler(searcher Searcher, authToken string, logger *slog.Logger) http.Handler {
	if logger == nil {
		logger = slog.New(slog.NewJSONHandler(io.Discard, nil))
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", handleHealthz)

	mcpHandler := func(w http.ResponseWriter, r *http.Request) {
		handleMCP(w, r, searcher, authToken, logger)
	}
	mux.HandleFunc("/mcp", mcpHandler)
	mux.HandleFunc("/mcp/", mcpHandler)
	return mux
}

func handleHealthz(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func handleMCP(w http.ResponseWriter, r *http.Request, searcher Searcher, authToken string, logger *slog.Logger) {
	w.Header().Set("Cache-Control", "no-store")
	setCORSHeaders(w)

	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	if authToken != "" && !authorized(r.Header.Get("Authorization"), authToken) {
		w.Header().Set("WWW-Authenticate", `Bearer realm="wimm-mcp-relay"`)
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	switch r.Method {
	case http.MethodGet:
		w.Header().Set("Allow", "POST, DELETE, OPTIONS")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	case http.MethodDelete:
		w.WriteHeader(http.StatusNoContent)
		return
	case http.MethodPost:
		handleMCPPost(w, r, searcher, logger)
	default:
		w.Header().Set("Allow", "POST, DELETE, OPTIONS")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func handleMCPPost(w http.ResponseWriter, r *http.Request, searcher Searcher, logger *slog.Logger) {
	started := time.Now()
	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)

	var req jsonRPCRequest
	dec := json.NewDecoder(r.Body)
	if err := dec.Decode(&req); err != nil {
		logger.Info("mcp request", "method", "", "tool", "", "status", http.StatusBadRequest, "duration_ms", time.Since(started).Milliseconds())
		writeJSON(w, http.StatusBadRequest, jsonRPCResponse{
			JSONRPC: "2.0",
			ID:      json.RawMessage("null"),
			Error:   &jsonRPCError{Code: -32700, Message: "invalid JSON"},
		})
		return
	}

	// JSON-RPC notifications omit the id field (or send null only on parse errors).
	if len(req.ID) == 0 {
		logger.Info("mcp notification", "method", req.Method, "tool", "", "status", http.StatusAccepted, "duration_ms", time.Since(started).Milliseconds())
		w.WriteHeader(http.StatusAccepted)
		return
	}

	var (
		resp   jsonRPCResponse
		tool   string
		status = http.StatusOK
	)
	resp.JSONRPC = "2.0"
	resp.ID = req.ID

	switch req.Method {
	case "initialize":
		resp.Result = buildInitializeResult(req.Params)
	case "ping":
		resp.Result = map[string]any{}
	case "tools/list":
		resp.Result = buildToolsListResult()
	case "tools/call":
		tool, resp.Result, resp.Error = executeToolCall(r.Context(), req.Params, searcher)
	default:
		resp.Error = &jsonRPCError{
			Code:    -32601,
			Message: fmt.Sprintf("method not found: %s", req.Method),
		}
	}

	logger.Info("mcp request",
		"method", req.Method,
		"tool", tool,
		"status", status,
		"duration_ms", time.Since(started).Milliseconds(),
	)
	writeJSON(w, status, resp)
}

func buildInitializeResult(rawParams json.RawMessage) map[string]any {
	var params initializeParams
	if len(rawParams) > 0 {
		_ = json.Unmarshal(rawParams, &params)
	}
	version := defaultProtocolVersion
	if supportedProtocolVersions[params.ProtocolVersion] {
		version = params.ProtocolVersion
	}
	return map[string]any{
		"protocolVersion": version,
		"capabilities": map[string]any{
			"tools": map[string]any{
				"listChanged": false,
			},
		},
		"serverInfo": map[string]any{
			"name":    "wimm-iphone-relay",
			"version": "0.1.0",
		},
		"instructions": "Wimm personal note relay. Use search_notes with specific keywords to look up notes.",
	}
}

func buildToolsListResult() map[string]any {
	return map[string]any{
		"tools": []map[string]any{
			{
				"name":        "search_notes",
				"description": "Search the user's personal Wimm notes by keywords and optional date bounds. Returns matching note headers and short snippets.",
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"query": map[string]any{
							"type":        "string",
							"description": "Keywords to search for across notes.",
						},
						"since": map[string]any{
							"type":        "string",
							"description": "Optional start date (YYYY-MM-DD or ISO-8601).",
						},
						"until": map[string]any{
							"type":        "string",
							"description": "Optional end date (YYYY-MM-DD or ISO-8601).",
						},
						"limit": map[string]any{
							"type":        "integer",
							"description": "Maximum number of matching notes to return (default 2, max 2).",
							"minimum":     1,
							"maximum":     2,
						},
					},
					"required": []string{"query"},
				},
				"annotations": map[string]any{
					"readOnlyHint":    true,
					"destructiveHint": false,
					"openWorldHint":   false,
				},
			},
		},
	}
}

func executeToolCall(ctx context.Context, rawParams json.RawMessage, searcher Searcher) (string, any, *jsonRPCError) {
	var params toolsCallParams
	if err := json.Unmarshal(rawParams, &params); err != nil {
		return "", nil, &jsonRPCError{Code: -32602, Message: "invalid tools/call params"}
	}
	if params.Name != "search_notes" {
		return params.Name, nil, &jsonRPCError{Code: -32602, Message: fmt.Sprintf("unknown tool: %s", params.Name)}
	}

	var args SearchArgs
	if len(params.Arguments) > 0 {
		if err := json.Unmarshal(params.Arguments, &args); err != nil {
			return params.Name, nil, &jsonRPCError{Code: -32602, Message: "invalid search_notes arguments"}
		}
	}

	args.Query = strings.TrimSpace(args.Query)
	if args.Query == "" {
		return params.Name, toolResult("query must not be empty", true), nil
	}
	if searcher == nil {
		return params.Name, toolResult("search backend unavailable", true), nil
	}

	text, err := searcher.SearchNotes(ctx, args)
	if err != nil {
		if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
			return params.Name, toolResult("search cancelled or timed out", true), nil
		}
		return params.Name, toolResult(fmt.Sprintf("search failed: %v", err), true), nil
	}
	return params.Name, toolResult(text, false), nil
}

func toolResult(text string, isError bool) map[string]any {
	return map[string]any{
		"content": []map[string]any{
			{
				"type": "text",
				"text": text,
			},
		},
		"isError": isError,
	}
}

func setCORSHeaders(w http.ResponseWriter) {
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Methods", "POST, DELETE, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Authorization, Accept, MCP-Protocol-Version, Mcp-Session-Id")
}

func authorized(header, expectedToken string) bool {
	const prefix = "Bearer "
	if !strings.HasPrefix(header, prefix) {
		return false
	}
	got := strings.TrimPrefix(header, prefix)
	return subtle.ConstantTimeCompare([]byte(got), []byte(expectedToken)) == 1
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
