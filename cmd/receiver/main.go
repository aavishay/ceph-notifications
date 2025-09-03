package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

/*
Receiver overview:

This service exposes three endpoints by default:
  GET  /healthz    - liveness/readiness
  GET  /metrics    - simple plaintext metrics (Prometheus-style)
  POST /notify     - Ceph RGW bucket notification target

Environment variables (all optional):
  PORT=8080
  HEALTH_PATH=/healthz
  NOTIFY_PATH=/notify
  METRICS_PATH=/metrics
  LOG_JSON=false              (true for JSON logs)
  LOG_HEADERS=Authorization,X-Request-Id   (comma separated headers to log if present)
  SHUTDOWN_TIMEOUT=10s        (graceful shutdown timeout)
  MAX_BODY_BYTES=1048576      (limit request body size - defensive)
  LOG_EVENT_BODY=false        (if true logs the raw body even on successful parse; always on parse error)
  LOG_REMOTE_ADDR=true        (include remote address in logs)
  REQUIRE_AUTH_TOKEN=         (if set, incoming requests must have header X-Auth-Token == value)

Notes:
  - Ceph RGW expects HTTP 2xx success for accepted notifications.
  - We always return 200 unless there is an auth / validation failure (then 401/400).
  - If you need RGW retry semantics for transient failures, change status codes accordingly.
*/

// CephNotification matches the S3-style event format RGW emits.
// Some fields may not be present depending on RGW version/config.
type CephNotification struct {
	Records []struct {
		EventVersion string    `json:"eventVersion"`
		EventSource  string    `json:"eventSource"`
		AwsRegion    string    `json:"awsRegion"`
		EventTime    time.Time `json:"eventTime"`
		EventName    string    `json:"eventName"`
		UserIdentity struct {
			PrincipalID string `json:"principalId"`
		} `json:"userIdentity"`
		RequestParameters struct {
			SourceIPAddress string `json:"sourceIPAddress"`
		} `json:"requestParameters"`
		ResponseElements map[string]any `json:"responseElements"`
		S3               struct {
			S3SchemaVersion string `json:"s3SchemaVersion"`
			ConfigurationID string `json:"configurationId"`
			Bucket          struct {
				Name          string `json:"name"`
				OwnerIdentity struct {
					PrincipalID string `json:"principalId"`
				} `json:"ownerIdentity"`
				ARN string `json:"arn"`
			} `json:"bucket"`
			Object struct {
				Key       string `json:"key"`
				Size      int64  `json:"size"`
				ETag      string `json:"eTag"`
				Sequencer string `json:"sequencer"`
			} `json:"object"`
		} `json:"s3"`
		Source struct {
			Host string `json:"host"`
			Port string `json:"port"`
			User string `json:"user"`
		} `json:"source"`
	} `json:"Records"`
}

// Atomic counters for metrics.
var (
	startTime              = time.Now()
	totalRequests          uint64
	totalNotifications     uint64
	totalNotificationErrs  uint64
	totalAuthFailures      uint64
	totalParseFailures     uint64
	totalBytesReceived     uint64
	lastNotificationUnixMs int64
)

// config holds runtime configuration.
type config struct {
	Port            string
	HealthPath      string
	NotifyPath      string
	MetricsPath     string
	LogJSON         bool
	LogHeaders      []string
	ShutdownTimeout time.Duration
	MaxBodyBytes    int64
	LogEventBody    bool
	LogRemoteAddr   bool
	RequireAuth     string
	ReadTimeout     time.Duration
	WriteTimeout    time.Duration
	IdleTimeout     time.Duration
	RateLimitRPS    int
}

