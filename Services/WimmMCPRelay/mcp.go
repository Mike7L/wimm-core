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

// ToolCall holds a validated MCP tool invocation sent to a backend executor (stub or iPhone relay).
type ToolCall struct {
	Tool      string          `json:"tool"`
	Arguments json.RawMessage `json:"arguments"`
}

// SearchArgs holds the arguments accepted by the search_notes MCP tool.
type SearchArgs struct {
	Query string `json:"query"`
	Since string `json:"since,omitempty"`
	Until string `json:"until,omitempty"`
	Limit int    `json:"limit,omitempty"`
}

// RecentArgs holds the arguments accepted by the recent_notes MCP tool.
type RecentArgs struct {
	Days  *int   `json:"days,omitempty"`
	Since string `json:"since,omitempty"`
	Until string `json:"until,omitempty"`
	Limit int    `json:"limit,omitempty"`
}

// GetNoteArgs holds the arguments accepted by the get_note MCP tool.
type GetNoteArgs struct {
	ID string `json:"id"`
}

// DocumentOutlineArgs holds the arguments accepted by the document_outline MCP tool.
type DocumentOutlineArgs struct {
	MaxDepth int `json:"max_depth,omitempty"`
	Offset   int `json:"offset,omitempty"`
}

// DocumentSectionArgs holds the arguments accepted by the document_section MCP tool.
type DocumentSectionArgs struct {
	Sections   []string `json:"sections"`
	Offset     int      `json:"offset,omitempty"`
	LimitBytes int      `json:"limit_bytes,omitempty"`
}

// DocumentFindArgs holds the arguments accepted by the document_find MCP tool.
type DocumentFindArgs struct {
	Queries    []string `json:"queries"`
	LimitBytes int      `json:"limit_bytes,omitempty"`
}

// DocumentOpenItemsArgs holds the arguments accepted by the document_open_items MCP tool.
type DocumentOpenItemsArgs struct {
	Offset     int `json:"offset,omitempty"`
	LimitBytes int `json:"limit_bytes,omitempty"`
}

// ToolExecutor executes a validated MCP tool call.
type ToolExecutor interface {
	CallTool(ctx context.Context, call ToolCall) (string, error)
}

// StubSearcher simulates the iPhone NSE round-trip with an artificial delay
// and returns an invented fixture note for Step 1 voice verification.
type StubSearcher struct {
	Delay time.Duration
}

