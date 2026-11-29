using AuditVault;
using Microsoft.Extensions.Logging.Abstractions;

namespace AuditVault.Tests;

public static class T
{
    public static string Msg(string id, string type, string call, string payload, string at = "2026-11-22T10:00:00Z", int version = 1) =>
        $$"""{"messageId":"{{id}}","correlationId":"{{call}}","type":"{{type}}","version":{{version}},"occurredAt":"{{at}}","payload":{{payload}}}""";

    public static MessageProcessor Processor(IAuditStore s) => new(s, TimeProvider.System, NullLogger<MessageProcessor>.Instance);
}

/// <summary>
/// In-memory store with the same contract as DynamoAuditStore: duplicate on repeated messageId, and a
/// read model (View) that a projection only replaces when it was built from more events.
/// </summary>
public sealed class FakeStore : IAuditStore
{
    public Dictionary<string, List<AuditEvent>> Calls { get; } = new();
    public HashSet<string> Processed { get; } = new();
    public Dictionary<string, CallTrail> View { get; } = new();
    public int FailNext { get; set; }
    public int FailProjectNext { get; set; }
    public int Projections { get; private set; }

    public Task RecordAsync(AuditEvent e, CancellationToken ct)
    {
        if (FailNext > 0) { FailNext--; throw new InvalidOperationException("dynamo down"); }
        if (!Processed.Add(e.MessageId)) throw new DuplicateMessageException(e.MessageId);
        if (!Calls.TryGetValue(e.CallId, out var l)) Calls[e.CallId] = l = new();
        l.Add(e);
        return Task.CompletedTask;
    }

    public Task<CallTrail?> GetTrailAsync(string callId, CancellationToken ct) =>
        Task.FromResult(Calls.TryGetValue(callId, out var l) ? CallTrail.Build(callId, l) : null);

    public Task ProjectAsync(string callId, CancellationToken ct)
    {
        if (FailProjectNext > 0) { FailProjectNext--; throw new InvalidOperationException("dynamo down"); }
        Projections++;
        var t = CallTrail.Build(callId, Calls[callId]);
        if (!View.TryGetValue(callId, out var v) || v.EventCount < t.EventCount) View[callId] = t.Summary();
        return Task.CompletedTask;
    }

    public Task<IReadOnlyList<CallTrail>> ListRecentAsync(int limit, CancellationToken ct) =>
        Task.FromResult<IReadOnlyList<CallTrail>>(View.Values.Take(limit).ToList());
}

public sealed class FakeQueue : IMessageQueue
{
    private readonly Queue<Func<IReadOnlyList<QueueMessage>>> _script = new();
    public string Name => "test-queue";
    public List<string> Deleted { get; } = new();
    public CancellationTokenSource? StopWhenDrained { get; set; }

    public FakeQueue Then(Func<IReadOnlyList<QueueMessage>> step) { _script.Enqueue(step); return this; }

    public async Task<IReadOnlyList<QueueMessage>> ReceiveAsync(CancellationToken ct)
    {
        if (_script.Count == 0)
        {
            StopWhenDrained?.Cancel();
            await Task.Delay(10, CancellationToken.None);
            return [];
        }
        return _script.Dequeue()();
    }

    public Task DeleteAsync(QueueMessage m, CancellationToken ct) { Deleted.Add(m.Receipt); return Task.CompletedTask; }
}
