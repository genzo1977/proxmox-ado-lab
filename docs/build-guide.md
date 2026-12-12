# ado-lab (proxmox20) — Build Guide

Dec 12, 2026 · @Genzo · first full build verified on k8splayground

## At a glance

`ado-lab` builds a self-hosted **Azure DevOps Server** with its own **Linux build agent**, a **local container registry** and a small **Kubernetes target cluster** on k8splayground, next to the CKA exam simulator. A sample repo and YAML pipeline build a container image and deploy it to the cluster on every push to `main`.

It shares nothing with `cka-lab`: own VM IDs (3xx, template 9100), own IPs, own `.state/`, own snapshots. The CKA cluster is rolled back to a snapshot for every question, so it would make a poor deployment target; the ADO lab gets its own two-node cluster instead.

| VM | ID | IP | Size | Role |
| --- | --- | --- | --- | --- |
| ado-server | 301 | 192.168.20.130 | 4 vCPU / 10 GB / 100 GB | Windows Server 2025 Eval (Desktop Experience), SQL Server 2022 Express, Azure DevOps Server (latest GA) |
| ado-agent | 302 | 192.168.20.131 | 4 vCPU / 4 GB / 60 GB | Ubuntu 24.04, Azure Pipelines agent v4 (pool `Default`), Docker, registry on :5000, kubectl |
| ado-k8s-cp | 310 | 192.168.20.135 | 2 vCPU / 4 GB / 30 GB | kubeadm v1.35 control plane, flannel |
| ado-k8s-w1 | 311 | 192.168.20.136 | 2 vCPU / 4 GB / 40 GB | Worker; runs the demo app |
| ado-ubuntu-2404-cloud | 9100 | | | Ubuntu 24.04 cloud-init template (cka-lab keeps its 9000) |

Footprint: **22 GB RAM** and roughly 150-200 GB of the `data` pool (sparse). With cka-lab (18 GB) and the 8 GiB ARC cap, the host sits at about 48 of 66 GiB.

| IP | Name | Lab |
| --- | --- | --- |
| 192.168.20.110-111 | controlplane, node01 | cka-lab |
| 192.168.20.120-121 | exam-desktop, exam-portal | cka-lab |
| 192.168.20.130 | ado-server | ado-lab |
| 192.168.20.131 | ado-agent | ado-lab |
| 192.168.20.135-136 | ado-k8s-cp, ado-k8s-w1 | ado-lab |

## Which Azure DevOps Server version

As of Dec 2026 there are two current builds:

| Build | Status | Use |
| --- | --- | --- |
| **Azure DevOps Server** (GA Dec 9, 2025; Patch 10 Dec 8, 2026) | Supported release | **Default in this kit** |
| Azure DevOps Server RC 26H2 (Oct 27, 2026) | Release candidate; direct upgrade to the final release is promised | Optional: set `ADO_INSTALLER_URL` in `config.env` to `https://go.microsoft.com/fwlink/?LinkId=2383605` and `ADO_PATCH_URL=""` |