// CallTool waits for Delay (respecting ctx cancellation) and returns an invented fixture reply.
func (s StubSearcher) CallTool(ctx context.Context, call ToolCall) (string, error) {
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
	switch call.Tool {
	case "search_notes":
		var args SearchArgs
		_ = json.Unmarshal(call.Arguments, &args)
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
	case "recent_notes":
		return "[STUB-0001] 2026-12-10 14:30 · Пароль от синего велосипедного замка — 4829; встреча в кафе \"Северный ветер\" в пятницу в 18:00.", nil
	case "get_note":
		return "[STUB-0001] 2026-12-10 14:30 · Тестовая заметка для проверки связи с Викой. Пароль от синего велосипедного замка — 4829.", nil
	case "document_outline":
		return `{"version":"stub0001","headings":[{"id":"b1","title":"## Люди и друзья","depth":2,"bytes":120}],"total":1,"next_offset":null}`, nil
	case "document_section":
		return `{"version":"stub0001","sections":[{"query":"b1","read":{"status":"complete","blocks":[{"id":"b1","section":"Люди и друзья","text":"[STUB-0001] Тестовый раздел документа."}]}}],"not_read":[]}`, nil
	case "document_find":
		return `{"version":"stub0001","blocks":[{"id":"b2","section":"Люди и друзья","text":"[STUB-0001] Тестовая запись из документа."}],"reports":[{"query":"test","status":"found","omitted_for_budget":[],"unmatched_terms":[]}]}`, nil
	case "document_open_items":
		return `{"version":"stub0001","items":[{"number":1,"id":"b3","text":"[STUB-0001] **[D12]** Тестовое открытое дело."}],"total":1,"next_offset":null}`, nil
	default:
		return "", fmt.Errorf("unknown tool: %s", call.Tool)
	}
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
func NewHandler(executor ToolExecutor, authToken string, logger *slog.Logger) http.Handler {
	if logger == nil {
		logger = slog.New(slog.NewJSONHandler(io.Discard, nil))
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", handleHealthz)

	mcpHandler := func(w http.ResponseWriter, r *http.Request) {
		handleMCP(w, r, executor, authToken, logger)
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

func handleMCP(w http.ResponseWriter, r *http.Request, executor ToolExecutor, authToken string, logger *slog.Logger) {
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
		handleMCPPost(w, r, executor, logger)
	default:
		w.Header().Set("Allow", "POST, DELETE, OPTIONS")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func handleMCPPost(w http.ResponseWriter, r *http.Request, executor ToolExecutor, logger *slog.Logger) {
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
		resp       jsonRPCResponse
		tool       string
		outcome    string
		replyBytes int
		status     = http.StatusOK
	)
	resp.JSONRPC = "2.0"
	resp.ID = req.ID

	switch req.Method {
	case "initialize":
		resp.Result = buildInitializeResult(req.Params)
	case "ping":
		resp.Result = map[string]any{}
	case "tools/list":
		list := buildToolsListResult()
		if canProbe(r.Context(), executor) {
			list["tools"] = append(list["tools"].([]map[string]any), probeTools()...)
		}
		if canCreate(r.Context(), executor) {
			list["tools"] = append(list["tools"].([]map[string]any), createNoteTool())
		}
		if canDraft(r.Context(), executor) {
			list["tools"] = append(list["tools"].([]map[string]any), taskDraftTool())
		}
		resp.Result = list
	case "tools/call":
		tool, resp.Result, resp.Error, outcome, replyBytes = executeToolCall(r.Context(), req.Params, executor)
	default:
		resp.Error = &jsonRPCError{
			Code:    -32601,
			Message: fmt.Sprintf("method not found: %s", req.Method),
		}
	}

	attrs := []any{
		"method", req.Method,
		"tool", tool,
		"status", status,
		"duration_ms", time.Since(started).Milliseconds(),
	}
	if outcome != "" {
		attrs = append(attrs, "outcome", outcome, "reply_bytes", replyBytes)
	}
	logger.Info("mcp request", attrs...)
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
			"version": "0.2.0",
		},
		"instructions": "Wimm personal note and document relay on iPhone. " +
			"For structured knowledge about the user (people, friends, family, biography, ongoing topics, summaries), use document_find, or document_outline followed by document_section. " +
			"For tasks, to-dos, or unresolved [D12] matters, call document_open_items. " +
			"For recent voice/text captures (today, yesterday, this week), use recent_notes. " +
			"For keyword search across raw notes (1-3 specific keywords; all words must appear), use search_notes, and use get_note with a note ID to read a matched note in full. " +
			"Batch multiple queries or sections in a single document_find or document_section call rather than making many sequential calls.",
	}
}

func readOnlyAnnotations() map[string]any {
	return map[string]any{
		"readOnlyHint":    true,
		"destructiveHint": false,
		"openWorldHint":   false,
	}
}

func buildToolsListResult() map[string]any {
	return map[string]any{
		"tools": []map[string]any{
			{
				"name":        "search_notes",
				"description": "Search the user's personal Wimm notes by keywords and optional date bounds. Every keyword must occur in a note (word endings are stemmed). Returns matching note IDs, dates and short snippets.",
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"query": map[string]any{
							"type":        "string",
							"description": "1-3 specific keywords to search for across notes.",
						},
						"since": map[string]any{
							"type":        "string",
							"description": "Optional start date inclusive (YYYY-MM-DD or ISO-8601).",
						},
						"until": map[string]any{
							"type":        "string",
							"description": "Optional end date exclusive (YYYY-MM-DD or ISO-8601).",
						},
						"limit": map[string]any{
							"type":        "integer",
							"description": "Maximum number of matching notes to return (default 5, max 8).",
							"minimum":     1,
							"maximum":     8,
						},
					},
					"required": []string{"query"},
				},
				"annotations": readOnlyAnnotations(),
			},
			{
				"name":        "recent_notes",
				"description": "List the newest non-empty Wimm notes by capture date, optionally filtered by last N days or date bounds. Use for 'what did I record today / yesterday / this week'.",
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"days": map[string]any{
							"type":        "integer",
							"description": "Only notes from the last N days (1..365).",
							"minimum":     1,
							"maximum":     365,
						},
						"since": map[string]any{
							"type":        "string",
							"description": "Optional start date inclusive (YYYY-MM-DD or ISO-8601).",
						},
						"until": map[string]any{
							"type":        "string",
							"description": "Optional end date exclusive (YYYY-MM-DD or ISO-8601).",
						},
						"limit": map[string]any{
							"type":        "integer",
							"description": "Maximum number of newest notes to return (default 8, max 15).",
							"minimum":     1,
							"maximum":     15,
						},
					},
				},
				"annotations": readOnlyAnnotations(),
			},
			{
				"name":        "get_note",
				"description": "Read one Wimm note's text in full (up to 12 KB) by its ID or unique ID prefix from search_notes or recent_notes.",
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"id": map[string]any{
							"type":        "string",
							"description": "Note ID or unique prefix (from search_notes or recent_notes).",
						},
					},
					"required": []string{"id"},
				},
				"annotations": readOnlyAnnotations(),
			},
			{
				"name":        "document_outline",
				"description": "Read headings of the user's personal Markdown document (knowledge base) with block IDs, depth and subtree byte size. Start here to browse chapters (e.g. people, friends, life areas).",
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"max_depth": map[string]any{
							"type":        "integer",
							"description": "Maximum heading depth to include (default 3, 1..6).",
							"minimum":     1,
							"maximum":     6,
						},
						"offset": map[string]any{
							"type":        "integer",
							"description": "First heading index for paging (from next_offset).",
							"minimum":     0,
						},
					},
				},
				"annotations": readOnlyAnnotations(),
			},
			{
				"name":        "document_section",
				"description": "Read one or up to 5 sections (with subsections) of the user's personal document by heading block ID (e.g. 'b12') or exact heading title. Batch multiple sections in one call.",
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"sections": map[string]any{
							"type":        "array",
							"description": "1 to 5 heading block IDs or exact heading titles.",
							"items":       map[string]any{"type": "string"},
							"minItems":    1,
							"maxItems":    5,
						},
						"offset": map[string]any{
							"type":        "integer",
							"description": "Block offset for paging a single section (from next_offset).",
							"minimum":     0,
						},
						"limit_bytes": map[string]any{
							"type":        "integer",
							"description": "Maximum UTF-8 bytes of block text (default 14000, max 18000).",
							"minimum":     1000,
							"maximum":     18000,
						},
					},
					"required": []string{"sections"},
				},
				"annotations": readOnlyAnnotations(),
			},
			{
				"name":        "document_find",
				"description": "Search the user's personal document for 1 to 5 topics or phrases in one call (use ';' inside a query for alternatives). Returns matching blocks with their heading paths.",
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"queries": map[string]any{
							"type":        "array",
							"description": "1 to 5 literal phrases or keyword sets.",
							"items":       map[string]any{"type": "string"},
							"minItems":    1,
							"maxItems":    5,
						},
						"limit_bytes": map[string]any{
							"type":        "integer",
							"description": "Maximum UTF-8 bytes of block text (default 14000, max 18000).",
							"minimum":     1000,
							"maximum":     18000,
						},
					},
					"required": []string{"queries"},
				},
				"annotations": readOnlyAnnotations(),
			},
			{
				"name":        "document_open_items",
				"description": "List open matters in the user's personal document (paragraphs marked with [D12]), with item number, block ID, heading path and text. Use for tasks, to-dos, or unresolved items.",
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"offset": map[string]any{
							"type":        "integer",
							"description": "First item index for paging (from next_offset).",
							"minimum":     0,
						},
						"limit_bytes": map[string]any{
							"type":        "integer",
							"description": "Maximum UTF-8 bytes of items (default 14000, max 18000).",
							"minimum":     1000,
							"maximum":     18000,
						},
					},
				},
				"annotations": readOnlyAnnotations(),
			},
		},
	}
}

