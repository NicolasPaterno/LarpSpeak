package messaging

import (
	"context"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/propagation"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"

	"github.com/larpspeak/call-signaling/internal/domain"
)

// One trace survives HTTP span -> outbox row -> producer span -> SQS/SNS attributes -> consumer span.
func TestTraceSurvivesOutboxAndQueue(t *testing.T) {
	otel.SetTracerProvider(sdktrace.NewTracerProvider())
	otel.SetTextMapPropagator(propagation.TraceContext{})

	ctx, root := tracer.Start(context.Background(), "POST /calls")
	row := Row{ID: "m1", Dest: "relay-requests", TraceParent: TraceParent(ctx)} // as the outbox stores it
	pctx, prod := startProducer(context.Background(), row)
	attrs := sqsAttrs(pctx)
	_, cons := startConsumer(context.Background(), row.Dest, attrs, domain.Envelope{MessageID: "m1"})

	want := root.SpanContext().TraceID()
	if prod.SpanContext().TraceID() != want || cons.SpanContext().TraceID() != want {
		t.Fatalf("trace ids differ: root %s producer %s consumer %s", want, prod.SpanContext().TraceID(), cons.SpanContext().TraceID())
	}
	if p := cons.(sdktrace.ReadOnlySpan).Parent().SpanID(); p != prod.SpanContext().SpanID() {
		t.Errorf("consumer parent %s, want producer %s", p, prod.SpanContext().SpanID())
	}
	if got := aws.ToString(snsAttrs(pctx)["traceparent"].StringValue); got != aws.ToString(attrs["traceparent"].StringValue) {
		t.Errorf("sns traceparent %q differs from sqs", got)
	}
}