func loadConfig() config {
	cfg := config{
		Port:            getEnv("PORT", "8080"),
		HealthPath:      getEnv("HEALTH_PATH", "/healthz"),
		NotifyPath:      getEnv("NOTIFY_PATH", "/notify"),
		MetricsPath:     getEnv("METRICS_PATH", "/metrics"),
		LogJSON:         strings.EqualFold(getEnv("LOG_JSON", "false"), "true"),
		LogHeaders:      splitNonEmpty(getEnv("LOG_HEADERS", "")),
		ShutdownTimeout: getEnvDuration("SHUTDOWN_TIMEOUT", 10*time.Second),
		MaxBodyBytes:    getEnvInt64("MAX_BODY_BYTES", 1<<20), // 1 MiB default
		LogEventBody:    strings.EqualFold(getEnv("LOG_EVENT_BODY", "false"), "true"),
		LogRemoteAddr:   !strings.EqualFold(getEnv("LOG_REMOTE_ADDR", "true"), "false"),
		RequireAuth:     getEnv("REQUIRE_AUTH_TOKEN", ""),
		ReadTimeout:     getEnvDuration("READ_TIMEOUT", 30*time.Second),
		WriteTimeout:    getEnvDuration("WRITE_TIMEOUT", 30*time.Second),
		IdleTimeout:     getEnvDuration("IDLE_TIMEOUT", 120*time.Second),
		RateLimitRPS:    int(getEnvInt64("RATE_LIMIT_RPS", 100)),
	}
	return cfg
}

func getEnv(key, def string) string {
	v := os.Getenv(key)
	if v == "" {
		return def
	}
	return v
}

func splitNonEmpty(csv string) []string {
	if csv == "" {
		return nil
	}
	parts := strings.Split(csv, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		pt := strings.TrimSpace(p)
		if pt != "" {
			out = append(out, http.CanonicalHeaderKey(pt))
		}
	}
	return out
}

func getEnvDuration(key string, def time.Duration) time.Duration {
	v := os.Getenv(key)
	if v == "" {
		return def
	}
	d, err := time.ParseDuration(v)
	if err != nil {
		return def
	}
	return d
}

func getEnvInt64(key string, def int64) int64 {
	v := os.Getenv(key)
	if v == "" {
		return def
	}
	i, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		return def
	}
	return i
}

// logger is a thin wrapper supporting plain or JSON logs.
type logger struct {
	json bool
	std  *log.Logger
}

func newLogger(json bool) *logger {
	l := log.New(os.Stdout, "", log.LstdFlags|log.Lmicroseconds|log.LUTC)
	return &logger{json: json, std: l}
}

func (l *logger) log(fields map[string]any) {
	if l.json {
		b, _ := json.Marshal(fields)
		l.std.Println(string(b))
	} else {
		var parts []string
		for k, v := range fields {
			parts = append(parts, fmt.Sprintf("%s=%v", k, v))
		}
		l.std.Println(strings.Join(parts, " "))
	}
}

func (l *logger) Info(msg string, kv ...any) {
	fields := map[string]any{"level": "info", "msg": msg}
	for i := 0; i < len(kv)-1; i += 2 {
		k, ok := kv[i].(string)
		if !ok {
			continue
		}
		fields[k] = kv[i+1]
	}
	l.log(fields)
}

func (l *logger) Error(msg string, kv ...any) {
	fields := map[string]any{"level": "error", "msg": msg}
	for i := 0; i < len(kv)-1; i += 2 {
		k, ok := kv[i].(string)
		if !ok {
			continue
		}
		fields[k] = kv[i+1]
	}
	l.log(fields)
}

