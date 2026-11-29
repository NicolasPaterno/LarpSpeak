// Package telemetry wires OpenTelemetry tracing. It is best-effort: without
// OTEL_EXPORTER_OTLP_ENDPOINT nothing is exported, and export errors are only logged.
package telemetry

import (
	"context"
	"log/slog"
	"os"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp"
	"go.opentelemetry.io/otel/propagation"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
)

// Setup installs the W3C propagator and, when an OTLP endpoint is set, an
// exporting tracer provider (endpoint and service name come from OTEL_* env vars).
func Setup(ctx context.Context, log *slog.Logger) (shutdown func(context.Context) error) {
	otel.SetTextMapPropagator(propagation.TraceContext{})
	otel.SetErrorHandler(otel.ErrorHandlerFunc(func(err error) { log.Warn("trace export failed", "err", err) }))
	noop := func(context.Context) error { return nil }
	if os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT") == "" {
		return noop
	}
	exp, err := otlptracehttp.New(ctx)
	if err != nil {
		log.Warn("tracing off", "err", err)
		return noop
	}
	tp := sdktrace.NewTracerProvider(sdktrace.WithBatcher(exp))
	otel.SetTracerProvider(tp)
	log.Info("tracing on", "endpoint", os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT"))
	return tp.Shutdown
}
