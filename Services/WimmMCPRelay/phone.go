package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"sync"
	"time"
)

const (
	maxPendingCalls  = 6
	maxReplyTextSize = 24576
	maxReplyBodySize = 32768
)

var (
	errUnregistered      = errors.New("open Wimm on iPhone to register for this session")
	errPhoneBusy         = errors.New("phone busy")
	errPushUnavailable   = errors.New("push unavailable")
	errPrivateMode       = errors.New("private_mode")
	errDisabled          = errors.New("disabled")
	errSearchUnavailable = errors.New("search_unavailable")
	errInvalidReply      = errors.New("invalid phone reply")
	errCreateDisabled    = errors.New("create_disabled")
	errSaveFailed        = errors.New("save_failed")
)

// A personal relay. Never queue another push behind a slow device.
type phoneRelay struct {
	mu      sync.Mutex
	pending map[string]*pendingSearch
	token   string
	push    func(context.Context, string) error
}
type pendingSearch struct {
	call    ToolCall
	fetched bool
	result  chan phoneReply
}
type phoneReply struct {
	Text  string `json:"text"`
	Error string `json:"error"`
}

func (p *phoneRelay) CallTool(ctx context.Context, call ToolCall) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	id := rand.Text()
	job := &pendingSearch{call: call, result: make(chan phoneReply, 1)}
	p.mu.Lock()
	if len(p.pending) >= maxPendingCalls {
		p.mu.Unlock()
		return "", errPhoneBusy
	}
	p.pending[id] = job
	p.mu.Unlock()
	defer func() { p.mu.Lock(); delete(p.pending, id); p.mu.Unlock() }()
	if err := p.push(ctx, id); err != nil {
		if errors.Is(err, errUnregistered) {
			return "", errUnregistered
		}
		return "", errPushUnavailable
	}
	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case reply := <-job.result:
		switch reply.Error {
		case "private_mode":
			return "", errPrivateMode
		case "disabled":
			return "", errDisabled
		case "search_unavailable":
			return "", errSearchUnavailable
		case "create_disabled":
			return "", errCreateDisabled
		case "save_failed":
			return "", errSaveFailed
		case "":
			if reply.Text != "" && len(reply.Text) <= maxReplyTextSize {
				return reply.Text, nil
			}
		}
		return "", errInvalidReply
	}
}

func (p *phoneRelay) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method == http.MethodHead {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if !authorized(r.Header.Get("Authorization"), p.token) {
		w.WriteHeader(401)
		return
	}
	id := r.PathValue("id")
	var reply phoneReply
	if r.Method == http.MethodPost {
		data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxReplyBodySize))
		if err != nil || json.Unmarshal(data, &reply) != nil {
			w.WriteHeader(400)
			return
		}
	}
	p.mu.Lock()
	job := p.pending[id]
	if job == nil {
		p.mu.Unlock()
		w.WriteHeader(410)
		return
	}
	if r.Method == http.MethodGet {
		if job.fetched {
			p.mu.Unlock()
			w.WriteHeader(410)
			return
		}
		job.fetched = true
		p.mu.Unlock()
		writeJSON(w, 200, job.call)
		return
	}
	if !job.fetched && reply.Error == "" {
		p.mu.Unlock()
		w.WriteHeader(409)
		return
	}
	delete(p.pending, id)
	p.mu.Unlock()
	job.result <- reply
	w.WriteHeader(204)
}

func phoneHandler(mcpToken, deviceToken string, push func(context.Context, string) error, logger *slog.Logger) (http.Handler, error) {
	if len(mcpToken) < 32 || len(deviceToken) < 32 || mcpToken == deviceToken || push == nil {
		return nil, errors.New("two independent secrets required")
	}
	p := &phoneRelay{token: deviceToken, push: push, pending: make(map[string]*pendingSearch)}
	mux := http.NewServeMux()
	mux.Handle("GET /req/{id}", p)
	mux.Handle("POST /req/{id}/reply", p)
	mux.Handle("/", NewHandler(p, mcpToken, logger))
	return mux, nil
}
