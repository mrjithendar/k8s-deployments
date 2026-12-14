"""Lab run for the workflow's diagnose action (KAN-114): runs inside deploy/seo-agent (kubectl exec -i … python -),
asks the lab for one sandbox run that uses the lab browser through the proxy, and prints the run's output. Chromium
opens Google (which hangs through the proxy) and Bing (which does not); Playwright's request API fetches Google too."""
import json
import os
import urllib.request

from app.execution.lab import lab_run_token

COMMAND = r'''python3 -u - <<'PY'
import os, time
from playwright.sync_api import sync_playwright
with sync_playwright() as p:
    b = p.chromium.connect(os.environ["LAB_BROWSER_WS"])
    ctx = b.new_context()
    t = time.time()
    try:
        r = ctx.request.get("https://www.google.com/", timeout=8000, max_redirects=0)
        print(f"request-api google: {r.status} {round(time.time()-t,1)}s", flush=True)
    except Exception as e:
        print(f"request-api google: ERR {round(time.time()-t,1)}s {str(e).splitlines()[0][:80]}", flush=True)
    for u in ["https://www.google.com/", "https://www.bing.com/"]:
        pg = ctx.new_page()
        t = time.time()
        try:
            pg.goto(u, wait_until="commit", timeout=15000)
            print(f"chromium {u}: ok {round(time.time()-t,1)}s", flush=True)
        except Exception as e:
            print(f"chromium {u}: ERR {round(time.time()-t,1)}s {str(e).splitlines()[0][:60]}", flush=True)
        pg.close()
    b.close()
PY'''

body = json.dumps({"mode": "sandbox", "command": COMMAND, "capture": "none", "run_hint": "proxy-diagnose", "emulators": ["browser"]}).encode()
req = urllib.request.Request(
    "http://localhost:8080/internal/lab/run", data=body, method="POST",
    headers={"Content-Type": "application/json", "Authorization": "Bearer " + lab_run_token(os.environ["SEO_AGENT_CALLBACK_TOKEN"])},
)
res = json.loads(urllib.request.urlopen(req, timeout=600).read().decode())
print(f"exit {res.get('exit_code')} pool_wake {res.get('pool_wake')}")
print(res.get("stdout", ""))
print(res.get("stderr", "")[-1500:])