func main() {
	cfg := loadConfig()
	logr := newLogger(cfg.LogJSON)

	mux := http.NewServeMux()

	// Health endpoint
	mux.HandleFunc(cfg.HealthPath, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte("ok"))
	})

	// Metrics endpoint (simple & lock-free)
	mux.HandleFunc(cfg.MetricsPath, func(w http.ResponseWriter, r *http.Request) {
		now := time.Now()
		uptime := now.Sub(startTime).Seconds()
		lastMs := atomic.LoadInt64(&lastNotificationUnixMs)
		w.Header().Set("Content-Type", "text/plain; version=0.0.4")
		fmt.Fprintf(w, "# HELP receiver_uptime_seconds Service uptime\n")
		fmt.Fprintf(w, "# TYPE receiver_uptime_seconds gauge\nreceiver_uptime_seconds %.3f\n", uptime)

		fmt.Fprintf(w, "# HELP receiver_requests_total Total HTTP requests\n")
		fmt.Fprintf(w, "# TYPE receiver_requests_total counter\nreceiver_requests_total %d\n", atomic.LoadUint64(&totalRequests))

		fmt.Fprintf(w, "# HELP receiver_notifications_total Parsed notifications\n")
		fmt.Fprintf(w, "# TYPE receiver_notifications_total counter\nreceiver_notifications_total %d\n", atomic.LoadUint64(&totalNotifications))

		fmt.Fprintf(w, "# HELP receiver_notification_errors_total Notification handling errors\n")
		fmt.Fprintf(w, "# TYPE receiver_notification_errors_total counter\nreceiver_notification_errors_total %d\n", atomic.LoadUint64(&totalNotificationErrs))

		fmt.Fprintf(w, "# HELP receiver_auth_failures_total Auth failures\n")
		fmt.Fprintf(w, "# TYPE receiver_auth_failures_total counter\nreceiver_auth_failures_total %d\n", atomic.LoadUint64(&totalAuthFailures))

		fmt.Fprintf(w, "# HELP receiver_parse_failures_total JSON parse failures\n")
		fmt.Fprintf(w, "# TYPE receiver_parse_failures_total counter\nreceiver_parse_failures_total %d\n", atomic.LoadUint64(&totalParseFailures))

		fmt.Fprintf(w, "# HELP receiver_bytes_received_total Bytes received on notify endpoint\n")
		fmt.Fprintf(w, "# TYPE receiver_bytes_received_total counter\nreceiver_bytes_received_total %d\n", atomic.LoadUint64(&totalBytesReceived))

		fmt.Fprintf(w, "# HELP receiver_last_notification_unixtime_ms Last notification timestamp (ms since epoch)\n")
		fmt.Fprintf(w, "# TYPE receiver_last_notification_unixtime_ms gauge\nreceiver_last_notification_unixtime_ms %d\n", lastMs)
	})

	// Notification endpoint
	mux.HandleFunc(cfg.NotifyPath, func(w http.ResponseWriter, r *http.Request) {
		atomic.AddUint64(&totalRequests, 1)
		start := time.Now()
		reqID := genUUID()

		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}

		if cfg.RequireAuth != "" {
			authHeader := r.Header.Get("X-Auth-Token")
			if subtle.ConstantTimeCompare([]byte(authHeader), []byte(cfg.RequireAuth)) != 1 {
				atomic.AddUint64(&totalAuthFailures, 1)
				logr.Error("auth failure", "req_id", reqID)
				http.Error(w, "unauthorized", http.StatusUnauthorized)
				return
			}
		}

		limited := io.LimitReader(r.Body, cfg.MaxBodyBytes+1)
		body, err := io.ReadAll(limited)
		if err != nil {
			atomic.AddUint64(&totalNotificationErrs, 1)
			logr.Error("read body error", "req_id", reqID, "error", err.Error())
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		if int64(len(body)) > cfg.MaxBodyBytes {
			atomic.AddUint64(&totalNotificationErrs, 1)
			logr.Error("body too large", "req_id", reqID, "size", len(body))
			http.Error(w, "payload too large", http.StatusRequestEntityTooLarge)
			return
		}
		atomic.AddUint64(&totalBytesReceived, uint64(len(body)))
		defer r.Body.Close()

		var notif CephNotification
		parseErr := json.Unmarshal(body, &notif)
		if parseErr != nil {
			atomic.AddUint64(&totalParseFailures, 1)
			logr.Error("json parse error", "req_id", reqID, "error", parseErr.Error(), "raw", truncate(string(body), 4096))
		} else {
			atomic.AddUint64(&totalNotifications, 1)
			atomic.StoreInt64(&lastNotificationUnixMs, time.Now().UnixMilli())
		}

		// Summarize events
		var eventsSummary []string
		if parseErr == nil {
			for _, rec := range notif.Records {
				eventsSummary = append(eventsSummary, fmt.Sprintf("%s:%s/%s size=%d",
					rec.EventName, rec.S3.Bucket.Name, rec.S3.Object.Key, rec.S3.Object.Size))
			}
		}

		remote := ""
		if cfg.LogRemoteAddr {
			remote = remoteHost(r)
		}

		// Log selected headers
		headerData := map[string]string{}
		for _, h := range cfg.LogHeaders {
			if v := r.Header.Get(h); v != "" {
				headerData[h] = v
			}
		}

		logFields := []any{
			"req_id", reqID,
			"took_ms", time.Since(start).Milliseconds(),
			"remote", remote,
			"bytes", len(body),
			"events", strings.Join(eventsSummary, ";"),
			"parse_error", errString(parseErr),
		}
		if len(headerData) > 0 {
			// Flatten
			for k, v := range headerData {
				logFields = append(logFields, "hdr_"+headerKeyToToken(k), v)
			}
		}
		if parseErr != nil || cfg.LogEventBody {
			logFields = append(logFields, "body", truncate(string(body), 4096))
		}

		if parseErr != nil {
			logr.Error("notification received (parse failed)", logFields...)
		} else {
			logr.Info("notification received", logFields...)
		}

		// Always 200 for test environment to avoid RGW retries
		w.Header().Set("Content-Type", "application/json")
		resp := map[string]any{
			"status":     "ok",
			"request_id": reqID,
			"notifications_parsed": func() int {
				if parseErr != nil {
					return 0
				}
				return len(notif.Records)
			}(),
		}
		_ = json.NewEncoder(w).Encode(resp)
	})

	srv := &http.Server{
		Addr:              ":" + cfg.Port,
		Handler:           securityMiddleware(loggingMiddleware(mux, logr)),
		ReadTimeout:       cfg.ReadTimeout,
		WriteTimeout:      cfg.WriteTimeout,
		IdleTimeout:       cfg.IdleTimeout,
		ReadHeaderTimeout: 5 * time.Second,
		MaxHeaderBytes:    8192, // 8KB max headers
	}

	// Start server
	logr.Info("receiver starting",
		"port", cfg.Port,
		"health_path", cfg.HealthPath,
		"notify_path", cfg.NotifyPath,
		"metrics_path", cfg.MetricsPath,
		"log_json", cfg.LogJSON,
		"max_body_bytes", cfg.MaxBodyBytes,
	)

	errCh := make(chan error, 1)
	go func() {
		if err := srv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
	}()

	// Handle signals
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	select {
	case sig := <-sigCh:
		logr.Info("shutdown signal received", "signal", sig.String())
	case err := <-errCh:
		logr.Error("server error", "error", err.Error())
	}

	ctx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(ctx); err != nil {
		logr.Error("server shutdown error", "error", err.Error())
	} else {
		logr.Info("server gracefully stopped")
	}
}

