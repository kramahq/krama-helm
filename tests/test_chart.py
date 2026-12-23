#!/usr/bin/env python3
"""Checks of the chart that need no cluster: `python tests/test_chart.py` (needs helm, git and PyYAML).

- values/*.yaml must render and lint. The `# expect:` lines at the top of a file say what the result must hold.
- refused/*.yaml must be refused, with the text after `# error:` in the message.
- compat/*.yaml must render the same objects as the tag BASE did, but for what `allowed_change` takes away.

With --out DIR the rendered manifests of values/ are written there, for a schema validator.
"""

import argparse
import base64
import json
import pathlib
import subprocess
import sys
import tempfile

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
TESTS = ROOT / "tests"
BASE = "chart-0.1.2"


def helm(*args):
    p = subprocess.run(["helm", *map(str, args)], capture_output=True, text=True, encoding="utf-8")
    return p.returncode, p.stdout, p.stderr


def template(chart, values, release="krama", namespace="krama-system", extra=()):
    return helm("template", release, chart, "-n", namespace, "-f", values, "--kube-version", "1.34.0", *extra)


def objects(text):
    found = {}
    for o in yaml.safe_load_all(text):
        if o:
            key = f"{o['kind']}/{o['metadata']['name']}"
            assert key not in found, f"{key} is rendered twice"
            found[key] = o
    return found


def head(path, word):
    lines = path.read_text(encoding="utf-8").splitlines()
    return [l.split(word, 1)[1].strip() for l in lines if l.startswith("# " + word)]


def allowed_change(o):
    """What a chart upgrade may change for a release whose values stay the same."""
    meta = o["metadata"]
    meta.get("labels", {}).pop("helm.sh/chart", None)  # names the chart's version
    if o["kind"] == "PersistentVolumeClaim" and meta.get("annotations") == {"helm.sh/resource-policy": "keep"}:
        del meta["annotations"]
    return o


def server(objs):
    d = next(o for o in objs.values() if o["kind"] == "Deployment")
    return d["spec"]["template"]


def env(objs):
    return {e["name"]: e for e in server(objs)["spec"]["containers"][0]["env"] or []}


def volumes(objs):
    return {v["name"]: v for v in server(objs)["spec"]["volumes"]}


# ---- Things a one-line expectation cannot say ---------------------------------------


def check_no_dangling(name, objs):
    """Every mount has its volume, no volume or variable is named twice, and the selectors select the pods."""
    pod = server(objs)["spec"]
    names = [v["name"] for v in pod["volumes"]]
    assert len(names) == len(set(names)), f"{name}: a volume is named twice"
    for c in pod["containers"] + pod.get("initContainers", []):
        for m in c.get("volumeMounts", []):
            assert m["name"] in names, f"{name}: mount {m['name']} has no volume"
        vars_ = [e["name"] for e in c.get("env") or []]
        assert len(vars_) == len(set(vars_)), f"{name}: a variable is named twice"
    labels = server(objs)["metadata"]["labels"].items()
    for o in objs.values():
        sel = {
            "Service": lambda: o["spec"]["selector"],
            "Deployment": lambda: o["spec"]["selector"]["matchLabels"],
            "PodDisruptionBudget": lambda: o["spec"]["selector"]["matchLabels"],
            "NetworkPolicy": lambda: o["spec"]["podSelector"]["matchLabels"],
        }.get(o["kind"])
        if sel:
            assert sel().items() <= labels, f"{name}: {o['kind']} does not select the server's pods"


def check_no_plain_credentials(name, objs):
    for var, e in env(objs).items():
        if var in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "KRAMA_AZURE_CONNECTION_STRING", "KRAMA_TOKEN"):
            assert "secretKeyRef" in e.get("valueFrom", {}), f"{name}: {var} is not from a Secret"


def check_restart_on_inline_change():
    values = TESTS / "values" / "config-inline.yaml"
    seen = []
    for minutes in (60, 61):
        code, out, err = template(ROOT / "charts/krama", values, extra=["--set", f"config.identity.inline.session.idleMinutes={minutes}"])
        assert code == 0, err
        o = objects(out)
        data = json.loads(o["Secret/krama-identity"]["stringData"]["identity.json"])
        assert data["session"]["idleMinutes"] == minutes
        seen.append(server(o)["metadata"]["annotations"]["checksum/identity"])
    assert seen[0] != seen[1], "the pod template does not change with the inline identity file"


def check_json_text():
    """--set-file gives JSON as text."""
    with tempfile.TemporaryDirectory() as d:
        f = pathlib.Path(d) / "policy.json"
        f.write_text('{"platformAdmins": ["admin@example.com"], "defaultMaxLoops": 2000000}')
        ok = ["--set", "provisioner.enabled=false", "--set-file", f"config.policy.inline={f.as_posix()}"]
        code, out, err = helm("template", "krama", ROOT / "charts/krama", *ok)
        assert code == 0, err
        policy = json.loads(objects(out)["ConfigMap/krama-policy"]["data"]["policy.json"])
        assert policy == {"platformAdmins": ["admin@example.com"], "defaultMaxLoops": 2000000}, policy
        f.write_text("{not json")
        code, _, _ = helm("template", "krama", ROOT / "charts/krama", *ok)
        assert code != 0, "text that is not JSON was accepted"


