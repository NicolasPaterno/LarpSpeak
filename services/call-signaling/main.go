// call-signaling: call API (202 + polling), room seat control, call-setup saga,
// transactional outbox and user notifications.
//
// main is the composition root: rules live in internal/app, AWS and network
// code in internal/adapter.
package main

import (
	"context"
	"crypto/ed25519"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"

	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/secretsmanager"
	"github.com/aws/aws-sdk-go-v2/service/sns"
	"github.com/aws/aws-sdk-go-v2/service/sqs"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"

	"github.com/larpspeak/call-signaling/internal/adapter/dynamo"
	"github.com/larpspeak/call-signaling/internal/adapter/httpapi"
	"github.com/larpspeak/call-signaling/internal/adapter/messaging"
	"github.com/larpspeak/call-signaling/internal/adapter/relayhttp"
	"github.com/larpspeak/call-signaling/internal/adapter/secrets"
	"github.com/larpspeak/call-signaling/internal/adapter/sse"
	"github.com/larpspeak/call-signaling/internal/adapter/telemetry"
	"github.com/larpspeak/call-signaling/internal/app"
	"github.com/larpspeak/call-signaling/internal/config"
	"github.com/larpspeak/call-signaling/internal/domain"
)

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil)).With("service", "call-signaling")
	cfg, err := config.Load()
	if err != nil {
		log.Error("bad config", "err", err)
		os.Exit(1)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	shutdownTracing := telemetry.Setup(ctx, log)
	defer func() { _ = shutdownTracing(context.Background()) }() // flush spans on exit

	// Endpoint and credentials come from AWS_ENDPOINT_URL / AWS_* env vars.
	// The client timeout (> 10s SQS long poll) turns a frozen broker into errors we log and retry (R6).
	awsCfg, err := awsconfig.LoadDefaultConfig(ctx, awsconfig.WithHTTPClient(&http.Client{Timeout: 15 * time.Second}),
		awsconfig.WithRetryMaxAttempts(1)) // our loops retry with backoff and log each attempt
	if err != nil {
		log.Error("aws config", "err", err)
		os.Exit(1)
	}
	st := &dynamo.Store{DB: dynamodb.NewFromConfig(awsCfg), Cfg: cfg}
	b := messaging.New(sqs.NewFromConfig(awsCfg), sns.NewFromConfig(awsCfg), log)
	h := sse.New()
	svc := &app.Service{St: st, Hub: h, Log: log, Cfg: cfg, NowFn: time.Now}
	h.Replay = svc.ReplayInvites

	// Only this service holds the signing key, so only it can create tokens.
	seed, err := secrets.LoadBytes(ctx, secretsmanager.NewFromConfig(awsCfg), cfg.JWTKeySecret, log)
	if err != nil || len(seed) != ed25519.SeedSize {
		log.Error("jwt key", "err", err, "bytes", len(seed))
		os.Exit(1)
	}
	log.Info("jwt key loaded", "secretId", cfg.JWTKeySecret)
	auth := &app.Auth{St: st, Key: ed25519.NewKeyFromSeed(seed), AccessTTL: cfg.AccessTTL, RefreshTTL: cfg.RefreshTTL,
		Iter: domain.PwIterations, Log: log, NowFn: time.Now}
	svc.Media = &relayhttp.Client{HTTP: &http.Client{Timeout: 5 * time.Second},
		Mint: func(user, callID string) string { return auth.Mint(user, domain.TokenJoin, callID, time.Minute) }}

	go messaging.RelayOutbox(ctx, st, b, cfg.TopicArn)
	var consumers sync.WaitGroup
	consumers.Go(func() { b.Consume(ctx, cfg.RelayResults, svc.OnRelayResult) })
	go svc.SweepTimeouts(ctx)

	mux := http.NewServeMux()
	(&httpapi.Handler{Svc: svc, Auth: auth, SSE: h.Serve, CookieSecure: cfg.CookieSecure}).Register(mux)

	srv := &http.Server{Addr: ":" + cfg.Port, Handler: otelhttp.NewHandler(mux, "call-signaling",
		otelhttp.WithFilter(func(r *http.Request) bool { return r.URL.Path != "/health" }))} // health polls are not traces
	go func() { <-ctx.Done(); _ = srv.Shutdown(context.Background()) }()
	log.Info("listening", "addr", srv.Addr, "maxParticipants", cfg.MaxParticipants, "relayTimeout", cfg.RelayTimeout.String())
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Error("server stopped", "err", err)
		os.Exit(1)
	}
	consumers.Wait() // let the last long poll finish and its messages be handled (see Bus.Consume)
	log.Info("stopped")
}
