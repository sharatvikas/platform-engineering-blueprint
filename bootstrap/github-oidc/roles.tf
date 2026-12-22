# ─────────────────────────────────────────────────────────────────────────────
# Least-privilege IAM roles for GitHub Actions: a shared read-only CI role, plus
# one role per repo/purpose that needs more.
#
# Every trust policy:
#   • uses sts:AssumeRoleWithWebIdentity federated to the OIDC provider
#   • pins  aud = sts.amazonaws.com
#   • pins  sub = repo:<github_org>/<repo>:*   (all refs/branches/envs)
#
# SECURITY: `:*` on the sub trusts ANY workflow in the repo (any branch, tag,
# PR, or environment). For production you should tighten each sub to a specific
# ref or environment — see README "Tightening trust". The knobs are the
# local.repo_subs values below.
# ─────────────────────────────────────────────────────────────────────────────

locals {
  # `sub` suffix derived from var.trusted_git_ref:
  #   ""               -> "*"                    (any ref/branch/PR/env — scaffold default)
  #   "refs/heads/main"-> "ref:refs/heads/main"  (only the main branch — recommended)
  #   "environment:x"  -> "environment:x"        (a GitHub Environment)
  _sub_suffix = var.trusted_git_ref == "" ? "*" : (
    startswith(var.trusted_git_ref, "environment:") ? var.trusted_git_ref : "ref:${var.trusted_git_ref}"
  )

  # Repo → the `sub` condition value its role trusts.
  repo_subs = {
    guardian = "repo:${var.github_org}/terraform-ai-guardian:${local._sub_suffix}"
    finops   = "repo:${var.github_org}/aws-finops-intelligence:${local._sub_suffix}"
  }
}

# ── Reusable trust-policy document generator ─────────────────────────────────
# One data source per repo `sub`; roles reference the matching one.
data "aws_iam_policy_document" "trust" {
  for_each = local.repo_subs

  statement {
    sid     = "GitHubActionsOIDC"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    # Audience must be sts.amazonaws.com (the client_id on the provider).
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Subject scoped to the specific repo. StringLike so the trailing ":*"
    # wildcard matches any workflow context within that repo.
    condition {
      test     = "StringLike"
      variable = "${local.oidc_host}:sub"
      values   = [each.value]
    }
  }
}