def check_two_releases():
    """Two releases of one name in two namespaces share no cluster-scoped name once the second asks for its own."""
    values = TESTS / "values" / "unique-names.yaml"
    cluster = {"ClusterRole", "ClusterRoleBinding", "PriorityClass", "ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding"}
    sets = []
    for ns, v in (("one", TESTS / "compat" / "sandboxes.yaml"), ("two", values), ("three", values)):
        code, out, err = template(ROOT / "charts/krama", v, namespace=ns)
        assert code == 0, err
        o = objects(out)
        mine = {k for k in o if k.split("/")[0] in cluster}
        assert len(mine) >= 7, mine
        for other in sets:
            assert not mine & other, mine & other
        sets.append(mine)
        # What the server is told matches what was made.
        e = env(o)
        assert f"PriorityClass/{e['KRAMA_K8S_PRIORITY_ACTIVE']['value']}" in o
        assert f"PriorityClass/{e['KRAMA_K8S_PRIORITY_WARM']['value']}" in o
        role = e["KRAMA_K8S_BIND_CLUSTER_ROLE"]["value"]
        assert f"ClusterRole/{role}" in o
        bind = next(x for k, x in o.items() if k.startswith("ClusterRole/") and k.endswith("-provisioner"))
        assert any(r.get("resourceNames") == [role] for r in bind["rules"])
        vap = next(x for k, x in o.items() if k.startswith("ValidatingAdmissionPolicy/"))
        assert any(f"'{role}'" in x["expression"] or f'"{role}"' in x["expression"] for x in vap["spec"]["validations"])


def check_compat():
    with tempfile.TemporaryDirectory() as d:
        tar = subprocess.run(["git", "-C", ROOT, "archive", "--format=tar", BASE, "charts"], capture_output=True, check=True)
        subprocess.run(["tar", "-x", "-f", "-"], input=tar.stdout, check=True, cwd=d)
        for values in sorted((TESTS / "compat").glob("*.yaml")):
            for release in ("krama", "team"):
                old, new = (template(c, values, release) for c in (pathlib.Path(d) / "charts/krama", ROOT / "charts/krama"))
                assert old[0] == 0 and new[0] == 0, old[2] + new[2]
                a = {k: allowed_change(o) for k, o in objects(old[1]).items()}
                b = {k: allowed_change(o) for k, o in objects(new[1]).items()}
                assert a.keys() == b.keys(), f"{values.name}: {a.keys() ^ b.keys()}"
                for k in a:
                    assert a[k] == b[k], f"{values.name}: {k} differs from {BASE}\n{yaml.dump(a[k])}\n---\n{yaml.dump(b[k])}"
            print(f"ok   same as {BASE}: {values.name}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=pathlib.Path)
    out = ap.parse_args().out
    if out:
        out.mkdir(parents=True, exist_ok=True)
    failed = 0

    def attempt(label, fn):
        nonlocal failed
        try:
            fn()
            print(f"ok   {label}")
        except AssertionError as e:
            failed += 1
            print(f"FAIL {label}: {e}")

    def renders(values):
        code, _, err = helm("lint", "--strict", ROOT / "charts/krama", "-f", values)
        assert code == 0, err
        code, text, err = template(ROOT / "charts/krama", values)
        assert code == 0, err
        objs = objects(text)
        check_no_dangling(values.name, objs)
        check_no_plain_credentials(values.name, objs)
        # Expectations are Python, with the names below. They come from this repository only.
        names = {"objs": objs, "env": env(objs), "volumes": volumes(objs), "pod": server(objs)["spec"], "meta": server(objs)["metadata"]}
        for e in head(values, "expect:"):
            assert eval(e, {"json": json, "base64": base64}, names), f"not true: {e}"
        if out:
            (out / values.name).write_text(text, encoding="utf-8")

    def refused(values):
        want = head(values, "error:")
        assert want, "no `# error:` line"
        code, _, err = template(ROOT / "charts/krama", values)
        assert code != 0, "was accepted"
        for w in want:
            assert w in err, f"the message lacks {w!r}:\n{err}"

    for f in sorted([*(TESTS / "values").glob("*.yaml"), *(TESTS / "compat").glob("*.yaml"), *(ROOT / "examples").glob("krama-*.yaml")]):
        attempt(f"renders: {f.name}", lambda: renders(f))
    for f in sorted((TESTS / "refused").glob("*.yaml")):
        attempt(f"refused: {f.name}", lambda: refused(f))
    attempt("the pod restarts when an inline file changes", check_restart_on_inline_change)
    attempt("a file as JSON text", check_json_text)
    attempt("two releases on one cluster", check_two_releases)
    attempt(f"compatibility with {BASE}", check_compat)
    if failed:
        sys.exit(f"{failed} failed")


if __name__ == "__main__":
    main()
