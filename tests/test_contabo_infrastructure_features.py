"""create-contabo-k3s.yml's Infrastructure job: Grafana's admin login, the optional features (Tempo, PostgreSQL backups,
Cloudflare Access) from environment contabo-k3s (contabo-k3s/infrastructure-features.sh), and the Grafana org "Public"
(scripts/grafana/public-org.sh). The scripts run against stand-ins for kubectl, aws and curl."""
import base64
import json
import os
from pathlib import Path
import re
import subprocess

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = yaml.safe_load((ROOT / '.github/workflows/create-contabo-k3s.yml').read_text())
JOB = WORKFLOW['jobs']['infrastructure']
FEATURES = ROOT / 'contabo-k3s/infrastructure-features.sh'
PUBLIC_ORG = ROOT / 'scripts/grafana/public-org.sh'
ACCOUNT = re.search(r'account_id\s*=\s*"([0-9a-f]{32})"',
                    (ROOT / 'contabo-k3s/terraform/nodes.auto.tfvars').read_text()).group(1)

TEMPO_KEY, TEMPO_SECRET = 'tempo-key-id-0123456789abcdef', 'tempo-secret-' + 'a' * 40
BACKUP_KEY, BACKUP_SECRET = 'backup-key-id-0123456789abcdef', 'backup-secret-' + 'b' * 40
ALL = {
    'TEMPO_R2_BUCKET': 'contabo-traces', 'TEMPO_RETENTION': '720h',
    'TEMPO_R2_ACCESS_KEY_ID': TEMPO_KEY, 'TEMPO_R2_SECRET_ACCESS_KEY': TEMPO_SECRET,
    'POSTGRES_BACKUP_R2_BUCKET': 'contabo-postgres-backups',
    'POSTGRES_BACKUP_R2_ACCESS_KEY_ID': BACKUP_KEY, 'POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY': BACKUP_SECRET,
    'CLOUDFLARE_ACCESS_TEAM_DOMAIN': 'jithendar.cloudflareaccess.com',
    'CLOUDFLARE_ACCESS_AUDIENCES': 'aud-one, aud-two',
}
SECRETS = [TEMPO_KEY, TEMPO_SECRET, BACKUP_KEY, BACKUP_SECRET]


def step(name):
    """Index of the Infrastructure job's step whose name starts with `name`."""
    return next(i for i, s in enumerate(JOB['steps']) if s.get('name', '').startswith(name))


# The workflow.

def test_grafana_s_login_is_written_before_the_gateway_s_logins_are_built():
    run = JOB['steps'][step('Prerequisites on the cluster')]['run']
    assert run.index('monitoring-auth') < run.index('gateway-basic-auth.py')
    assert 'for ns in istio-ingress cert-manager roboshop-ai monitoring $apps' in run
    # An apply without the login stops before Helm waits 10 minutes on a Grafana that cannot start; a plan warns.
    assert 'if [[ "$ACTION" == apply ]]; then echo "::error::$message"; exit 1; fi' in run


def test_features_and_the_grafana_org_come_after_the_bootstrap_and_before_the_plan():
    assert step('Bootstrap CloudNativePG CRDs') < step('Optional features') < step('Grafana org Public') \
        < step('terraform plan') < step('terraform apply')
    assert JOB['steps'][step('Grafana org Public')]['if'] == "inputs.action == 'apply'"
    assert 'if' not in JOB['steps'][step('Optional features')], 'a plan shows the features too'


def test_the_features_step_is_not_redacted_so_its_masks_work():
    features = JOB['steps'][step('Optional features')]
    assert features['run'] == 'bash contabo-k3s/infrastructure-features.sh'
    for name in ('TEMPO_R2_ACCESS_KEY_ID', 'TEMPO_R2_SECRET_ACCESS_KEY',
                 'POSTGRES_BACKUP_R2_ACCESS_KEY_ID', 'POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY'):
        assert features['env'][name] == '${{ secrets.%s }}' % name
    for name in ('TEMPO_R2_BUCKET', 'TEMPO_RETENTION', 'POSTGRES_BACKUP_R2_BUCKET', 'POSTGRES_BACKUP_RETENTION',
                 'CLOUDFLARE_ACCESS_TEAM_DOMAIN', 'CLOUDFLARE_ACCESS_AUDIENCES', 'CLOUDFLARE_ACCOUNT_ID'):
        assert features['env'][name] == '${{ vars.%s }}' % name


