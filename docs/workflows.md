# Workflows

Every workflow in `.github/workflows/`, by what starts it. All actions are pinned by commit SHA. This repository is
public, and so are its run logs.

## On pull requests (read only, no secrets)

| Workflow | File | What it checks |
|---|---|---|
| Tests | `tests.yml` | The pytest suite (`tests/`, `deploy/minikube/test-*.py`), on every pull request. |
| Check Contabo k3s | `check-contabo-k3s.yml` | Terraform fmt, validate and test, the scripts and the playbooks' syntax, when `contabo-k3s/` changes. |
| Check lab-sandbox-aws | `check-lab-sandbox-aws.yml` | Terraform fmt, validate, plan-only `terraform test` and a checkov scan of `terraform/modules/lab-sandbox-aws`, with no AWS credentials. Nothing applies the module. |
| Build runner image | `build-runner-image.yml` | Builds and tests the runner image; on master it also pushes it to ghcr.io. |
| Build Ubuntu desktop image | `build-ubuntu-desktop-image.yml` | Builds, tests (FreeRDP) and scans the worker-4 desktop image; on master it pushes it and opens a pull request that pins its digest. |
| Test Ubuntu desktop tools | `test-ubuntu-desktop-tools.yml` | Runs install-tools (Chrome, the AWS CLI and the rest) on the pinned desktop image with the chart's restrictions, then checks that the chart's start hook reinstalls them in a new container. |

## By hand, on the cluster (master only, environment `contabo-k3s`)

| Workflow | File | What it does |
|---|---|---|
| Create Contabo k3s | `create-contabo-k3s.yml` | Plans or applies the servers, k3s and the infrastructure in `minikube-infrastructure/`. |
| Worker-3 desktop | `contabo-worker-desktop.yml` | Installs, checks or removes the desktop on worker-3. |
| Contabo k3s CI access | `contabo-k3s-ci-access.yml` | The tunnel key and ServiceAccount tokens that other repositories use to reach the API. |
| Lab browser proxy | `lab-us-proxy.yml` | Retired with the Lab browser (moks-cms D-444): no schedule; plan, or destroy to remove the Oracle VM and Secret `lab-browser-proxy`. |
| Update IP allow-list | `update-ip-allow-list.yml` | Runs when `contabo-k3s/ip-allow-list.json` changes on master (or by hand for the secrets) and puts the admin and RDP addresses on the gateway's allow-lists in about a minute, without Terraform. `"rdp": "disabled"` revokes RDP for everyone; the run fails unless it confirms the gateway does what the file says (outputs `rdp-mode`, `rdp-result`). |

| Ubuntu Desktop - Management | `ubuntu-desktop-management.yml` | Status, health check, start, stop, restart, the password and the installed tools (Chrome and the rest, install-tools) of the desktop on worker-4 (docs/contabo-worker-4-desktop.md). |
| Ubuntu Desktop - Tool cache | `ubuntu-desktop-tool-cache.yml` | The desktop's tool cache in namespace `ubuntu-desktop` on worker-4 (KAN-255): status, its R2 Secret, copying the old Lab cache's files from namespace `jithendar`, the end-to-end check from the desktop, and removing the old cache (confirm `yes`). Its own queue (docs/contabo-worker-4-desktop.md, Tool cache). |
| Security audit (Contabo k3s) | `security-audit.yml` | Look-only check of the servers and the cluster for signs of unknown access (`contabo-k3s/security-audit.sh`). Changes nothing; its own queue. |
| Rotate the root SSH key (Contabo k3s) | `rotate-ssh-key.yml` | Replaces `SSH_PRIVATE_KEY` on every node and in environment `contabo-k3s` (`contabo-k3s/rotate-ssh-key.sh`). `check` (default) changes nothing; `rotate` saves the new key before it takes the old one out, keeps its state in variable `SSH_ROTATION_STATE`, and resumes a rotation that stopped partway. Same queue as the cluster runs. |

The first five share one queue (`concurrency: terraform-contabo-k3s`), so none of them runs while another changes the
cluster, and a running one is never cancelled. GitHub keeps one waiting run per queue: start a second run only after
the first has started. Ubuntu Desktop - Management has its own queue: it only touches namespace `ubuntu-desktop`, so
its status can be read while an apply runs.

## On a schedule (and by hand)

| Workflow | File | When |
|---|---|---|
| Disk cleanup | `disk-cleanup.yml` | Every day at 06:00 IST; skips that day while a workflow of the shared queue runs or waits. |

It has its own queue: in the shared queue above, a scheduled run would replace a waiting apply.

The Lab browser proxy (`lab-us-proxy.yml`, above) no longer runs on a schedule (moks-cms D-444). Run destroy once;
then the workflow and `lab-us-proxy/` can go. `lab-secrets.yml` (Secrets `seo-lab-research` and
`lab-tool-cache-r2` in `jithendar`) is gone; the environment secrets it read stay for KAN-255.

## Shared pieces

- `.github/actions/contabo-k3s-setup`: Terraform, Ansible, the SSH key and AWS credentials for the cluster's state.
- `.github/actions/contabo-k3s-kubeconfig`: the Kubernetes API through an SSH tunnel to the control-plane node (the API
  only answers the admin addresses), with `KUBECONFIG` and `MASTER` set for the rest of the job.
- `REDACT`: the one sed program that masks addresses and ids in what Terraform, Ansible and kubectl print. Every
  workflow that reaches the cluster sets the same value; `tests/test_workflows.py` checks that they match and that no
  workflow opens the tunnel on its own.
