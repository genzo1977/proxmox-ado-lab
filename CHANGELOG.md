# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.0.0] - 2026-12-12

First public-ready release. Verified with a full build on a Proxmox VE 9 host on Dec 11, 2026.

### Added
- Staged, idempotent `build.sh` (`preflight`, `media`, `template`, `linux`, `k8s`, `agentvm`,
  `windows`, `agent`, `pipeline`, `snapshot`, `status`, `destroy`).
- `teardown.sh` with `--all` and `--yes`, name guards on every VM ID and a leftover-volume check.
- Unattended Windows Server 2025 Evaluation install, SQL Server 2022 Express (Advanced Services)
  and Azure DevOps Server (current GA, optional cumulative patch) via `TfsConfig unattend`.
- Ubuntu 24.04 build agent VM: Azure Pipelines agent v4, Docker, plain-http registry on :5000, kubectl.
- Two-node kubeadm v1.35 cluster with flannel and a namespace-scoped `azdo-deployer` ServiceAccount.
- REST bootstrap: project, repo push, Kubernetes service connection, YAML pipeline and first run.
- Sample app (nginx page, Deployment, NodePort Service) with a two-stage build-and-deploy pipeline.
- Build guide with tmux usage, maintenance, teardown and troubleshooting sections.

### Fixed (during the first build)
- SQL Express downloaded directly instead of through the SSEI bootstrapper.
- SQL Server and Full-Text services set to Automatic start before Azure DevOps configuration.
- Read-only flag cleared on files copied from the unattend CD.
- Agent registers over a self-signed HTTPS binding (agent v4 refuses Basic auth over http).
- Pipeline created via the build-definitions API instead of the Pipelines API.
- containerd 2.2 nodes use `use_local_image_pull = true` so the plain-http registry works.
- `media` skips downloads that are no longer needed once VMs/template exist.

[Unreleased]: https://github.com/genzo1977/proxmox-ado-lab/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/genzo1977/proxmox-ado-lab/releases/tag/v1.0.0