def test_grafana_runs_without_the_public_org_until_the_org_exists():
    run = JOB['steps'][step('Grafana org Public')]['run']
    assert "-var 'grafana_public=null' -target=helm_release.grafana" in run
    assert run.index('-target=helm_release.grafana') < run.index('scripts/grafana/public-org.sh --expect "$want"')


def test_secrets_reach_the_new_steps_only_through_env():
    for name in ('Prerequisites on the cluster', 'Optional features', 'Grafana org Public'):
        assert '${{' not in JOB['steps'][step(name)]['run'], name


def test_contabo_variables_turn_public_grafana_on_and_leave_the_rest_to_the_workflow():
    text = (ROOT / 'minikube-infrastructure/vars/contabo-k3s.tfvars').read_text()
    assert re.search(r'^grafana_public = \{\n  org_id = 2\n\}', text, re.M)
    # A value in the file would override TF_VAR_* from the workflow.
    for name in ('tempo', 'postgres_backups', 'cloudflare_access', 'k8s_mcp'):
        assert not re.search(rf'^{name}\s*=', text, re.M), name


# infrastructure-features.sh

@pytest.fixture
def fakes(tmp_path):
    bin_dir = tmp_path / 'bin'
    bin_dir.mkdir()
    (bin_dir / 'aws').write_text(r'''#!/usr/bin/env bash
{ printf 'ARGV %s\n' "$*"; printf 'KEY %s SESSION %s REGION %s\n' "$AWS_ACCESS_KEY_ID" "${AWS_SESSION_TOKEN:-none}" "$AWS_REGION"; } >> "$FAKE_DIR/aws.log"
for op in $FAKE_AWS_REFUSE; do
  [[ " $* " == *" $op "* ]] && { echo "An error occurred (AccessDenied) when calling the $op operation: Access Denied" >&2; exit 254; }
done
exit 0
''')
    (bin_dir / 'kubectl').write_text(r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/kubectl.log"
case " $* " in
  *" config current-context "*) echo contabo-k3s ;;
  *" get namespace postgres-db "*) [[ -z "$FAKE_NO_POSTGRES_DB" ]] ;;
  *" get namespace "*) exit 0 ;;
  *" apply -f - "*) n=$(ls "$FAKE_DIR" | grep -c '^applied') ; cat > "$FAKE_DIR/applied$n.json" ;;
  *" get secret monitoring-auth "*)
    [[ "$*" == *username* ]] && printf '%s' admin | base64 || printf '%s' 'pa"ss\word' | base64 ;;
  *" port-forward "*) exec sleep 30 ;;
