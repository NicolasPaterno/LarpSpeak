package messaging

import (
	"context"
	"errors"

	"github.com/aws/aws-sdk-go-v2/aws"
	snstypes "github.com/aws/aws-sdk-go-v2/service/sns/types"
	"github.com/aws/aws-sdk-go-v2/service/sqs/types"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/trace"

	"github.com/larpspeak/call-signaling/internal/domain"
)

// Trace context travels as W3C traceparent in SQS/SNS message attributes and in
// the outbox row, never in the envelope (its schema allows no extra fields).
var tracer = otel.Tracer("larpspeak/messaging")

// sqsCarrier lets the propagator read and write SQS message attributes.
type sqsCarrier map[string]types.MessageAttributeValue

func (c sqsCarrier) Get(k string) string { return aws.ToString(c[k].StringValue) }
func (c sqsCarrier) Set(k, v string) {
	c[k] = types.MessageAttributeValue{DataType: aws.String("String"), StringValue: aws.String(v)}
}
func (c sqsCarrier) Keys() []string {
	keys := make([]string, 0, len(c))
	for k := range c {
		keys = append(keys, k)
	}
	return keys
}

// TraceParent is the traceparent of ctx's span ("" without one), stored with the outbox row.
func TraceParent(ctx context.Context) string {
	c := propagation.MapCarrier{}
	otel.GetTextMapPropagator().Inject(ctx, c)
	return c["traceparent"]
}

// startProducer opens the `publish <dest>` span, child of the span that wrote the outbox row.
func startProducer(ctx context.Context, row Row) (context.Context, trace.Span) {
	ctx = otel.GetTextMapPropagator().Extract(ctx, propagation.MapCarrier{"traceparent": row.TraceParent})
	return tracer.Start(ctx, "publish "+row.Dest, trace.WithSpanKind(trace.SpanKindProducer), trace.WithAttributes(
		attribute.String("messaging.destination.name", row.Dest), attribute.String("messaging.message.id", row.ID)))
}

func sqsAttrs(ctx context.Context) map[string]types.MessageAttributeValue {
	c := sqsCarrier{}
	otel.GetTextMapPropagator().Inject(ctx, c)
	if len(c) == 0 {
		return nil
	}
	return c
}

func snsAttrs(ctx context.Context) map[string]snstypes.MessageAttributeValue {
	var out map[string]snstypes.MessageAttributeValue
	for k, v := range sqsAttrs(ctx) {
		if out == nil {
			out = map[string]snstypes.MessageAttributeValue{}
		}
		out[k] = snstypes.MessageAttributeValue{DataType: v.DataType, StringValue: v.StringValue}
	}
	return out
}

// startConsumer opens the `process <queue>` span, child of the producer span in the message attributes.
func startConsumer(ctx context.Context, queue string, attrs map[string]types.MessageAttributeValue, e domain.Envelope) (context.Context, trace.Span) {
	ctx = otel.GetTextMapPropagator().Extract(ctx, sqsCarrier(attrs))
	return tracer.Start(ctx, "process "+queue, trace.WithSpanKind(trace.SpanKindConsumer), trace.WithAttributes(
		attribute.String("messaging.destination.name", queue), attribute.String("messaging.message.id", e.MessageID),
		attribute.String("correlationId", e.CorrelationID), attribute.String("type", e.Type)))
}

// endSpan marks the span failed on err (a duplicate is not a failure) and ends it.
func endSpan(span trace.Span, err error) {
	if err != nil && !errors.Is(err, domain.ErrDuplicate) {
		span.RecordError(err)
		span.SetStatus(codes.Error, err.Error())
	}
	span.End()
}