func executeToolCall(ctx context.Context, rawParams json.RawMessage, executor ToolExecutor) (string, any, *jsonRPCError, string, int) {
	var params toolsCallParams
	if err := json.Unmarshal(rawParams, &params); err != nil {
		return "", nil, &jsonRPCError{Code: -32602, Message: "invalid tools/call params"}, "invalid_args", 0
	}

	var call ToolCall
	var rpcErr *jsonRPCError
	var validationMsg string
	if canProbe(ctx, executor) && (params.Name == "create_test_task" || params.Name == "get_test_task") {
		var ok bool
		call, ok = probeCall(params.Name, params.Arguments)
		if !ok {
			validationMsg = "invalid test arguments"
		}
	} else if canCreate(ctx, executor) && params.Name == "create_note" {
		call, validationMsg = createNoteCall(params.Arguments)
	} else if canDraft(ctx, executor) && params.Name == "create_task_draft" {
		call, validationMsg = taskDraftCall(ctx, params.Arguments)
	} else {
		call, rpcErr, validationMsg = validateAndNormalizeCall(params.Name, params.Arguments)
	}
	if rpcErr != nil {
		return params.Name, nil, rpcErr, "unknown_tool", 0
	}
	if validationMsg != "" {
		return params.Name, toolResult(validationMsg, true), nil, "invalid_args", 0
	}
	if executor == nil {
		return params.Name, toolResult("search backend unavailable", true), nil, "backend_unavailable", 0
	}

	text, err := executor.CallTool(ctx, call)
	if err != nil {
		outcome := classifyError(err)
		if params.Name == "create_note" {
			return params.Name, toolResult(createNoteFailure(err), true), nil, outcome, 0
		}
		if params.Name == "create_task_draft" {
			return params.Name, toolResult(taskDraftFailure(err), true), nil, outcome, 0
		}
		if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
			return params.Name, toolResult("search cancelled or timed out", true), nil, outcome, 0
		}
		return params.Name, toolResult(fmt.Sprintf("search failed: %v", err), true), nil, outcome, 0
	}
	return params.Name, toolResult(text, false), nil, "ok", len(text)
}

