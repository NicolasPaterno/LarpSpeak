# Mirrors infra/init/init.sh 1:1 (same names and attributes), so running init.sh afterwards changes nothing.
locals {
  queues            = toset(["relay-requests", "relay-results", "media-relay-call-events", "audit-vault-call-events", "audio-chunks"])
  call_event_queues = toset(["media-relay-call-events", "audit-vault-call-events"])
  tables = toset([
    "signaling-calls", "signaling-users", "signaling-outbox", "signaling-processed", "signaling-accounts",
    "signaling-refresh", "relay-sessions", "relay-nodes", "relay-outbox", "relay-processed",
    "audit-records", "audit-processed", "audit-call-view",
  ])
  secrets = toset(["larpspeak/audio-key", "larpspeak/jwt-key"])
}

# Messaging: every queue has a DLQ that takes a message after 5 receives.
resource "aws_sqs_queue" "dlq" {
  for_each = local.queues
  name     = "${each.key}-dlq"
}

resource "aws_sqs_queue" "queue" {
  for_each                   = local.queues
  name                       = each.key
  visibility_timeout_seconds = 30
  # Literal string, byte-identical to init.sh ("5" as a string): jsonencode would write the number 5.
  redrive_policy = "{\"deadLetterTargetArn\":\"${aws_sqs_queue.dlq[each.key].arn}\",\"maxReceiveCount\":\"5\"}"
}

resource "aws_sns_topic" "call_events" {
  name = "call-events"
}

resource "aws_sns_topic_subscription" "call_events" {
  for_each             = local.call_event_queues
  topic_arn            = aws_sns_topic.call_events.arn
  protocol             = "sqs"
  endpoint             = aws_sqs_queue.queue[each.key].arn
  raw_message_delivery = true
}

# Database per service.
resource "aws_dynamodb_table" "table" {
  for_each     = local.tables
  name         = each.key
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  attribute {
    name = "pk"
    type = "S"
  }
}

# Object storage (default SSE, never public) + secrets (32 random bytes, base64).
resource "aws_s3_bucket" "audio" {
  bucket = "larpspeak-audio"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audio" {
  bucket = aws_s3_bucket.audio.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "audio" {
  bucket                  = aws_s3_bucket.audio.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "random_bytes" "secret" {
  for_each = local.secrets
  length   = 32
}

resource "aws_secretsmanager_secret" "secret" {
  for_each                = local.secrets
  name                    = each.key
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "secret" {
  for_each      = local.secrets
  secret_id     = aws_secretsmanager_secret.secret[each.key].id
  secret_string = random_bytes.secret[each.key].base64
}
