# ── gp3 StorageClass (EBS CSI driver) ─────────────────────────────────────────
# Not the cluster default: the in-tree "gp2" class stays default so nothing
# relying on it (e.g. Redis) changes. PVCs that want gp3 name it.
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
  }

  storage_provisioner = "ebs.csi.aws.com"
  reclaim_policy      = "Delete"
  volume_binding_mode = "WaitForFirstConsumer"

  parameters = {
    type = "gp3"
  }
}

# ── ERD workspace EFS filesystem ──────────────────────────────────────────────
# erd/erd-worker/document-worker/profile-worker share one workspace. An EBS
# (ReadWriteOnce) volume attaches to one node only, so rollouts that spread
# those pods deadlock on Multi-Attach errors; EFS is ReadWriteMany. Access is
# limited by the security group (NFS from inside the VPC) and the access
# point's POSIX permissions.
resource "aws_efs_file_system" "erd_workspace" {
  creation_token = "${var.env}-erd-workspace"
  encrypted      = true

  tags = {
    Name    = "${var.env}-erd-workspace"
    managed = "terraform"
  }
}

resource "aws_security_group" "efs" {
  name        = "${var.env}-erd-workspace-efs-sg"
  description = "Allow NFS to the ERD workspace EFS filesystem from within the VPC only"
  vpc_id      = var.vpc_id

  ingress {
    from_port   = 2049
    to_port     = 2049
    protocol    = "tcp"
    cidr_blocks = var.workload_cidrs
    description = "NFS from within the VPC only"
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # With network.vpc_id, scripts/self-deploy.sh allows ec2:DeleteTags only
  # on this Name: keep the two in step.
  tags = { Name = "${var.env}-erd-workspace-efs-sg", managed = "Terraform" }
}

# EFS is regional, but each AZ's nodes need a mount target in their subnet.
resource "aws_efs_mount_target" "erd_workspace" {
  count           = length(var.private_subnet_ids)
  file_system_id  = aws_efs_file_system.erd_workspace.id
  subnet_id       = var.private_subnet_ids[count.index]
  security_groups = [aws_security_group.efs.id]
}

# uid/gid 10000: the non-root uid the ERD containers run as, as on GCP.
resource "aws_efs_access_point" "erd_workspace" {
  file_system_id = aws_efs_file_system.erd_workspace.id

  posix_user {
    uid = 10000
    gid = 10000
  }

  root_directory {
    path = "/erd-workspace"
    creation_info {
      owner_uid   = 10000
      owner_gid   = 10000
      permissions = "775"
    }
  }

  tags = { Name = "${var.env}-erd-workspace-ap", managed = "terraform" }

  # Not an API dependency: keeps pods from mounting before there's a
  # network path.
  depends_on = [aws_efs_mount_target.erd_workspace]
}
