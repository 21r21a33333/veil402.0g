#!/usr/bin/env bash
# Shouts when somebody rewrites the gate.
#
# Every other way the seed could leak is loud or fail-closed: a wrong image is
# denied, a wrong seed refuses to boot, a dead proxy is a transport error.
# Rewriting the key policy is the exception — it is silent, it is legitimate
# API usage, and afterwards the seed opens for whoever asked.
#
# This is the stopgap. The real answer is the key living in a separate account
# under a service control policy, so that even an account administrator cannot
# call PutKeyPolicy. Until then: watch it, and page a human.
#
#   EMAIL=you@example.com ./deploy/watch-key-policy.sh
set -euo pipefail

REGION=${REGION:-eu-west-1}
: "${EMAIL:?set EMAIL — the alarm is worthless if it notifies nobody}"

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
BUCKET=veil402-cloudtrail-$ACCOUNT
GROUP=/veil402/cloudtrail
TRAIL=veil402-management
TOPIC=veil402-key-policy-touched

say() { printf '\n== %s\n' "$1"; }
have() { "$@" >/dev/null 2>&1; }

say "where the alarm goes"
topic=$(aws sns create-topic --region "$REGION" --name "$TOPIC" --query TopicArn --output text)
aws sns subscribe --region "$REGION" --topic-arn "$topic" --protocol email --notification-endpoint "$EMAIL" >/dev/null
echo "$topic"
echo "confirm the subscription in $EMAIL — until you do, this notifies nobody"

say "somewhere to keep the trail"
if ! have aws s3api head-bucket --bucket "$BUCKET"; then
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" \
    --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
  aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-policy --bucket "$BUCKET" --policy "$(cat <<JSON
{"Version":"2012-10-17","Statement":[
 {"Sid":"TrailCheck","Effect":"Allow","Principal":{"Service":"cloudtrail.amazonaws.com"},
  "Action":"s3:GetBucketAcl","Resource":"arn:aws:s3:::$BUCKET"},
 {"Sid":"TrailWrite","Effect":"Allow","Principal":{"Service":"cloudtrail.amazonaws.com"},
  "Action":"s3:PutObject","Resource":"arn:aws:s3:::$BUCKET/AWSLogs/$ACCOUNT/*",
  "Condition":{"StringEquals":{"s3:x-amz-acl":"bucket-owner-full-control"}}}]}
JSON
)"
fi
echo "s3://$BUCKET"

say "a log group the alarm can read"
have aws logs create-log-group --region "$REGION" --log-group-name "$GROUP" || true
aws logs put-retention-policy --region "$REGION" --log-group-name "$GROUP" --retention-in-days 90
role_arn="arn:aws:iam::$ACCOUNT:role/veil402-cloudtrail-to-logs"
if ! have aws iam get-role --role-name veil402-cloudtrail-to-logs; then
  aws iam create-role --role-name veil402-cloudtrail-to-logs \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"cloudtrail.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
fi
aws iam put-role-policy --role-name veil402-cloudtrail-to-logs --policy-name write-trail \
  --policy-document "$(cat <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Action":["logs:CreateLogStream","logs:PutLogEvents"],
 "Resource":"arn:aws:logs:$REGION:$ACCOUNT:log-group:$GROUP:log-stream:*"}]}
JSON
)"

say "the trail"
if ! have aws cloudtrail describe-trails --region "$REGION" --trail-name-list "$TRAIL"; then
  aws cloudtrail create-trail --region "$REGION" --name "$TRAIL" --s3-bucket-name "$BUCKET" \
    --cloud-watch-logs-log-group-arn "arn:aws:logs:$REGION:$ACCOUNT:log-group:$GROUP:*" \
    --cloud-watch-logs-role-arn "$role_arn" >/dev/null
fi
aws cloudtrail start-logging --region "$REGION" --name "$TRAIL"

say "what to shout about"
# Deletion and disabling matter as much as rewriting: a key that is gone
# strands every note the seed derived, and a disabled one looks like an
# outage rather than an attack.
aws logs put-metric-filter --region "$REGION" --log-group-name "$GROUP" \
  --filter-name key-gate-touched \
  --filter-pattern '{ ($.eventSource = "kms.amazonaws.com") && (($.eventName = "PutKeyPolicy") || ($.eventName = "ScheduleKeyDeletion") || ($.eventName = "DisableKey") || ($.eventName = "CreateGrant")) }' \
  --metric-transformations metricName=KeyGateTouched,metricNamespace=Veil402,metricValue=1

aws cloudwatch put-metric-alarm --region "$REGION" \
  --alarm-name veil402-key-gate-touched \
  --alarm-description "Somebody changed the policy, grants or lifecycle of a KMS key. The enclave's seed gate is only as strong as who may rewrite it." \
  --namespace Veil402 --metric-name KeyGateTouched \
  --statistic Sum --period 60 --evaluation-periods 1 \
  --threshold 0 --comparison-operator GreaterThanThreshold \
  --treat-missing-data notBreaching \
  --alarm-actions "$topic"

say "done"
echo "any PutKeyPolicy, ScheduleKeyDeletion, DisableKey or CreateGrant now pages $EMAIL"