func validateAndNormalizeCall(name string, rawArgs json.RawMessage) (ToolCall, *jsonRPCError, string) {
	decode := func(dst any) bool {
		if len(rawArgs) == 0 || string(rawArgs) == "null" {
			return true
		}
		return json.Unmarshal(rawArgs, dst) == nil
	}
	marshal := func(v any) ToolCall {
		b, _ := json.Marshal(v)
		return ToolCall{Tool: name, Arguments: b}
	}

	switch name {
	case "search_notes":
		var args SearchArgs
		if !decode(&args) {
			return ToolCall{}, nil, "invalid search_notes arguments"
		}
		args.Query = strings.TrimSpace(args.Query)
		args.Since = strings.TrimSpace(args.Since)
		args.Until = strings.TrimSpace(args.Until)
		if args.Query == "" || len(args.Query) > 512 {
			return ToolCall{}, nil, "query must be 1 to 512 bytes"
		}
		if len(args.Since) > 64 || len(args.Until) > 64 || args.Limit < 0 {
			return ToolCall{}, nil, "invalid search_notes bounds"
		}
		if args.Limit == 0 {
			args.Limit = 5
		} else if args.Limit > 8 {
			args.Limit = 8
		}
		return marshal(args), nil, ""

	case "recent_notes":
		var args RecentArgs
		if !decode(&args) {
			return ToolCall{}, nil, "invalid recent_notes arguments"
		}
		args.Since = strings.TrimSpace(args.Since)
		args.Until = strings.TrimSpace(args.Until)
		if len(args.Since) > 64 || len(args.Until) > 64 || args.Limit < 0 {
			return ToolCall{}, nil, "invalid recent_notes bounds"
		}
		if args.Days != nil {
			if *args.Days < 1 {
				return ToolCall{}, nil, "days must be >= 1"
			}
			if *args.Days > 365 {
				clamped := 365
				args.Days = &clamped
			}
		}
		if args.Limit == 0 {
			args.Limit = 8
		} else if args.Limit > 15 {
			args.Limit = 15
		}
		return marshal(args), nil, ""

	case "get_note":
		var args GetNoteArgs
		if !decode(&args) {
			return ToolCall{}, nil, "invalid get_note arguments"
		}
		args.ID = strings.TrimSpace(args.ID)
		if args.ID == "" || len(args.ID) > 128 {
			return ToolCall{}, nil, "id must be 1 to 128 bytes"
		}
		return marshal(args), nil, ""

	case "document_outline":
		var args DocumentOutlineArgs
		if !decode(&args) {
			return ToolCall{}, nil, "invalid document_outline arguments"
		}
		if args.MaxDepth < 0 || args.Offset < 0 {
			return ToolCall{}, nil, "max_depth and offset must be non-negative"
		}
		if args.MaxDepth == 0 {
			args.MaxDepth = 3
		} else if args.MaxDepth > 6 {
			args.MaxDepth = 6
		}
		return marshal(args), nil, ""

	case "document_section":
		var args DocumentSectionArgs
		if !decode(&args) {
			return ToolCall{}, nil, "invalid document_section arguments"
		}
		clean, ok := normalizeStringList(args.Sections, 5, 200)
		if !ok {
			return ToolCall{}, nil, "sections must list 1 to 5 non-empty strings of at most 200 bytes"
		}
		if args.Offset < 0 || args.LimitBytes < 0 {
			return ToolCall{}, nil, "offset and limit_bytes must be non-negative"
		}
		if args.Offset > 0 && len(clean) != 1 {
			return ToolCall{}, nil, "offset requires a single section"
		}
		args.Sections = clean
		args.LimitBytes = clampLimitBytes(args.LimitBytes)
		return marshal(args), nil, ""

	case "document_find":
		var args DocumentFindArgs
		if !decode(&args) {
			return ToolCall{}, nil, "invalid document_find arguments"
		}
		clean, ok := normalizeStringList(args.Queries, 5, 200)
		if !ok {
			return ToolCall{}, nil, "queries must list 1 to 5 non-empty strings of at most 200 bytes"
		}
		if args.LimitBytes < 0 {
			return ToolCall{}, nil, "limit_bytes must be non-negative"
		}
		args.Queries = clean
		args.LimitBytes = clampLimitBytes(args.LimitBytes)
		return marshal(args), nil, ""

	case "document_open_items":
		var args DocumentOpenItemsArgs
		if !decode(&args) {
			return ToolCall{}, nil, "invalid document_open_items arguments"
		}
		if args.Offset < 0 || args.LimitBytes < 0 {
			return ToolCall{}, nil, "offset and limit_bytes must be non-negative"
		}
		args.LimitBytes = clampLimitBytes(args.LimitBytes)
		return marshal(args), nil, ""

	default:
		return ToolCall{}, &jsonRPCError{Code: -32602, Message: fmt.Sprintf("unknown tool: %s", name)}, ""
	}
}