# ── Shared policy: Terraform remote-state access (read/write state + lock) ────
# Attached to the shared CI role. Scoped to exactly the state bucket and lock
# table resolved in main.tf — nothing else.
data "aws_iam_policy_document" "tf_state_access" {
  statement {
    sid       = "TFStateBucketList"
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetBucketVersioning"]
    resources = [local.state_bucket_arn]
  }

  # Read-only state: this role runs plan/drift, never apply. Only lock files
  # (S3-native locking) are writable, so PR-context code cannot alter state.
  statement {
    sid       = "TFStateRead"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${local.state_bucket_arn}/*"]
  }

  statement {
    sid       = "TFLockfileRW"
    effect    = "Allow"
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${local.state_bucket_arn}/*.tflock"]
  }

  statement {
    sid       = "TFStateLock"
    effect    = "Allow"
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem"]
    resources = [local.state_lock_arn]
  }
}

# =============================================================================
# Shared CI role  →  read-only plan / validate / drift   (github-actions-ci)
#
# One role for every repo whose CI only needs to read: `terraform plan`, drift
# detection and validation. It feeds these secrets:
#   terraform-ai-guardian:          AWS_PLAN_ROLE_ARN, TF_AWS_ROLE_ARN, AWS_DRIFT_ROLE_ARN
#   platform-engineering-blueprint: AWS_TERRAFORM_ROLE_ARN
#
# Read-only everywhere (AWS-managed ReadOnlyAccess) + Terraform state R/W. It
# deliberately CANNOT create, modify or delete infrastructure.
#
# Trust: every repo in var.ci_role_repos, from `main` and from pull requests
# only. Fork PRs get no OIDC token, but anyone with push access can reach this
# role by opening a PR, so it is plan-only: state is read-only (lock files
# excepted) and data/secret reads are denied.
#
# ReadOnlyAccess can read DATA (S3 objects, SSM SecureStrings via the
# AWS-managed key, DynamoDB items), not just configuration, so an explicit
# deny below blocks object and secret reads outside the Terraform state.
# =============================================================================
data "aws_iam_policy_document" "ci_trust" {
  statement {
    sid     = "GitHubActionsOIDC"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values = flatten([for repo in var.ci_role_repos : [
        "repo:${var.github_org}/${repo}:ref:refs/heads/main",
        "repo:${var.github_org}/${repo}:pull_request",
      ]])
    }
  }
}

resource "aws_iam_role" "github_actions_ci" {
  name                 = var.ci_role_name
  description          = "GitHub Actions CI (OIDC): read-only (no data/secret reads) + Terraform state, for ${join(", ", var.ci_role_repos)} on main and PRs"
  assume_role_policy   = data.aws_iam_policy_document.ci_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "github_actions_ci_readonly" {
  role       = aws_iam_role.github_actions_ci.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "ci_deny_data_reads" {
  statement {
    sid           = "DenyObjectReadsOutsideTfState"
    effect        = "Deny"
    actions       = ["s3:GetObject", "s3:GetObjectVersion", "s3:GetObjectAttributes", "s3:GetObjectTorrent"]
    not_resources = ["${local.state_bucket_arn}/*"]
  }

  statement {
    sid           = "DenyStateWritesExceptLock"
    effect        = "Deny"
    actions       = ["s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion"]
    not_resources = ["${local.state_bucket_arn}/*.tflock"]
  }

  # Best-effort deny of data-plane reads that ReadOnlyAccess allows. A deny
  # list cannot be exhaustive; a custom allowlist is the stronger long-term fix.
  statement {
    sid    = "DenySecretAndDataReads"
    effect = "Deny"
    actions = [
      "ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath", "ssm:GetParameterHistory",
      "secretsmanager:GetSecretValue", "kms:Decrypt", "ec2:GetPasswordData", "ec2:DescribeInstanceAttribute",
      "lambda:GetFunction", "lambda:GetFunctionConfiguration", "lambda:ListFunctions", "lambda:ListVersionsByFunction",
      "dynamodb:Scan", "dynamodb:Query", "dynamodb:GetItem", "dynamodb:BatchGetItem", "dynamodb:PartiQLSelect", "dynamodb:GetRecords",
      "logs:GetLogEvents", "logs:FilterLogEvents", "logs:StartQuery", "logs:GetQueryResults", "logs:StartLiveTail",
      "sqs:ReceiveMessage", "kinesis:GetRecords", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage",
      "athena:GetQueryResults", "cognito-idp:ListUsers", "cognito-idp:AdminGetUser", "sns:GetSubscriptionAttributes",
      "codecommit:GetFile", "codecommit:GetBlob", "glue:GetConnection", "glue:GetConnections",
    ]
    not_resources = [local.state_lock_arn]
  }
}

resource "aws_iam_role_policy" "github_actions_ci_deny_data" {
  name   = "deny-data-and-secret-reads"
  role   = aws_iam_role.github_actions_ci.id
  policy = data.aws_iam_policy_document.ci_deny_data_reads.json
}

resource "aws_iam_role_policy" "github_actions_ci_state" {
  name   = "tf-state-access"
  role   = aws_iam_role.github_actions_ci.id
  policy = data.aws_iam_policy_document.tf_state_access.json
}

# =============================================================================
# terraform-ai-guardian  →  org-wide reader role   (AWS_ORG_READER_ROLE_ARN)
#
# For multi-account scanning: describe the org, assume a read-only role in each
# member account, and read Config / Security Hub findings. AssumeRole is scoped
# to a single documented member-role NAME across all accounts (customize via
# var.org_member_role_name) — NOT to "*".
# =============================================================================
data "aws_iam_policy_document" "org_reader" {
  statement {
    sid    = "OrganizationsRead"
    effect = "Allow"
    actions = [
      "organizations:Describe*",
      "organizations:List*",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "AssumeMemberAccountReadRole"
    effect    = "Allow"
    actions   = ["sts:AssumeRole"]
    resources = ["arn:${local.partition}:iam::*:role/${var.org_member_role_name}"]
  }

  statement {
    sid    = "ConfigAndSecurityHubRead"
    effect = "Allow"
    actions = [
      "config:Describe*",
      "config:Get*",
      "config:List*",
      "config:BatchGet*",
      "config:SelectResourceConfig",
      "securityhub:Get*",
      "securityhub:List*",
      "securityhub:Describe*",
      "securityhub:BatchGetSecurityControls",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role" "org_reader" {
  name                 = "${var.role_name_prefix}-guardian-org-reader"
  description          = "GitHub Actions (terraform-ai-guardian): org-wide read for multi-account scanning; AssumeRole into member accounts' read-only role."
  assume_role_policy   = data.aws_iam_policy_document.trust["guardian"].json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "org_reader" {
  name   = "org-read-and-assume"
  role   = aws_iam_role.org_reader.id
  policy = data.aws_iam_policy_document.org_reader.json
}

# =============================================================================
# aws-finops-intelligence  →  cost/usage reader role   (AWS_ROLE_ARN)
#
# Strictly read-only cost + usage telemetry. Note ce:* would include write
# actions (CreateAnomalyMonitor, etc.); we deliberately restrict Cost Explorer
# to Get*/Describe*/List* to honour "no write". pricing:* is read-only by API.
# =============================================================================
data "aws_iam_policy_document" "finops" {
  statement {
    sid    = "CostExplorerRead"
    effect = "Allow"
    actions = [
      "ce:Get*",
      "ce:Describe*",
      "ce:List*",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "CloudWatchMetricsRead"
    effect = "Allow"
    actions = [
      "cloudwatch:GetMetricData",
      "cloudwatch:GetMetricStatistics",
      "cloudwatch:ListMetrics",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "UsageAndInventoryRead"
    effect = "Allow"
    actions = [
      "compute-optimizer:Get*",
      "ec2:Describe*",
      "rds:Describe*",
      "s3:List*",
      "pricing:*",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role" "finops" {
  name                 = "${var.role_name_prefix}-finops-reader"
  description          = "GitHub Actions (aws-finops-intelligence): read-only cost/usage telemetry (Cost Explorer, CloudWatch, Compute Optimizer, Pricing). No write."
  assume_role_policy   = data.aws_iam_policy_document.trust["finops"].json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "finops" {
  name   = "finops-read"
  role   = aws_iam_role.finops.id
  policy = data.aws_iam_policy_document.finops.json
}