// loggingMiddleware increments totalRequests (only for non-notify endpoints) and logs basic request info.
func loggingMiddleware(next http.Handler, logr *logger) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// notify path has its own elaborate logging; skip duplication
		if r.URL.Path == "" {
			// just in case
			r.URL.Path = "/"
		}
		if !strings.EqualFold(r.Method, "POST") || !strings.Contains(r.URL.Path, "notify") {
			atomic.AddUint64(&totalRequests, 1)
		}
		start := time.Now()
		ww := &respWriter{ResponseWriter: w, status: 200}
		next.ServeHTTP(ww, r)
		logr.Info("http_request",
			"method", r.Method,
			"path", r.URL.Path,
			"status", ww.status,
			"took_ms", time.Since(start).Milliseconds(),
			"remote", remoteHost(r),
		)
	})
}

type respWriter struct {
	http.ResponseWriter
	status int
}

func (w *respWriter) WriteHeader(code int) {
	w.status = code
	w.ResponseWriter.WriteHeader(code)
}

func errString(err error) string {
	if err == nil {
		return ""
	}
	return err.Error()
}

func truncate(s string, max int) string {
	if len(s) <= max {
		return s
	}
	return s[:max] + "...(truncated)"
}

func remoteHost(r *http.Request) string {
	if xf := r.Header.Get("X-Forwarded-For"); xf != "" {
		parts := strings.Split(xf, ",")
		return strings.TrimSpace(parts[0])
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func headerKeyToToken(k string) string {
	return strings.ToLower(strings.ReplaceAll(k, "-", "_"))
}

// securityMiddleware adds security headers and basic protections
func securityMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Security headers
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("X-XSS-Protection", "1; mode=block")
		w.Header().Set("Referrer-Policy", "strict-origin-when-cross-origin")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")

		// Remove server information
		w.Header().Set("Server", "")

		// Basic request validation
		if len(r.URL.Path) > 1024 {
			http.Error(w, "URI too long", http.StatusRequestURITooLong)
			return
		}

		// Only allow specific methods
		switch r.Method {
		case http.MethodGet, http.MethodPost, http.MethodHead:
			// allowed
		default:
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}

		next.ServeHTTP(w, r)
	})
}

// genUUID generates a RFC4122 version 4 UUID using crypto/rand without external deps.
// Falls back to timestamp-based string if randomness fails.
func genUUID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("%d", time.Now().UnixNano())
	}
	// Set version (4) and variant (RFC4122)
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}