func normalizeStringList(items []string, maxItems, maxBytes int) ([]string, bool) {
	clean := make([]string, 0, len(items))
	for _, item := range items {
		trimmed := strings.TrimSpace(item)
		if trimmed == "" {
			continue
		}
		if len(trimmed) > maxBytes {
			return nil, false
		}
		clean = append(clean, trimmed)
	}
	if len(clean) < 1 || len(clean) > maxItems {
		return nil, false
	}
	return clean, true
}

func clampLimitBytes(v int) int {
	if v == 0 {
		return 14000
	}
	if v < 1000 {
		return 1000
	}
	if v > 18000 {
		return 18000
	}
	return v
}

func classifyError(err error) string {
	switch {
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	case errors.Is(err, context.Canceled):
		return "canceled"
	case errors.Is(err, errPhoneBusy):
		return "phone_busy"
	case errors.Is(err, errUnregistered):
		return "unregistered"
	case errors.Is(err, errPushUnavailable):
		return "push_unavailable"
	case errors.Is(err, errPrivateMode):
		return "private_mode"
	case errors.Is(err, errDisabled):
		return "disabled"
	case errors.Is(err, errSearchUnavailable):
		return "search_unavailable"
	case errors.Is(err, errCreateDisabled):
		return "create_disabled"
	case errors.Is(err, errSaveFailed):
		return "save_failed"
	case errors.Is(err, errInvalidReply):
		return "invalid_reply"
	default:
		return "error"
	}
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
