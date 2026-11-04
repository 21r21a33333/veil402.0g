#!/usr/bin/env bash
# Creates the AWS half of the deploy pipeline, once.
#
# Two identities come out of this. The workflow assumes a role it is handed
# through OIDC, so GitHub stores no AWS key and the credential it does get
# expires in minutes. The instance carries a role of its own, which is what
# lets the SSM agent register — until it does, deploys have nowhere to land
# and the only way onto the box is SSH.
#
# Re-running is safe: every step checks before it creates.
#
#   ./deploy/aws-bootstrap.sh
set -euo pipefail

REGION=${REGION:-eu-west-1}
INSTANCE=${INSTANCE:-i-0dc2acfa10730efee}
REPO=${REPO:-21r21a33333/veil402.0g}
BRANCH=${BRANCH:-main}

# GitHub mints an immutable subject for new repositories: the owner and
# repository ids are baked into the claim, so the trust survives a rename and
# is not inherited by whoever takes the name after you drop it. The readable
# form never matches, which is the whole point of it.
SUBJECT=${SUBJECT:-$(gh api "/repos/$REPO/actions/oidc/customization/sub" \
  -q .sub_claim_prefix 2>/dev/null || echo "repo:$REPO")}

DEPLOY_ROLE=veil402-github-deploy
HOST_ROLE=veil402-instance
PROFILE=veil402-instance

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
BUCKET=veil402-backups-$ACCOUNT
OIDC_ARN="arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com"

say() { printf '\n== %s\n' "$1"; }
have() { "$@" >/dev/null 2>&1; }

say "account $ACCOUNT, region $REGION, instance $INSTANCE"
echo "trusting $SUBJECT:ref:refs/heads/$BRANCH"

# ---------------------------------------------------------------- OIDC trust
say "OIDC provider"
if have aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN"; then
  echo "exists"
else
  # AWS validates GitHub's certificate against its own trust store now, so the
  # thumbprint is vestigial — but the API still demands one.
  aws iam create-open-id-connect-provider \
    --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com \
    --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 \
    --query OpenIDConnectProviderArn --output text
fi

# ------------------------------------------------------------- deploy role
say "role $DEPLOY_ROLE"
# The sub claim is the whole fence: a workflow on any other branch, or in any
# other repository, presents a different one and is refused by STS.
trust=$(cat <<JSON
{"Version":"2012-10-17","Statement":[{
  "Effect":"Allow",
  "Principal":{"Federated":"$OIDC_ARN"},
  "Action":"sts:AssumeRoleWithWebIdentity",
  "Condition":{"StringEquals":{
    "token.actions.githubusercontent.com:aud":"sts.amazonaws.com",
    "token.actions.githubusercontent.com:sub":"$SUBJECT:ref:refs/heads/$BRANCH"}}}]}
JSON
)
if have aws iam get-role --role-name "$DEPLOY_ROLE"; then
  aws iam update-assume-role-policy --role-name "$DEPLOY_ROLE" --policy-document "$trust"
  echo "exists, trust refreshed"
else
  aws iam create-role --role-name "$DEPLOY_ROLE" \
    --description "Lets the veil402 workflow deploy by sending one command to the host" \
    --assume-role-policy-document "$trust" --query Role.Arn --output text
fi

# SendCommand is pinned to the one instance and the one document. The read
# calls that follow a command, and the token call that precedes a push, take
# no resource of their own.
aws iam put-role-policy --role-name "$DEPLOY_ROLE" --policy-name send-deploy-command \
  --policy-document "$(cat <<JSON
{"Version":"2012-10-17","Statement":[
  {"Effect":"Allow","Action":"ssm:SendCommand","Resource":[
    "arn:aws:ec2:$REGION:$ACCOUNT:instance/$INSTANCE",
    "arn:aws:ssm:$REGION::document/AWS-RunShellScript"]},
  {"Effect":"Allow","Action":["ssm:GetCommandInvocation","ssm:ListCommandInvocations"],
   "Resource":"*"},
  {"Effect":"Allow","Action":"ecr:GetAuthorizationToken","Resource":"*"},
  {"Effect":"Allow","Action":[
     "ecr:BatchCheckLayerAvailability","ecr:InitiateLayerUpload",
     "ecr:UploadLayerPart","ecr:CompleteLayerUpload","ecr:PutImage",
     "ecr:BatchGetImage","ecr:GetDownloadUrlForLayer"],
   "Resource":"arn:aws:ecr:$REGION:$ACCOUNT:repository/veil402-*"},
  {"Effect":"Allow","Action":["s3:PutObject"],
   "Resource":"arn:aws:s3:::$BUCKET/releases/*"}]}
JSON
)"
echo "policy send-deploy-command attached"

# --------------------------------------------------------------- host role
say "role $HOST_ROLE"
if have aws iam get-role --role-name "$HOST_ROLE"; then
  echo "exists"
else
  aws iam create-role --role-name "$HOST_ROLE" \
    --description "Carried by the veil402 host: receives deploys, reads its secrets, writes backups" \
    --assume-role-policy-document \
      '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    --query Role.Arn --output text
fi

aws iam attach-role-policy --role-name "$HOST_ROLE" \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
echo "AmazonSSMManagedInstanceCore attached"

