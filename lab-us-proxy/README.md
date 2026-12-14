# Lab US proxy (Oracle Cloud Always Free)

The lab browser (moks-cms D-277, KAN-114) reaches every website through this proxy, so sites see a visitor in the
United States, not the Contabo nodes in Germany. One Always Free VM (`VM.Standard.E2.1.Micro`) in the tenancy's US
home region runs Squid on port 3128:

- only the cluster's nodes may connect (OCI security list, from the addresses in the cluster's Terraform state);
- a password is required (random, in this Terraform state and in Secret `jithendar/lab-browser-proxy`);
- websites only (ports 80 and 443); private, link-local and metadata addresses are refused;
- no cache, no `X-Forwarded-For`, no `Via`; no SSH port open (the VM is set up by cloud-init and replaced, never
  logged in to); Ubuntu security updates install themselves.

Run **Actions → Lab US proxy (Oracle Cloud)**: `plan`, then `apply`. `apply` checks the proxy from the control-plane
node (the answer must come from `US`, and a request without the password must get 407) and writes the Secret. Run
`apply` again after the cluster's nodes change. `destroy` removes the Secret, then the VM and its network.

## One-time setup (owner, in the browser and on github.com)

1. Sign up at <https://signup.cloud.oracle.com>. **Home region: a US one** (US East (Ashburn), US West (Phoenix),
   US West (San Jose) or US Midwest (Chicago)). Always Free resources exist only in the home region, and it cannot
   be changed later. Oracle asks for a card to check identity; Always Free resources are not charged.
2. In the OCI console: Profile → **API keys** → Add API key → *Generate API key pair* → download the private key →
   Add. The page then shows a configuration file preview with `user`, `fingerprint`, `tenancy` and `region`.
3. In `mrjithendar/k8s-deployments` → Settings → Environments → **contabo-k3s**, add these secrets:

   | Secret | Value |
   |---|---|
   | `OCI_TENANCY_OCID` | `tenancy=` from the preview |
   | `OCI_USER_OCID` | `user=` from the preview |
   | `OCI_FINGERPRINT` | `fingerprint=` from the preview |
   | `OCI_PRIVATE_KEY` | the whole downloaded `.pem` file, `BEGIN`/`END` lines included |
   | `OCI_REGION` | `region=` from the preview, such as `us-ashburn-1` |

   `SSH_PRIVATE_KEY` and the variable `MK4_TERRAFORM_ROLE_ARN` are already there.
4. Run the workflow with `apply`.

The state is `s3://jithendardharmapuri/terraform/lab-us-proxy.tfstate`.