esac
''')
    for f in bin_dir.iterdir():
        f.chmod(0o755)
    return tmp_path


def run_features(fakes, env, **extra):
    github_env, summary = fakes / 'github_env', fakes / 'summary'
    github_env.write_text('')
    full = {
        'PATH': f'{fakes / "bin"}:{os.environ["PATH"]}', 'HOME': str(fakes), 'FAKE_DIR': str(fakes),
        'GITHUB_ENV': str(github_env), 'GITHUB_STEP_SUMMARY': str(summary),
        'AWS_SESSION_TOKEN': 'the-job-s-oidc-session', 'FAKE_AWS_REFUSE': '', 'FAKE_NO_POSTGRES_DB': '',
        **env, **extra,
    }
    result = subprocess.run(['bash', str(FEATURES)], env=full, capture_output=True, text=True, timeout=60)
    exported = dict(line.split('=', 1) for line in github_env.read_text().splitlines())
    return result, exported, summary.read_text() if summary.exists() else ''


def applied(fakes):
    return [json.loads(p.read_text()) for p in sorted(fakes.glob('applied*.json'))]


def logs(fakes):
    return ''.join((fakes / name).read_text() for name in ('aws.log', 'kubectl.log') if (fakes / name).exists())


def test_nothing_set_leaves_every_feature_off(fakes):
    result, exported, summary = run_features(fakes, {})
    assert result.returncode == 0, result.stderr
    assert exported == {} and applied(fakes) == [] and not (fakes / 'aws.log').exists()
    for feature in ('Tempo', 'PostgreSQL backups', 'Cloudflare Access'):
        assert re.search(rf'^\| {feature} \| off: set ', summary, re.M), feature


def test_every_value_set_turns_all_three_on(fakes):
    result, exported, summary = run_features(fakes, ALL)
    assert result.returncode == 0, result.stdout + result.stderr
    assert json.loads(exported['TF_VAR_tempo']) == {
        'account_id': ACCOUNT, 'bucket': 'contabo-traces', 'retention': '720h'}
    # No retention set: the variable's default applies.
    assert json.loads(exported['TF_VAR_postgres_backups']) == {
        'account_id': ACCOUNT, 'bucket': 'contabo-postgres-backups'}
    assert json.loads(exported['TF_VAR_cloudflare_access']) == {
        'team_domain': 'jithendar.cloudflareaccess.com', 'audiences': ['aud-one', 'aud-two']}
    tempo, backup = applied(fakes)
    assert (tempo['metadata']['namespace'], tempo['metadata']['name']) == ('observability', 'tempo-r2')
    assert base64.b64decode(tempo['data']['AWS_SECRET_ACCESS_KEY']).decode() == TEMPO_SECRET
    assert (backup['metadata']['namespace'], backup['metadata']['name']) == ('postgres-db', 'postgres-backup-r2')
    assert base64.b64decode(backup['data']['ACCESS_KEY_ID']).decode() == BACKUP_KEY
    assert '| Tempo | on: bucket `contabo-traces`, traces kept 720h |' in summary
    assert f'::add-mask::{ACCOUNT}' in result.stdout and '::add-mask::aud-two' in result.stdout


def test_r2_is_reached_with_each_feature_s_own_keys_and_never_on_a_command_line(fakes):
    result, _, _ = run_features(fakes, ALL)
    assert result.returncode == 0, result.stderr
    aws = (fakes / 'aws.log').read_text()
    for op in ('list-objects-v2', 'put-object', 'delete-object'):
        assert f'--endpoint-url https://{ACCOUNT}.r2.cloudflarestorage.com s3api {op} --bucket contabo-traces' in aws
        assert f's3api {op} --bucket contabo-postgres-backups' in aws
    assert f'KEY {TEMPO_KEY} SESSION none REGION auto' in aws and f'KEY {BACKUP_KEY} SESSION none' in aws
    argv = '\n'.join(line for line in logs(fakes).splitlines() if not line.startswith('KEY '))
    for secret in SECRETS:
        assert secret not in argv


def test_a_retention_and_an_account_of_the_owner_s_choosing_are_passed_on(fakes):
    other = 'f' * 32
    result, exported, _ = run_features(fakes, {**ALL, 'POSTGRES_BACKUP_RETENTION': '30d', 'CLOUDFLARE_ACCOUNT_ID': other})
    assert result.returncode == 0, result.stderr
    assert json.loads(exported['TF_VAR_postgres_backups']) == {
        'account_id': other, 'bucket': 'contabo-postgres-backups', 'retention': '30d'}
    assert json.loads(exported['TF_VAR_tempo'])['account_id'] == other


@pytest.mark.parametrize('missing', ['TEMPO_RETENTION', 'POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY', 'CLOUDFLARE_ACCESS_AUDIENCES'])
def test_some_values_without_the_others_stop_before_anything_is_written(fakes, missing):
    result, exported, _ = run_features(fakes, {k: v for k, v in ALL.items() if k != missing})
    assert result.returncode == 1
    assert f'not set in environment contabo-k3s: {missing}' in result.stdout
    assert exported == {} and applied(fakes) == []


def test_keys_r2_refuses_stop_before_anything_is_written(fakes):
    result, exported, _ = run_features(fakes, ALL, FAKE_AWS_REFUSE='put-object')
    assert result.returncode == 1
    assert 'Tempo: R2 refused to write to bucket contabo-traces' in result.stdout
    assert 'PostgreSQL backups: R2 refused to write to bucket contabo-postgres-backups' in result.stdout
    assert exported == {} and applied(fakes) == []


def test_tempo_and_backups_never_share_a_bucket(fakes):
    result, exported, _ = run_features(fakes, {**ALL, 'POSTGRES_BACKUP_R2_BUCKET': 'contabo-traces'})
    assert result.returncode == 1 and 'is Tempo\'s too' in result.stdout and exported == {}


def test_backups_wait_for_the_apply_that_creates_their_namespace(fakes):
    result, exported, summary = run_features(fakes, ALL, FAKE_NO_POSTGRES_DB='1')
    assert result.returncode == 0, result.stderr
    assert 'TF_VAR_postgres_backups' not in exported and 'TF_VAR_tempo' in exported
    assert [s['metadata']['name'] for s in applied(fakes)] == ['tempo-r2']
    assert 'namespace postgres-db does not exist yet' in summary


# scripts/grafana/public-org.sh

@pytest.fixture
def grafana(fakes):
    (fakes / 'bin' / 'curl').write_text(r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/curl.log"
args=("$@") out="" url=""
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    -o) out="${args[i+1]}" ;;
    -K) cat > "$FAKE_DIR/curl-config" ;;
    http*) url="${args[i]}" ;;
  esac
done
case "$url" in
  */grafana/api/health) exit 0 ;;
  */grafana/api/orgs/name/Public)
    if [[ -f "$FAKE_DIR/org" ]]; then echo "{\"id\":$(cat "$FAKE_DIR/org")}" > "$out"; printf 200
    else echo '{"message":"Organization not found"}' > "$out"; printf 404; fi ;;
  */grafana/api/orgs)
    echo "$FAKE_NEXT_ORG_ID" > "$FAKE_DIR/org"
    echo "{\"message\":\"Organization created\",\"orgId\":$FAKE_NEXT_ORG_ID}" > "$out"; printf 200 ;;
  *) exit 7 ;;
esac
''')
    (fakes / 'bin' / 'curl').chmod(0o755)
    return fakes


