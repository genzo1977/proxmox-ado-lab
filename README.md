# proxmox-ado-lab

A self-contained **Azure DevOps Server** lab on **Proxmox VE**, built by one script: a Windows Server running Azure DevOps Server, a Linux build agent with a local container registry, and a small kubeadm Kubernetes cluster as the deployment target. A sample repo and YAML pipeline build a container image and deploy it to the cluster on every push to `main`.

It is designed to run beside other labs on the same host without touching them: its own VM IDs, IPs, template, snapshots and state directory.

## What you get

| VM | Default ID | Role |
| --- | --- | --- |
| ado-server | 301 | Windows Server 2025 Evaluation (Desktop Experience), SQL Server 2022 Express, Azure DevOps Server (current GA) |
| ado-agent | 302 | Ubuntu 24.04, Azure Pipelines agent v4 (pool `Default`), Docker, registry on :5000, kubectl |
| ado-k8s-cp | 310 | kubeadm v1.35 control plane, flannel |
| ado-k8s-w1 | 311 | Kubernetes worker; runs the demo app |
| ado-ubuntu-2404-cloud | 9100 | Ubuntu 24.04 cloud-init template |

After the build: project, repo and pipeline `lab-demo`, a Kubernetes service connection `k8s-lab` (scoped to namespace `demo`), and the demo app answering on NodePort 30080.

## Prerequisites

- A Proxmox VE host (tested on PVE 9) with root shell access.
- About **22 GB free RAM**, ~150-200 GB on the VM disk storage (thin/sparse), 14 vCPU worth of headroom.
- Four free static IPs on the bridge's subnet, and internet access for the VMs (Windows activation, package and media downloads, about 8 GB).
- Storage names, bridge, IPs and sizes set in [`config.env`](config.env). Gateway and DNS default to the host's own.
- `tmux` on the host is recommended: the Windows stage can take 1.5-2.5 hours.

No media has to be downloaded by hand: `./build.sh media` fetches every installer onto the host.

## Quick start

On the Proxmox host, as root:

```bash
git clone https://github.com/genzo1977/proxmox-ado-lab.git ado-lab
cd ado-lab
vi config.env          # check IDs, IPs, storages, bridge
tmux new -s ado        # keep the build alive if SSH drops
./build.sh             # all stages, safe to re-run
./build.sh status      # URLs and the generated Administrator password
```

Or download a release archive from [Releases](https://github.com/genzo1977/proxmox-ado-lab/releases) and unpack it on the host.

Each stage can be run alone and is idempotent: `./build.sh <stage> [stage...]`.
Stages: `preflight media template linux k8s agentvm windows agent pipeline snapshot status destroy`.

Tear down:

```bash
./teardown.sh          # the 4 VMs with snapshots and disks
./teardown.sh --all    # also the template, downloaded media and .state/
```

The full walkthrough, the demo loop, maintenance, restart order and a troubleshooting table are in the **[Build Guide](docs/build-guide.md)**.

## Repository layout

```
build.sh  teardown.sh  config.env
lib/common.sh                 shared helpers
windows/autounattend.xml.tpl  unattended Windows Server install (SeaBIOS, SATA disk)
windows/setup.ps1             drivers, IP, SQL Express, Azure DevOps Server install + TfsConfig, Basic auth
windows/https.ps1             self-signed HTTPS binding (pushed by the agent stage)
linux/                        k8s-node.sh, k8s-cp.sh, k8s-deployer.sh, agentvm.sh, agent.sh
ado/bootstrap.sh              project, repo push, service connection, pipeline, first run (REST)
sample-app/                   azure-pipelines.yml, app/ (nginx page), k8s/ (Deployment, NodePort Service)
docs/build-guide.md           full build guide
```

## Secrets and state

No credentials are stored in this repository. On first run, `preflight` generates the Windows Administrator password and an SSH key, and later stages write kubeconfigs and downloaded media. All of that lives in `.state/` next to the scripts (mode 0700, ignored by git). `./teardown.sh --all` deletes it.

Note that the Windows password is passed to the VM through an unattend ISO and to Azure DevOps over Basic auth. This is a lab: keep it on a trusted network.

## Licensing and evaluation limits

This repository's scripts are released under the [MIT License](LICENSE). The software they download is **not** covered by it and comes under its vendors' own terms, which you accept by running the build:

- **Windows Server 2025 Evaluation**: 180-day evaluation, needs online activation within 10 days (`slmgr /ato`), can be re-armed with `slmgr /rearm` (up to 5 times) or simply rebuilt. Not for production.
- **Azure DevOps Server**: installed without a product key. Microsoft's terms allow free use for up to 5 users with Basic access (plus unlimited Stakeholders and Visual Studio subscribers); check the current licensing for anything beyond that.
- **SQL Server 2022 Express**: free edition (10 GB per database, limited memory and CPU), enough for a lab.
- Ubuntu, Kubernetes, containerd, flannel, Docker and the Azure Pipelines agent are open source under their own licenses.

This project is not affiliated with or endorsed by Microsoft or Proxmox Server Solutions.

## Versioning

Releases follow [Semantic Versioning](https://semver.org/). See [CHANGELOG.md](CHANGELOG.md) for what changed in each version; the current version is in [`VERSION`](VERSION).

## License

[MIT](LICENSE)
