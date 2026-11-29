using System.Globalization;
using Amazon.DynamoDBv2;
using Amazon.DynamoDBv2.Model;

namespace AuditVault;

/// <summary>
/// DynamoDB layout (hash key "pk" only, like every table created by infra/init):
///   audit-processed: pk = messageId                      -> idempotency marker (R1)
///   audit-records:   pk = "call#{callId}", events = [..]  -> append-only trail of one call (write model)
///   audit-call-view: pk = "call#{callId}", status, ..     -> one folded summary per call (read model, CQRS)
/// A record and its marker are written in ONE transaction: a crash can never leave a
/// recorded event without its marker, nor a marker without its event.
/// </summary>
public sealed class DynamoAuditStore(IAmazonDynamoDB db, VaultConfig cfg) : IAuditStore
{
    private const string Fmt = "O";

    public async Task RecordAsync(AuditEvent e, CancellationToken ct)
    {
        var entry = new AttributeValue
        {
            M = new Dictionary<string, AttributeValue>
            {
                ["messageId"] = S(e.MessageId),
                ["type"] = S(e.Type),
                ["version"] = new AttributeValue { N = e.Version.ToString(CultureInfo.InvariantCulture) },
                ["occurredAt"] = S(e.OccurredAt.ToString(Fmt, CultureInfo.InvariantCulture)),
                ["receivedAt"] = S(e.ReceivedAt.ToString(Fmt, CultureInfo.InvariantCulture)),
                ["payload"] = S(e.Payload),
                ["sha256"] = S(e.Sha256),
                ["envelope"] = S(e.RawEnvelope ?? ""), // original message, so sha256 can be re-checked on read
            }
        };
        var request = new TransactWriteItemsRequest
        {
            TransactItems =
            [
                // item 0 must stay the idempotency guard: its failure means "duplicate"
                new TransactWriteItem
                {
                    Put = new Put
                    {
                        TableName = cfg.ProcessedTable,
                        Item = new Dictionary<string, AttributeValue>
                        {
                            ["pk"] = S(e.MessageId),
                            ["at"] = S(e.ReceivedAt.ToString(Fmt, CultureInfo.InvariantCulture)),
                        },
                        ConditionExpression = "attribute_not_exists(pk)",
                    }
                },
                new TransactWriteItem
                {
                    Update = new Update
                    {
                        TableName = cfg.AuditTable,
                        Key = new Dictionary<string, AttributeValue> { ["pk"] = S(CallKey(e.CallId)) },
                        UpdateExpression = "SET events = list_append(if_not_exists(events, :empty), :e), callId = :cid, updatedAt = :now",
                        ExpressionAttributeValues = new Dictionary<string, AttributeValue>
                        {
                            [":empty"] = new AttributeValue { L = [], IsLSet = true },
                            [":e"] = new AttributeValue { L = [entry], IsLSet = true },
                            [":cid"] = S(e.CallId),
                            [":now"] = new AttributeValue { N = e.ReceivedAt.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture) },
                        },
                    }
                },
            ]
        };
        try
        {
            await db.TransactWriteItemsAsync(request, ct);
        }
        catch (TransactionCanceledException ex) when (ex.CancellationReasons?.Count > 0 && ex.CancellationReasons[0].Code == "ConditionalCheckFailed")
        {
            throw new DuplicateMessageException(e.MessageId);
        }
    }

    public async Task<CallTrail?> GetTrailAsync(string callId, CancellationToken ct)
    {
        var res = await db.GetItemAsync(new GetItemRequest
        {
            TableName = cfg.AuditTable,
            Key = new Dictionary<string, AttributeValue> { ["pk"] = S(CallKey(callId)) },
            ConsistentRead = true,
        }, ct);
        return res.IsItemSet ? ToTrail(res.Item) : null;
    }

    public async Task ProjectAsync(string callId, CancellationToken ct)
    {
        var t = await GetTrailAsync(callId, ct);
        if (t is null) return;
        var item = new Dictionary<string, AttributeValue>
        {
            ["pk"] = S(CallKey(callId)),
            ["callId"] = S(callId),
            ["status"] = S(t.Status),
            ["participants"] = new AttributeValue { L = t.Participants.Select(S).ToList(), IsLSet = true },
            ["present"] = new AttributeValue { L = t.Present.Select(S).ToList(), IsLSet = true },
            ["eventCount"] = N(t.EventCount),
            // from the events, not the clock: re-projecting the same trail writes the same item
            ["updatedAt"] = N(t.Events.Max(e => e.ReceivedAt).ToUnixTimeMilliseconds()),
        };
        if (t.StartedAt is { } started) item["startedAt"] = S(started.ToString(Fmt, CultureInfo.InvariantCulture));
        if (t.EndedAt is { } ended) item["endedAt"] = S(ended.ToString(Fmt, CultureInfo.InvariantCulture));
        if (t.DurationMs is { } d) item["durationMs"] = N(d);
        if (t.Reason is { } r) item["reason"] = S(r);
        if (t.Capacity is { } c) item["capacity"] = N(c);
        try
        {
            await db.PutItemAsync(new PutItemRequest
            {
                TableName = cfg.ViewTable,
                Item = item,
                // eventCount only grows (list_append): never replace a projection built from more events
                ConditionExpression = "attribute_not_exists(pk) OR eventCount < :n",
                ExpressionAttributeValues = new Dictionary<string, AttributeValue> { [":n"] = N(t.EventCount) },
            }, ct);
        }
        catch (ConditionalCheckFailedException)
        {
            // an equal or newer projection is already there
        }
    }

    public async Task<IReadOnlyList<CallTrail>> ListRecentAsync(int limit, CancellationToken ct)
    {
        var found = new List<(long updatedAt, CallTrail trail)>();
        Dictionary<string, AttributeValue>? last = null;
        do
        {
            var res = await db.ScanAsync(new ScanRequest { TableName = cfg.ViewTable, ExclusiveStartKey = last }, ct);
            foreach (var item in res.Items)
                found.Add((Long(item, "updatedAt") ?? 0, FromView(item)));
            last = res.LastEvaluatedKey is { Count: > 0 } ? res.LastEvaluatedKey : null;
        } while (last is not null);
        return found.OrderByDescending(f => f.updatedAt).Take(limit).Select(f => f.trail).ToList();
    }

    private static CallTrail FromView(Dictionary<string, AttributeValue> item)
    {
        string? Str(string k) => item.TryGetValue(k, out var v) ? v.S : null;
        List<string> List(string k) => item.TryGetValue(k, out var v) && v.IsLSet ? v.L.Select(a => a.S).ToList() : [];
        DateTimeOffset? Time(string k) => Str(k) is { } s ? DateTimeOffset.Parse(s, CultureInfo.InvariantCulture) : null;
        return new CallTrail(Str("callId")!, Str("status")!, List("participants"), List("present"), Time("startedAt"), Time("endedAt"),
            Long(item, "durationMs"), Str("reason"), (int?)Long(item, "capacity"), (int)(Long(item, "eventCount") ?? 0), []);
    }

    private static CallTrail ToTrail(Dictionary<string, AttributeValue> item)
    {
        var callId = item.TryGetValue("callId", out var c) ? c.S : item["pk"].S["call#".Length..];
        var events = (item.TryGetValue("events", out var l) && l.IsLSet ? l.L : [])
            .Select(a => a.M)
            .Select(m => new AuditEvent(
                m["messageId"].S, callId, m["type"].S, int.Parse(m["version"].N, CultureInfo.InvariantCulture),
                DateTimeOffset.Parse(m["occurredAt"].S, CultureInfo.InvariantCulture),
                DateTimeOffset.Parse(m["receivedAt"].S, CultureInfo.InvariantCulture),
                m["payload"].S, m["sha256"].S,
                m.TryGetValue("envelope", out var raw) && !string.IsNullOrEmpty(raw.S) ? raw.S : null));
        return CallTrail.Build(callId, events);
    }

    private static string CallKey(string callId) => "call#" + callId;
    private static AttributeValue S(string v) => new() { S = v };
    private static AttributeValue N(long v) => new() { N = v.ToString(CultureInfo.InvariantCulture) };
    private static long? Long(Dictionary<string, AttributeValue> item, string k) =>
        item.TryGetValue(k, out var v) && long.TryParse(v.N, CultureInfo.InvariantCulture, out var n) ? n : null;
}
