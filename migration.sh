R=mrjithendar/k8s-deployments
gh api -X PUT repos/$R/environments/cluster-migration --input - <<'EOF'
{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
EOF
gh api -X POST repos/$R/environments/cluster-migration/deployment-branch-policies -f name=master -f type=branch
gh secret set FROM_KUBECONFIG -R $R --env cluster-migration < ~/Desktop/Work/kubeconfig-hetzner.yaml
gh secret set TO_KUBECONFIG   -R $R --env cluster-migration < ~/.kube/contabo-k3s.yaml
gh secret set SSH_PRIVATE_KEY -R $R --env cluster-migration < ~/.ssh/ovh_k3s
gh variable set TO_SSH_USER   -R $R --env cluster-migration --body root