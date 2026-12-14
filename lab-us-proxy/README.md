# Lab egress proxy (Oracle Cloud Always Free)

The lab browser (moks-cms D-277, KAN-114) reaches every website through this proxy, so sites see a visitor in the
tenancy's home region instead of the Contabo nodes in Germany (no German pages, no EU cookie notices). One Always Free
VM in the home region runs Squid on port 3128: by default the Always Free maximum (owner 2026-12-14),
`VM.Standard.A1.Flex` with 2 Arm OCPUs, 12 GB and a 200 GB boot volume (this tenancy's A1 limit); workflow input `size: micro` uses
`VM.Standard.E2.1.Micro` (1/8 OCPU, 1 GB, 50 GB) when A1 answers "Out of host capacity". Oracle cannot turn
one into the other: the first switch of a VM made before 2026-12-14's replace rule needs input `replace_vm` once. The owner's tenancy has home region India
South (Hyderabad, `ap-hyderabad-1`, 2026-12-14), so websites see an Indian visitor; a US address would need a tenancy
with a US home region, or a paid VM in a subscribed US region. Squid:

- only the cluster's nodes may connect (OCI security list, from the addresses in the cluster's Terraform state);
- a password is required (random, in this Terraform state and in Secret `jithendar/lab-browser-proxy`);
- any website on any port except the mail ports (25, 465, 587); private, link-local and metadata addresses are refused;
- no cache, no `X-Forwarded-For`, no `Via`; no SSH port open (the VM is set up by cloud-init and replaced, never
  logged in to); Ubuntu security updates install themselves.

Run **Actions → Lab US proxy (Oracle Cloud)**: `plan`, then `apply`. `apply` checks the proxy from the control-plane
node (the answer must come from the home region's country, never Germany, and a request without the password must get 407) and writes the Secret. Run
`apply` again after the cluster's nodes change. `destroy` removes the Secret, then the VM and its network.

## One-time setup (owner, in the browser and on github.com)

1. Sign up at <https://signup.cloud.oracle.com>. The **home region** decides the proxy's country: Always Free
   resources exist only there, and it cannot be changed later. Oracle asks for a card to check identity; Always Free
   resources are not charged.
2. In the OCI console: Profile → **API keys** → Add API key → *Generate API key pair* → download the private key →
   Add. The page then shows a configuration file preview with `user`, `fingerprint`, `tenancy` and `region`.
3. In `mrjithendar/k8s-deployments` → Settings → Environments → **contabo-k3s**, add these secrets:

   | Secret | Value |
   |---|---|
   | `OCI_TENANCY_OCID` | `tenancy=` from the preview (starts `ocid1.tenancy.`) |
   | `OCI_USER_OCID` | `user=` from the preview (starts `ocid1.user.`, not the email) |
   | `OCI_FINGERPRINT` | `fingerprint=` from the preview |
   | `OCI_PRIVATE_KEY` | the whole downloaded `.pem` file, `BEGIN`/`END` lines included |
   | `OCI_REGION` | the **home region** (region menu → "Home region"), such as `ap-hyderabad-1` |

   `SSH_PRIVATE_KEY` and the variable `MK4_TERRAFORM_ROLE_ARN` are already there.
4. Run the workflow with `apply`.

The state is `s3://jithendardharmapuri/terraform/lab-us-proxy.tfstate`.

## Always up, one address

- **Fixed address.** The VM has no address of its own; a reserved public address (`oci_core_public_ip.proxy`) moves to
  each new VM before the old one goes. The cluster's Secret keeps the same address through every rebuild. The first
  apply after this change makes a new VM and moves the Secret to the reserved address once.
- **Checked every 30 minutes.** The workflow's schedule runs `check`: the same check as after an apply
  (`check-proxy.sh`, from the control-plane node: a website answers outside Germany, no password gets 407).
- **Repaired by itself.** If the check fails, the run makes a new VM (same shape, settings and password) on the same
  address and checks again. If that fails too, the run fails: GitHub's failed-run e-mail is the alert.
- **Never a silent German address.** jithendar.com sets `LAB_BROWSER_PROXY_REQUIRED=true`: the browser refuses pages
  when no proxy is set, and a dead proxy shows as a proxy error in the lab run.

## Diagnose

`diagnose` applies with SSH open to the control-plane node only, captures the VM's traffic with tcpdump while the lab
browser (Chromium and Playwright's request API) opens Google and Bing through the proxy, prints Squid's log and the
packets of those connections in the run's log (node and proxy addresses masked), and then closes SSH again, even when
a step fails. The VM carries the cluster's SSH public key (user `ubuntu`); port 22 is otherwise closed.