def run_public_org(fakes, *args, next_id='2'):
    env = {'PATH': f'{fakes / "bin"}:{os.environ["PATH"]}', 'HOME': str(fakes), 'FAKE_DIR': str(fakes),
           'FAKE_NEXT_ORG_ID': next_id, 'GRAFANA_LOCAL_PORT': '13999'}
    return subprocess.run(['bash', str(PUBLIC_ORG), *args], env=env, capture_output=True, text=True, timeout=60)


def test_the_org_is_created_once_then_found(grafana):
    first = run_public_org(grafana, '--expect', '2')
    assert first.returncode == 0, first.stderr
    assert first.stdout.strip() == '2' and 'created: id 2' in first.stderr
    assert 'POST -d {"name":"Public"} http://127.0.0.1:13999/grafana/api/orgs' in (grafana / 'curl.log').read_text()
    again = run_public_org(grafana, '--expect', '2')
    assert again.returncode == 0 and again.stdout.strip() == '2' and 'exists: id 2' in again.stderr
    assert (grafana / 'curl.log').read_text().count('-X POST') == 1


def test_another_id_than_the_variables_file_s_stops(grafana):
    result = run_public_org(grafana, '--expect', '2', next_id='3')
    assert result.returncode == 1 and 'set org_id = 3' in result.stderr


def test_the_admin_login_goes_to_curl_on_stdin_not_its_command_line(grafana):
    assert run_public_org(grafana).returncode == 0
    assert (grafana / 'curl-config').read_text() == 'user = "admin:pa\\"ss\\\\word"\n'
    assert 'pa"ss' not in (grafana / 'curl.log').read_text()


# The Kubernetes MCP server (docs/k8s-mcp.md): one variable, the AUD tag of its own Access application.
MCP_AUD = '0123456789abcdef' * 4


def test_the_mcp_server_is_on_with_its_aud_tag_and_cloudflare_access(fakes):
    result, exported, summary = run_features(fakes, {**ALL, 'K8S_MCP_ACCESS_AUD': MCP_AUD})
    assert result.returncode == 0, result.stdout + result.stderr
    assert json.loads(exported['TF_VAR_k8s_mcp']) == {'access_audience': MCP_AUD}
    assert f'::add-mask::{MCP_AUD}' in result.stdout
    assert '| Kubernetes MCP server | on: https://jithendar.com/k3s-mcp |' in summary


def test_the_mcp_server_stays_off_without_its_aud_tag(fakes):
    result, exported, summary = run_features(fakes, ALL)
    assert result.returncode == 0, result.stderr
    assert 'TF_VAR_k8s_mcp' not in exported
    assert '| Kubernetes MCP server | off: set K8S_MCP_ACCESS_AUD' in summary


@pytest.mark.parametrize('env, problem', [
    ({'K8S_MCP_ACCESS_AUD': MCP_AUD}, 'needs Cloudflare Access too'),
    ({**ALL, 'K8S_MCP_ACCESS_AUD': 'not-an-aud'}, 'is not an AUD tag'),
])
def test_the_mcp_server_stops_the_job_when_it_cannot_be_reached_safely(fakes, env, problem):
    result, exported, _ = run_features(fakes, env)
    assert result.returncode == 1 and problem in result.stdout
    assert exported == {}


def test_the_workflow_passes_the_mcp_aud_tag_as_a_variable():
    features = JOB['steps'][step('Optional features')]
    assert features['env']['K8S_MCP_ACCESS_AUD'] == '${{ vars.K8S_MCP_ACCESS_AUD }}'
