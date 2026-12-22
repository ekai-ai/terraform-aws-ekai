locals {
  repo_url = var.source_type == "git" ? "https://github.com/${var.github_org}/deployment-files.git" : var.helm_repo_url

  # ArgoCD Image Updater annotations -- self-service (source_type == "helm")
  # only. Every tracked image uses a mutable "latest" tag, so ArgoCD's own
  # diffing never notices a new push (the manifest text never changes);
  # Image Updater polls each image's digest and patches this Application's
  # Helm parameters when it changes, giving ArgoCD a real diff to sync.
  # write-back-method "argocd" patches the Application directly (there's no
  # git repo to commit to for a Helm/OCI-sourced self-service install).
  # Aliases/value paths match the chart's existing per-service
  # <service>.image.{repository,tag} values exactly (see values.yaml) --
  # semantics/profile are skipped since they're disabled for self-service.
  image_updater_images = {
    backend         = "backend"
    frontend        = "frontend"
    erd             = "erd"
    document-worker = "erd.documentWorker"
    profile-worker  = "erd.profileWorker"
  }

  # With the mirror on, write the repository to an unused value: the chart
  # prefers image.repository over imageRegistry (the mirror).
  image_updater_annotations = var.source_type != "helm" ? {} : merge(
    {
      # ":latest" is required here, not optional -- the "digest" strategy
      # needs a specific tag to watch for digest changes; confirmed live
      # (argocd-image-updater v1.3.0) that omitting it fails every image
      # with "cannot use update strategy 'digest' ... without a version
      # constraint", even though the tag itself never changes.
      "argocd-image-updater.argoproj.io/image-list"        = join(",", [for alias, path in local.image_updater_images : "${alias}=public.ecr.aws/s7m9t1b0/ekai/ekai-${alias}:latest"])
      "argocd-image-updater.argoproj.io/write-back-method" = "argocd"
    },
    merge([
      for alias, path in local.image_updater_images : {
        "argocd-image-updater.argoproj.io/${alias}.update-strategy" = "digest"
        "argocd-image-updater.argoproj.io/${alias}.helm.image-name" = var.image_updater_write_repository ? "${path}.image.repository" : "${path}.image.upstreamRepository"
        "argocd-image-updater.argoproj.io/${alias}.helm.image-tag"  = "${path}.image.tag"
      }
    ]...)
  )
}

resource "argocd_repository_credentials" "manifests_repo_creds" {
  count    = var.source_type == "git" ? 1 : 0
  url      = local.repo_url
  username = var.github_username
  password = var.github_token
}

# ArgoCD requires Helm chart repos to be registered with type = "helm" before
# an Application can reference them via source.chart — unlike git repos,
# which ArgoCD can clone ad hoc. Without this, the repo-server tries to
# git-clone the plain HTTP Helm repo URL and the Application never syncs
# ("repository not found"/ComparisonError).
#
# helm_repo_url is an OCI registry (public.ecr.aws/..., no "oci://" prefix --
# ArgoCD wants the bare host+path here and derives the scheme from
# enable_oci) with the chart name itself NOT included in the path; the chart
# name is var.helm_chart_name, referenced separately below and in the
# Application's source.chart.
resource "argocd_repository" "helm_chart_repo" {
  count      = var.source_type == "helm" ? 1 : 0
  repo       = var.helm_repo_url
  type       = "helm"
  name       = var.helm_chart_name
  enable_oci = true

  lifecycle {
    precondition {
      condition     = var.helm_repo_url != ""
      error_message = "helm_repo_url must be set when source_type = \"helm\" (04-cicd's helm_chart_repo_url, cicd_provider = \"none\" only)."
    }
  }
}

resource "argocd_application" "ekai-saas" {
  metadata {
    name        = "ekai-saas-${var.env}"
    namespace   = "argocd"
    annotations = local.image_updater_annotations
  }

  spec {
    project = "default"

    source {
      repo_url        = local.repo_url
      path            = var.source_type == "git" ? var.manifest_folder : null
      chart           = var.source_type == "helm" ? var.helm_chart_name : null
      target_revision = var.source_type == "git" ? var.CD_branch : var.helm_chart_version

      dynamic "helm" {
        for_each = var.source_type == "helm" ? [1] : []
        content {
          values = var.helm_values
        }
      }
    }

    destination {
      server    = "https://kubernetes.default.svc"
      namespace = var.ekai_namespace
    }

    sync_policy {
      automated {
        prune     = true
        self_heal = true
      }
      sync_options = ["CreateNamespace=true"]
      retry {
        limit = "5"
        backoff {
          duration     = "30s"
          max_duration = "2m"
          factor       = "2"
        }
      }
    }
  }

  depends_on = [
    argocd_repository_credentials.manifests_repo_creds,
    argocd_repository.helm_chart_repo,
    time_sleep.wait_for_argocd_prune,
  ]
}

# argocd-image-updater (v1.3.0+) doesn't scan every Application's annotations
# on its own anymore -- it only acts on Applications matched by an
# ImageUpdater CR's applicationRefs. useAnnotations = true tells it to read
# the classic argocd-image-updater.argoproj.io/* annotations already set on
# argocd_application.ekai-saas above, rather than requiring image config
# to be duplicated into this CR's own images[] field. Confirmed live (GCP):
# without this CR, the controller logs "No ImageUpdater CRs to process" and
# never looks at the Application at all, no matter what annotations it carries.
resource "kubectl_manifest" "image_updater" {
  count = var.source_type == "helm" ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "argocd-image-updater.argoproj.io/v1alpha1"
    kind       = "ImageUpdater"
    metadata = {
      name      = "ekai-saas"
      namespace = "argocd"
    }
    spec = {
      applicationRefs = [{
        namePattern    = "ekai-saas-*"
        useAnnotations = true
      }]
    }
  })

  depends_on = [argocd_application.ekai-saas]
}

# The var.ekai_namespace Kubernetes namespace itself is created by the caller
# (04-cicd/main.tf's kubernetes_namespace.ekai_app), not this module — it's
# also needed there by kubectl_manifest.external_secret{,_shared} and
# module.app_irsa's ServiceAccounts, which this module's own depends_on
# chain (via module.app_irsa) already runs after, so it's guaranteed to
# exist by the time argocd_application syncs into it.
#
# On destroy: ArgoCD prunes all K8s resources including Ingresses.
# ALB controller then deletes the ALBs — typically 2-4 min, but if the app's
# own Ingress (deployment-files' ekai-saas chart, outside this repo) leaves
# its target group on AWS's default 300s deregistration delay, the controller
# can't actually finish until that alone elapses, same race confirmed live
# against modules/argoCD's own Ingress (see its destroy_duration/timeouts
# comments). Not confirmed here specifically -- worth checking that chart's
# own Ingress for the same annotation -- but padding the buffer past the
# default delay either way costs nothing on a destroy that already waits.
# This sleep sits between argocd_application (destroyed first) and the
# caller's namespace (destroyed after -- the caller depends on this whole
# module), giving ALB controller time to finish before 03-platform/02-cluster
# destroy starts.
# On create: 0s, no impact.
resource "time_sleep" "wait_for_argocd_prune" {
  create_duration  = "0s"
  destroy_duration = "6m"
}

# Route53 records moved to 04-cicd/main.tf root using data.aws_lb (AWS provider).
# Kubernetes data source cannot be used for count when any kubernetes resource
# is being created — the kubernetes provider defers all data sources, making
# count unknown → "Invalid count argument". AWS provider is not affected.
