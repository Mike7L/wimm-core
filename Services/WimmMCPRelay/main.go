package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}

	delayMS := 3000
	if raw := os.Getenv("STUB_DELAY_MS"); raw != "" {
		parsed, err := strconv.Atoi(raw)
		if err != nil || parsed < 0 {
			logger.Error("invalid STUB_DELAY_MS", "error", "must be a non-negative integer")
			os.Exit(1)
		}
		delayMS = parsed
	}

	authToken := os.Getenv("MCP_AUTH_TOKEN")
	searcher := StubSearcher{
		Delay: time.Duration(delayMS) * time.Millisecond,
	}

	handler := NewHandler(searcher, authToken, logger)
	switch os.Getenv("RELAY_MODE") {
	case "", "stub":
	case "phone":
		push, err := configuredPush()
		if err != nil {
			logger.Error("invalid APNs configuration")
			os.Exit(1)
		}
		handler, err = phoneHandler(authToken, os.Getenv("DEVICE_AUTH_TOKEN"), push.send, logger)
		if err != nil {
			logger.Error("invalid phone credentials")
			os.Exit(1)
		}
		handler = push.withRegistration(handler, os.Getenv("DEVICE_AUTH_TOKEN"))
	default:
		logger.Error("unknown relay mode")
		os.Exit(1)
	}
	if issuer := os.Getenv("OAUTH_ISSUER"); issuer != "" {
		var err error
		handler, err = protectMCP(handler, issuer, authToken, os.Getenv("OAUTH_OWNER"))
		if err != nil {
			logger.Error("invalid OAuth configuration")
			os.Exit(1)
		}
	}
	srv := &http.Server{
		Addr:              ":" + port,
		Handler:           handler,
		ReadTimeout:       10 * time.Second,
		ReadHeaderTimeout: 10 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go func() {
		logger.Info("starting wimm-mcp-relay", "port", port, "stub_delay_ms", delayMS, "auth_enabled", authToken != "")
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Error("server error", "error", err)
			os.Exit(1)
		}
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		logger.Error("graceful shutdown error", "error", err)
	}
}
