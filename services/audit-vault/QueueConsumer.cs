using System.Diagnostics;
using Amazon.SQS;
using Amazon.SQS.Model;

namespace AuditVault;

/// <param name="TraceParent">W3C trace context from the message attributes (set by the Go producers), if any.</param>
public sealed record QueueMessage(string Body, string Receipt, string? TraceParent = null);

/// <summary>The part of SQS the consumer needs; a fake replaces it in tests.</summary>
public interface IMessageQueue
{
    string Name { get; }
    Task<IReadOnlyList<QueueMessage>> ReceiveAsync(CancellationToken ct);
    Task DeleteAsync(QueueMessage m, CancellationToken ct);
}

public sealed class SqsQueue(IAmazonSQS sqs, string queueName) : IMessageQueue
{
    public string Name => queueName;
    private string? _url;

    // Resolved lazily and retried on the next call, so a broker that is down at startup is not fatal (R6).
    private async Task<string> UrlAsync(CancellationToken ct) =>
        _url ??= (await sqs.GetQueueUrlAsync(queueName, ct)).QueueUrl;

    public async Task<IReadOnlyList<QueueMessage>> ReceiveAsync(CancellationToken ct)
    {
        var res = await sqs.ReceiveMessageAsync(new ReceiveMessageRequest
        {
            QueueUrl = await UrlAsync(ct),
            MaxNumberOfMessages = 10,
            WaitTimeSeconds = 10,
            MessageAttributeNames = ["All"],
        }, ct);
        return (res.Messages ?? []).Select(m => new QueueMessage(m.Body, m.ReceiptHandle,
            m.MessageAttributes?.GetValueOrDefault("traceparent")?.StringValue)).ToList();
    }

    public async Task DeleteAsync(QueueMessage m, CancellationToken ct) =>
        await sqs.DeleteMessageAsync(await UrlAsync(ct), m.Receipt, ct);
}

/// <summary>
/// Long-polls the queue until the host stops. A message is deleted only after it was
/// stored (or recognised as a duplicate); anything else is redelivered and, after
/// maxReceiveCount attempts, moved to the DLQ (R1, F2, F4). Broker errors never end the
/// loop: it backs off and keeps trying, so the service survives a broker outage without
/// a manual restart (R6, F6).
/// </summary>
public sealed class QueueConsumer(IMessageQueue queue, IMessageHandler processor, ILogger<QueueConsumer> log)
{
    /// <summary>Spans of message handling; exported only when tracing is configured (Program.cs).</summary>
    public static readonly ActivitySource Source = new("AuditVault");

    public TimeSpan FirstBackoff { get; init; } = TimeSpan.FromMilliseconds(250);
    public TimeSpan MaxBackoff { get; init; } = TimeSpan.FromSeconds(5);

    public async Task RunAsync(CancellationToken stop)
    {
        // Graceful stop: stopping ends the loop between polls, but a poll already in flight
        // is not cancelled. The broker may have handed it messages; aborting would hide them
        // for the whole visibility timeout. They are handled and deleted before returning.
        var ct = CancellationToken.None;
        var wait = TimeSpan.Zero;
        while (!stop.IsCancellationRequested)
        {
            IReadOnlyList<QueueMessage> batch;
            try
            {
                batch = await queue.ReceiveAsync(ct);
                wait = TimeSpan.Zero;
            }
            catch (Exception ex)
            {
                log.LogWarning("broker unreachable, retrying: {Error}", ex.Message);
                wait = Next(wait);
                await DelayAsync(wait, stop);
                continue;
            }

            foreach (var m in batch)
            {
                using var act = StartActivity(m);
                var outcome = await processor.HandleAsync(m.Body, ct);
                if (outcome is Outcome.Poison or Outcome.Failed)
                {
                    act?.SetStatus(ActivityStatusCode.Error, outcome.ToString());
                    continue;
                }
                try
                {
                    await queue.DeleteAsync(m, ct);
                }
                catch (Exception ex)
                {
                    log.LogWarning("delete failed, message will be redelivered and deduplicated: {Error}", ex.Message);
                }
            }
        }
    }

    // Consumer span `process <queue>`, child of the producer span whose traceparent came with the message.
    private Activity? StartActivity(QueueMessage m)
    {
        ActivityContext.TryParse(m.TraceParent, null, isRemote: true, out var parent);
        var act = Source.StartActivity($"process {queue.Name}", ActivityKind.Consumer, parent);
        if (act is null) return null; // nobody listens: skip the extra parse
        act.SetTag("messaging.destination.name", queue.Name);
        if (Envelope.TryParse(m.Body, out var e, out _) && e is not null)
        {
            act.SetTag("messaging.message.id", e.MessageId);
            act.SetTag("correlationId", e.CorrelationId);
            act.SetTag("type", e.Type);
        }
        return act;
    }

    private TimeSpan Next(TimeSpan current) =>
        TimeSpan.FromTicks(Math.Min(Math.Max(current.Ticks * 2, FirstBackoff.Ticks), MaxBackoff.Ticks));

    private static async Task DelayAsync(TimeSpan d, CancellationToken stop)
    {
        try { await Task.Delay(d, stop); } catch (OperationCanceledException) { }
    }
}

public sealed class ConsumerService(QueueConsumer consumer) : BackgroundService
{
    protected override Task ExecuteAsync(CancellationToken stoppingToken) => consumer.RunAsync(stoppingToken);
}

public static class ConsumerRegistration
{
    /// <summary>
    /// Runs one <see cref="QueueConsumer"/> for <paramref name="queueName"/> with <typeparamref name="THandler"/>.
    /// Registered as a plain IHostedService singleton on purpose: AddHostedService uses TryAddEnumerable,
    /// which silently drops a second ConsumerService (same implementation type), so only the first
    /// queue would ever be consumed.
    /// </summary>
    public static IServiceCollection AddQueueConsumer<THandler>(this IServiceCollection services, string queueName)
        where THandler : IMessageHandler =>
        services.AddSingleton<IHostedService>(sp =>
        {
            var log = sp.GetRequiredService<ILogger<QueueConsumer>>();
            log.LogInformation("consumer started for queue {Queue} handler {Handler}", queueName, typeof(THandler).Name);
            return new ConsumerService(new QueueConsumer(
                new SqsQueue(sp.GetRequiredService<IAmazonSQS>(), queueName),
                sp.GetRequiredService<THandler>(),
                log));
        });
}