# Decrypt is scoped by the parameter path: the SSM key only unwraps what the
# GetParameter call is already allowed to read.
aws iam put-role-policy --role-name "$HOST_ROLE" --policy-name read-secrets-write-backups \
  --policy-document "$(cat <<JSON
{"Version":"2012-10-17","Statement":[
  {"Effect":"Allow","Action":["ssm:GetParameter","ssm:GetParameters","ssm:GetParametersByPath"],
   "Resource":"arn:aws:ssm:$REGION:$ACCOUNT:parameter/veil402/*"},
  {"Effect":"Allow","Action":"kms:Decrypt",
   "Resource":"arn:aws:kms:$REGION:$ACCOUNT:alias/aws/ssm"},
  {"Effect":"Allow","Action":["s3:PutObject","s3:GetObject","s3:ListBucket"],
   "Resource":["arn:aws:s3:::$BUCKET","arn:aws:s3:::$BUCKET/*"]},
  {"Effect":"Allow","Action":"ecr:GetAuthorizationToken","Resource":"*"},
  {"Effect":"Allow","Action":[
     "ecr:BatchCheckLayerAvailability","ecr:BatchGetImage","ecr:GetDownloadUrlForLayer"],
   "Resource":"arn:aws:ecr:$REGION:$ACCOUNT:repository/veil402-*"}]}
JSON
)"
echo "policy read-secrets-write-backups attached"

say "instance profile $PROFILE"
if have aws iam get-instance-profile --instance-profile-name "$PROFILE"; then
  echo "exists"
else
  aws iam create-instance-profile --instance-profile-name "$PROFILE" >/dev/null
  aws iam add-role-to-instance-profile --instance-profile-name "$PROFILE" --role-name "$HOST_ROLE"
  echo "created"
fi

attached=$(aws ec2 describe-iam-instance-profile-associations --region "$REGION" \
  --filters "Name=instance-id,Values=$INSTANCE" \
  --query "IamInstanceProfileAssociations[?State!='disassociated'].IamInstanceProfile.Arn" --output text)
if [ -n "$attached" ]; then
  echo "already on the instance: $attached"
else
  # IAM is eventually consistent; a profile created a second ago is often not
  # yet visible to EC2.
  for _ in $(seq 1 10); do
    if aws ec2 associate-iam-instance-profile --region "$REGION" \
         --instance-id "$INSTANCE" --iam-instance-profile "Name=$PROFILE" \
         --query IamInstanceProfileAssociation.AssociationId --output text; then break; fi
    sleep 5
  done
fi

# -------------------------------------------------------------- registries
say "ECR repositories"
# The cache repository holds build layers, not images, and churns on every
# push — hence its own expiry, far shorter than the images it builds.
for repo in veil402-daemon veil402-gateway veil402-relay veil402-console veil402-cache; do
  if have aws ecr describe-repositories --region "$REGION" --repository-names "$repo"; then
    echo "$repo exists"
  else
    aws ecr create-repository --region "$REGION" --repository-name "$repo" \
      --image-scanning-configuration scanOnPush=true \
      --query 'repository.repositoryUri' --output text
  fi

  if [ "$repo" = veil402-cache ]; then keep=3; else keep=10; fi
  aws ecr put-lifecycle-policy --region "$REGION" --repository-name "$repo" \
    --lifecycle-policy-text "$(cat <<JSON
{"rules":[{"rulePriority":1,"description":"keep the last $keep",
  "selection":{"tagStatus":"any","countType":"imageCountMoreThan","countNumber":$keep},
  "action":{"type":"expire"}}]}
JSON
)" >/dev/null
done
echo "lifecycle set: 10 images kept, 3 for the cache"

# ------------------------------------------------------------------ backups
say "bucket $BUCKET"
if have aws s3api head-bucket --bucket "$BUCKET"; then
  echo "exists"
else
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" \
    --create-bucket-configuration "LocationConstraint=$REGION" --query Location --output text
fi

aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-versioning --bucket "$BUCKET" --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "$BUCKET" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
# Two clocks: a nightly tar stops being interesting once a fortnight of them
# exists, but a release has to outlive every build you might roll back to.
aws s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" --lifecycle-configuration "$(cat <<'JSON'
{"Rules":[
  {"ID":"backups-14-days","Status":"Enabled","Filter":{"Prefix":"backups/"},
   "Expiration":{"Days":14},"NoncurrentVersionExpiration":{"NoncurrentDays":14}},
  {"ID":"releases-90-days","Status":"Enabled","Filter":{"Prefix":"releases/"},
   "Expiration":{"Days":90}},
  {"ID":"abandoned-uploads","Status":"Enabled","Filter":{"Prefix":""},
   "AbortIncompleteMultipartUpload":{"DaysAfterInitiation":3}}]}
JSON
)"
echo "locked down, versioned; backups expire at 14 days, releases at 90"

say "done"
echo "deploy role  arn:aws:iam::$ACCOUNT:role/$DEPLOY_ROLE"
echo "registry     $ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
echo "bucket       s3://$BUCKET"
echo
echo "The agent picks up the new role within a few minutes. To hurry it:"
echo "  ssh veil402 'sudo systemctl restart amazon-ssm-agent'"
echo "Then it should appear in:"
echo "  aws ssm describe-instance-information --region $REGION"