There is no need to download anything by hand: the `media` stage pulls every installer onto the host. The one exception is if Microsoft moves the Windows Server evaluation link; then the stage stops and tells you to fetch the ISO from the [Evaluation Center](https://www.microsoft.com/evalcenter/evaluate-windows-server-2025) (short registration form, ISO, English US) and drop it into `/rpool/iso/template/iso/ado-winsrv2025-eval.iso`.

| Media | Source | Where it ends up |
| --- | --- | --- |
| Windows Server 2025 Evaluation ISO (180 days) | `WIN_ISO_URL` (Microsoft fwlink) | `iso` storage |
| VirtIO drivers + QEMU guest agent | fedorapeople.org stable `virtio-win.iso` | `iso` storage |
| Azure DevOps Server installer (+ optional patch) | `ADO_INSTALLER_URL`, `ADO_PATCH_URL` | `.state/media`, then a small unattend ISO |
| SQL Server 2022 Express with Advanced Services (Full-Text Search) | `SQL_ADV_URL` (direct package); `SQL_SSEI_URL` bootstrapper only as a last resort | `.state/media` |
| Ubuntu 24.04 cloud image | cloud-images.ubuntu.com | `/var/lib/vz/import` |
| Azure Pipelines agent | latest v4 from GitHub, `download.agent.dev.azure.com` | agent VM |

## First-time install

From the laptop holding `ado-lab.tar.gz`, then on the host:

```bash
scp ado-lab.tar.gz root@192.168.20.243:/root/
ssh root@192.168.20.243
tar xzf ado-lab.tar.gz && cd ado-lab
./build.sh            # roughly 1.5-2.5 h, mostly the unattended Windows/SQL/ADO install
./build.sh status     # URLs and the generated Administrator password
```

Check `config.env` first if any IP or size should change; gateway and DNS default to the host's own.

### Run it inside tmux

The Windows stage waits up to 4 hours (`WIN_TIMEOUT_MIN`), so run the build inside a tmux session. Then a dropped SSH or MobaXterm connection doesn't kill it. Start the shell first, then run the build in it:

```bash
tmux new -s ado          # opens a shell inside tmux
cd /root/ado-lab
./build.sh
```

Don't use `tmux new -s ado './build.sh'`. That window closes the moment the build ends, so a failure message disappears with it.

| Action | Keys or command |
| --- | --- |
| Detach (build keeps running) | **Ctrl+B**, then **D** |
| Re-attach later | `tmux attach -t ado` |
| List sessions | `tmux ls` |
| Scroll back through output | **Ctrl+B**, then **[**, arrows or PgUp; **q** to leave |
| End the session when done | `exit` in the tmux shell |

This works the same from a MobaXterm SSH tab: detach, close MobaXterm, and re-attach from a new tab. If tmux is missing: `apt install -y tmux`.

### Build stages

Each stage can be run alone and is safe to re-run: `./build.sh <stage>`, or several in order: `./build.sh k8s agent pipeline`. Once VM 301 exists, `media` skips the Windows-side downloads.

| Stage | What it does |
| --- | --- |
| preflight | Checks storage, that IDs 301/302/310/311/9100 are free or are ours, that the IPs are free, RAM; creates the SSH key and the Windows password |
| media | Downloads the Windows ISO, VirtIO ISO, ADO Server installer (+ patch), SQL Express bootstrapper and the Ubuntu image; skips what is already there and checks each file is a real ISO/EXE |
| template | Makes Ubuntu template 9100 |
| linux | Clones ado-agent, ado-k8s-cp, ado-k8s-w1 (user `labadmin`, key in `.state/`), waits for cloud-init |
| k8s | containerd, kubeadm v1.35, joins the worker, flannel, trusts the plain-http registry (classic CRI pull path on containerd 2.x); creates ServiceAccount `azdo-deployer` (admin of namespace `demo` only) and its kubeconfig |
| agentvm | Docker, registry:2 on :5000, kubectl, user `azdo` |
| windows | Builds the unattend ISO, creates VM 301 and waits while Windows installs itself, then runs `C:\lab\setup.ps1`: VirtIO drivers + guest agent, static IP, SQL Express, Azure DevOps Server install, `TfsConfig unattend` (NewServerBasic, collection `DefaultCollection`), patch, IIS Basic auth. Removes the install media when done |
| agent | Adds a self-signed HTTPS binding to ado-server (the agent refuses Basic auth over http), installs the Azure Pipelines agent as a service (user `azdo`) and registers it in pool `Default` over https |
| pipeline | Creates project `lab-demo`, pushes the sample app, creates the `k8s-lab` Kubernetes service connection, pre-authorises it and the agent queue, creates the YAML pipeline (build-definitions API), runs it and checks the app answers |
| snapshot | Takes a `clean` snapshot (no RAM) of all four VMs |
| status | VM states, URLs and credentials |
| destroy | Same as `./teardown.sh` |

Progress of the Windows stage is printed as it moves (`stage sql: ...`, `REBOOTING: ...`, `DONE`). You can also watch VM 301's console in Proxmox: it logs on as Administrator by itself and works in a PowerShell window. Full log: `C:\lab\setup.log`.

## Using it

| What | Where |
| --- | --- |
| Azure DevOps web UI | http://192.168.20.130/DefaultCollection/lab-demo (https://… also works, self-signed), sign in as `Administrator` (or `ADO01\Administrator`) with the password from `./build.sh status` |
| Demo app | http://192.168.20.136:30080 (any node IP) |
| Registry catalogue | http://192.168.20.131:5000/v2/_catalog |
| RDP to the server | 192.168.20.130, `Administrator` |
| kubectl from the host | `KUBECONFIG=~/ado-lab/.state/kubeconfig-admin kubectl get nodes` (or `ssh -i ~/ado-lab/.state/id_ed25519 labadmin@192.168.20.135`) |

**The demo loop**

1. In **Repos > Files**, edit `app/index.html` and commit to `main`.
2. **Pipelines > lab-demo** starts by itself: stage **Build** runs `docker build` / `docker push` to `192.168.20.131:5000/lab-demo/hello:<BuildId>` on the agent; stage **Deploy** runs `KubernetesManifest@1` through the `k8s-lab` service connection into namespace `demo`, then lists the pods.
3. Refresh the demo app: the page shows the new build number and commit.

**Where things are**

| Thing | Name |
| --- | --- |
| Project / repo / pipeline | `lab-demo` |
| Agent pool / agent | `Default` / `ado-agent` |
| Service connection | `k8s-lab` (Kubernetes, kubeconfig of `azdo-deployer`) |
| Pipeline file | `azure-pipelines.yml`; manifests in `k8s/`, app in `app/` |

To try your own projects, create a new project in the UI, push a repo with an `azure-pipelines.yml` using `pool: { name: Default }`, and reuse `k8s-lab` (share it to the new project under **Project settings > Service connections**) or create one per namespace with `linux/k8s-deployer.sh` as a model.

## Maintenance

| Task | Command |
| --- | --- |
| Show passwords and URLs | `./build.sh status` (values in `~/ado-lab/.state/`, root-only). Template 9100 always shows as `stopped`: templates never run, so that's normal |
| Re-run the demo bootstrap without a run | `NO_RUN=1 ./build.sh pipeline` |
| Re-register the agent | `ssh -i .state/id_ed25519 labadmin@192.168.20.131 'cd /opt/azagent && sudo ./svc.sh stop && sudo ./svc.sh uninstall && sudo -u azdo ./config.sh remove --auth alt --userName Administrator --password <pw>'`, then `./build.sh agent` |
| Use a PAT for the agent instead of Basic auth | Create a PAT (Agent Pools: read & manage) in the UI, `echo -n <pat> > .state/agent-pat`, then re-register as above |
| Back to a clean lab | `for id in 301 302 310 311; do qm rollback $id clean; done` |
| Patch Azure DevOps Server | Download the patch EXE on the server and run it; or set `ADO_PATCH_URL` before a rebuild |
| Grow the agent | `qm set 302 --memory 6144 && qm reboot 302` |

On ZFS, Proxmox can only roll back to the most recent snapshot, as with cka-lab.

## Restarts and shutdowns

Boot order is set by the build and comes after cka-lab (1-4):

```bash
qm set 310 --startup order=11
qm set 311 --startup order=12
qm set 301 --startup order=13,up=120
qm set 302 --startup order=14
```

Controlled shutdown of the ADO lab only, then start again:

```bash
for id in 302 301 311 310; do qm shutdown $id --timeout 300; done
for id in 310 311 301 302; do qm start $id; sleep 30; done
```

Azure DevOps takes 2-3 minutes after Windows boots before the web UI answers. The agent reconnects by itself.

Running both labs at once is fine on RAM. If you only work on one, shut the other down to give the disks and CPU a rest.

## Teardown and clean rebuild

```bash
./teardown.sh               # the 4 VMs with snapshots and disks
./teardown.sh --all         # also template 9100, downloaded media and .state/
./teardown.sh --all --yes   # no confirmation prompt
```

It asks you to type `teardown`, refuses any VM ID whose name doesn't match `config.env`, never touches cka-lab's VMs or template 9000, and finishes by checking the pool for leftover ado-lab volumes.

| Item | `./teardown.sh` | `--all` |
| --- | --- | --- |
| VMs 301, 302, 310, 311 with snapshots and disks | removed | removed |
| Unattend ISO (`ado-unattend.iso`) | removed | removed |
| Template 9100 | kept | removed |
| Windows Server ISO, VirtIO ISO, Ubuntu cloud image | kept | removed |
| `.state/media` (Azure DevOps installer, patch, SQL Express) | kept | removed |
| `.state/` passwords, SSH key, kubeconfigs | kept (a rebuild reuses the same Windows password) | removed (a rebuild makes new ones) |

Use plain teardown to rebuild quickly without downloading anything again. Use `--all` for a true from-scratch test.

**Clean rebuild from scratch** (inside tmux, see above):

```bash
cd /root/ado-lab && ./teardown.sh --all --yes
cd /root && rm -rf ado-lab && tar xzf ado-lab.tar.gz && cd ado-lab
./build.sh
```

Deleting the kit folder after `--all` loses nothing, because `.state/` is already gone. It makes sure the scripts come only from the current tarball. Expect about 2 hours, plus the downloads (about 8 GB).

## Troubleshooting

Everything below hit during the first build on Dec 11, 2026 and is already fixed in the current `ado-lab.tar.gz`; the table is for recognising the symptom if it recurs.

| Symptom | Cause | Fix |
| --- | --- | --- |
| `stage sql: ... sql-ssei.exe exited with -1` | The SQL Server SSEI bootstrapper refuses a silent Advanced download, without saying why | Kit downloads `SQLEXPRADV_x64_ENU.exe` directly (host first, then Windows via BITS); SSEI is only a last resort and its log is printed |
| `slmgr /ato` prints `0xC004E028` | An activation is already running in the background | Harmless; check later with `slmgr /xpr` |
| Resume fails: `Agent error: failed to open file 'C:\lab\setup.ps1': Access is denied` | Files copied from the unattend CD keep the read-only flag | Kit writes to `C:\Windows\Temp` and copies over; setup.ps1 clears the flag on first copy |
| `TfsConfig unattend /configure exited with 100`, log shows `TF400258: The SQL instance service MSSQL$SQLEXPRESS is stopped` | SQL Express installed with Manual start, so it was down after the reboot | Installed with `/SQLSVCSTARTUPTYPE=Automatic`; setup.ps1 also sets SQL and Full-Text to Automatic and starts them before configuring. A TfsConfig failure now prints the errors from its log |
| `./build.sh` after a finished Windows stage starts downloading SQL Express again | `media` re-checked every installer | `media` skips the Windows downloads once VM 301 exists, and the Ubuntu image once template 9100 exists |
| Agent: `Basic authentication requires a secure connection to the server` | Agent v4 refuses Basic auth over plain http | Agent stage adds a self-signed HTTPS binding (`windows/https.ps1`, via the guest agent) and registers with `--sslskipcertvalidation`; the REST bootstrap uses https too |
| Pipeline stage: `curl: (22) ... error: 400` creating the pipeline | The newer Pipelines REST API rejects the create call on this server | Kit creates the pipeline with the build-definitions API (YAML file, CI trigger on `main`); every API error now prints the server's reply |
| Deploy: `deployment "hello" exceeded its progress deadline`; pods `ImagePullBackOff` with `server gave HTTP response to HTTPS client` | containerd 2.1+ (the nodes got 2.2.1) pulls through its transfer service, which ignored the plain-http `hosts.toml` | Nodes set `use_local_image_pull = true` in the CRI images section; `./build.sh k8s` re-applies it |

Other things to check if something new goes wrong:

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `media` stops at the Windows ISO | Microsoft moved the eval download link | Download the ISO from the Evaluation Center, save as `/rpool/iso/template/iso/ado-winsrv2025-eval.iso`, `./build.sh` again |
| Windows stage shows nothing for >30 min | Windows Setup is still copying, or stopped on a screen | Open VM 301's console. A disk or edition prompt means `WIN_IMAGE_INDEX` or the ISO is off |
| `FAILED: ...` from the Windows stage | A step in `setup.ps1` failed; the last 40 log lines are printed | Fix the kit, then `./build.sh windows`: it copies the kit's `setup.ps1` into the VM, reboots it and resumes at the failed stage |
| Checkout fails resolving `ado01` | The server hands out its own host name | The agent VM's `/etc/hosts` maps it; re-run `./build.sh agentvm` |
| Deploy stage waits for "permission" | The service connection or queue was not pre-authorised | Click **Permit** on the run once |
| Windows shuts down every hour | Evaluation not activated (needs internet within 10 days) | `slmgr /ato` on the server; after 180 days `slmgr /rearm` (up to 5 times) or rebuild |

Debug commands from the host:

```bash
# newest TfsConfig log errors inside VM 301
qm guest exec 301 --timeout 90 -- powershell -NoProfile -Command '$l = Get-ChildItem "C:\ProgramData\Microsoft\Azure DevOps\Server Configuration\Logs" -Filter *.log | Sort-Object LastWriteTime | Select-Object -Last 1; Select-String -Path $l.FullName -Pattern "\[E\]|Error|Exception" | Select-Object -Last 40 | ForEach-Object { $_.Line }' | perl -MJSON::PP -0e 'print decode_json(<STDIN>)->{"out-data"}'
# why pods don't start
KUBECONFIG=~/ado-lab/.state/kubeconfig-admin kubectl -n demo get pods -o wide   # needs kubectl on the host, or:
ssh -i ~/ado-lab/.state/id_ed25519 labadmin@192.168.20.135 'sudo kubectl --kubeconfig /etc/kubernetes/admin.conf -n demo describe pods | grep -A15 ^Events:'
```

## Build history

First full build on k8splayground on Dec 11, 2026: Windows Server 2025 eval, SQL Server 2022 Express, Azure DevOps Server (GA + Patch 10), agent v4.260.0, kubeadm v1.35.12 with containerd 2.2.1. Pipeline run 2 deployed the demo app, and all four VMs have a `clean` snapshot. The unattended Windows/SQL/Azure DevOps part took about 1 h 35 min.

## Kit layout

```
ado-lab/
  build.sh  teardown.sh  config.env  README.md
  lib/common.sh                 shared helpers
  windows/autounattend.xml.tpl  unattended Windows Server install (SeaBIOS, SATA disk)
  windows/setup.ps1             drivers, IP, SQL Express, ADO Server install + TfsConfig, Basic auth
  windows/https.ps1             self-signed HTTPS binding (pushed by the agent stage)
  linux/k8s-node.sh  k8s-cp.sh  k8s-deployer.sh  agentvm.sh  agent.sh
  ado/bootstrap.sh              project, repo push, service connection, pipeline, first run (REST)
  sample-app/                   azure-pipelines.yml, app/ (nginx page), k8s/ (Deployment, NodePort Service)
```
