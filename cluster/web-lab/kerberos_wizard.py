"""Exercise the existing MIT KDC flow and capture only observed milestones."""
from pathlib import Path
import re
import json
from playwright.sync_api import expect


def failed_tasks(page, base, site, password):
    cluster = json.loads((Path(site) / "web-install.json").read_text())["cluster_name"]
    api = base + "/api/v1/clusters/" + cluster
    response = page.request.get(api + "/requests", params={"fields": "Requests/request_status"})
    if not response.ok:
        raise RuntimeError(f"Could not list Ambari requests: HTTP {response.status}")
    for request in response.json()["items"]:
        item = request["Requests"]
        if item["request_status"] not in ("FAILED", "TIMEDOUT", "ABORTED"):
            continue
        url = api + "/requests/" + str(item["id"]) + "/tasks"
        tasks = page.request.get(url, params={"fields": "Tasks/status,Tasks/role,Tasks/command"}).json()["items"]
        for task in tasks:
            row = task["Tasks"]
            if row["status"] not in ("FAILED", "TIMEDOUT", "ABORTED"):
                continue
            print("Ambari failure", item["id"], row["id"], row["role"], row["command"], row["status"], flush=True)
            if row["status"] == "ABORTED":
                continue
            detail = page.request.get(url + "/" + str(row["id"]), params={"fields":"Tasks/stderr,Tasks/stdout"}).json()["Tasks"]
            log = (detail.get("stdout") or "") + "\n" + (detail.get("stderr") or "")
            lines = [line.replace(password, "[redacted]")[:480] for line in log.splitlines()
                     if re.search(r"exception|error|fail|timed?\s*out|denied|refused|not found", line, re.I)
                     and not re.search(r"password|secret|token|keytab|credential|PG!|\b[0-9a-f]{32,}\b|\bexport\b", line, re.I)]
            print("\n".join(lines[-15:]), flush=True)


def enable(page, base, site, shot):
    page.goto(base + "/#/main/admin/kerberos")
    page.locator(".admin-enable-security-btn").click(timeout=90000)
    first = page.locator("#kerberos-wizard-step1")
    warning = page.locator(".modal:visible").filter(has_text="ResourceManager state will be formatted")
    warning.or_(first).first.wait_for(timeout=90000)
    if warning.is_visible():
        # Disposable isolated CI cluster, before submission of any user workloads.
        expect(warning).to_contain_text("YARN log and local dir will be deleted")
        shot("k00-yarn-warning")
        warning.get_by_text("Proceed Anyway", exact=True).click()
    first.wait_for(timeout=90000)
    first.get_by_text(re.compile("Existing MIT KDC", re.I)).first.click()
    checks = first.locator("#kerberos-step1-prerequisites-body .checkbox")
    expect(checks).to_have_count(3)
    for row in checks.all():
        field = row.locator("input[type=checkbox]")
        if not field.is_checked():
            row.locator("label").click()
        expect(field).to_be_checked()
    expect(page.locator("#submit-kerberos-step1")).to_be_enabled()
    shot("k01-existing-mit")
    page.locator("#submit-kerberos-step1").click()
    page.wait_for_url("**/enable/step2", timeout=120000)
    scope = page
    scope.locator('input[data-qa="kdc_hosts"]:visible').wait_for(timeout=90000)
    password = (Path(site) / "private/kdc-admin.password").read_text().strip()
    def report_error(response):
        if response.status >= 400 and response.url.split("?")[0].endswith("/requests"):
            try:
                reason = response.json().get("message", "").replace(password, "[redacted]")
                # Keep the error description, discarding echoed commands or request bodies.
                reason = re.split(r"(?im)command:|stdout:|request body:|credential[s]?\s*[:=]", reason)[0]
                reason = re.sub(r"[a-fA-F0-9]{32,}", "[redacted]", reason)
                print("Ambari Kerberos HTTP", response.status, reason[:900], flush=True)
            except Exception:
                print("Ambari Kerberos HTTP", response.status, flush=True)
    page.on("response", report_error)
    values = {"realm": "PROD.EXAMPLE.INTERNAL", "kdc_hosts": "yum.prod.example.internal",
              "admin_server_host": "yum.prod.example.internal", "admin_principal": "ambari/admin@PROD.EXAMPLE.INTERNAL"}
    for key, value in values.items():
        field = scope.locator(f'[data-qa="{key}"]:visible').first
        field.wait_for()
        field.fill(value)
        field.press("Tab")
        expect(field).to_have_value(value)
    try:
        for field in scope.locator('input[type="password"]:visible').all():
            field.fill(password)
            field.press("Tab")
    except Exception:
        raise RuntimeError("Could not fill KDC credential") from None
    page.get_by_text("Advanced kerberos-env", exact=True).click()
    admin_service = page.locator('input[data-qa="kadmin_principal_name"]:visible')
    admin_service.fill("kadmin/admin")
    admin_service.press("Tab")
    expect(admin_service).to_have_value("kadmin/admin")
    shot("k02-kadmin-service")
    page.get_by_text("Advanced kerberos-env", exact=True).click()
    shot("k02-configure")
    for step in range(2, 9):
        page.wait_for_url(f"**/enable/step{step}", timeout=90000)
        button = page.locator(f"#submit-kerberos-step{step}")
        if step >= 6:
            status_expr = "(n) => require('app').router.get('kerberosWizardStep' + n + 'Controller.status')"
            page.wait_for_function(
                "(n) => ['COMPLETED','FAILED'].includes((" + status_expr + ")(n))",
                arg=step, timeout=1200000)
            status = page.evaluate(status_expr, step)
            shot(f"k{step:02d}-{status}")
            if status != "COMPLETED":
                failed_tasks(page, base, site, password)
                raise RuntimeError(f"Kerberos wizard step {step} ended with {status}")
            button = page.locator('.modal:visible .wizard-footer button:visible').filter(
                has_text=re.compile("Complete" if step == 8 else "Next", re.I))
        expect(button).to_be_enabled(timeout=360000)
        button.click()
        if step < 8:
            page.wait_for_url(f"**/enable/step{step+1}", timeout=90000)
            shot(f"k{step:02d}-submitted")
        else:
            # Complete reloads the document. The step result was captured before clicking.
            page.wait_for_url("**/#/main/admin/kerberos", timeout=90000)
