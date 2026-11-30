R=mrjithendar/k8s-deployments

# 1. Create the environment, usable from master only
gh api -X PUT repos/$R/environments/contabo-k3s \
  -F 'deployment_branch_policy[protected_branches]=false' \
  -F 'deployment_branch_policy[custom_branch_policies]=true'
gh api -X POST repos/$R/environments/contabo-k3s/deployment-branch-policies -f name=master

# 2. Create the join token once (kept in your Keychain), then upload it
security add-generic-password -a "$USER" -s contabo-k3s-token -w "$(openssl rand -hex 32)"
security find-generic-password -s contabo-k3s-token -w | gh secret set K3S_TOKEN --env contabo-k3s -R $R

# 3. Upload the SSH key, only if it has no passphrase
ssh-keygen -y -P '' -f ~/.ssh/ovh_k3s >/dev/null && \
  gh secret set SSH_PRIVATE_KEY --env contabo-k3s -R $R < ~/.ssh/ovh_k3s

# 4. The Contabo API values (each command asks for the value)
gh secret set CONTABO_CLIENT_ID     --env contabo-k3s -R $R
gh secret set CONTABO_CLIENT_SECRET --env contabo-k3s -R $R
gh secret set CONTABO_API_USER      --env contabo-k3s -R $R
gh secret set CONTABO_API_PASSWORD  --env contabo-k3s -R $R

# 5. Your public IP, so only you can reach the Kubernetes API
gh secret set ADMIN_CIDRS --env contabo-k3s -R $R --body "$(curl -4 -s https://ifconfig.me)/32"

# Check: should list 7 names
gh secret list --env contabo-k3s -R $R