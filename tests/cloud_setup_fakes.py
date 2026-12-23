"""Fake ``gcloud`` and ``docker`` programs for the cloud setup tests."""

FAKE_GCLOUD = '''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
open(os.environ["FAKE_GCLOUD_LOG"], "a", encoding="utf-8").write(json.dumps(args) + "\\n")
sys.stderr.write(os.environ.get("FAKE_GCLOUD_SECRET", "SECRET_FAKE_GCLOUD_TOKEN=should-never-print") + "\\n")
bad = os.environ.get("FAKE_GCLOUD_BAD", "")
if bad == "auth": sys.stderr.write("PERMISSION_DENIED: not authorized\\n"); raise SystemExit(1)
if args[:2] == ["builds", "submit"]: sys.stderr.write("builds submit must not be called\\n"); raise SystemExit(97)
def load():
    try:
        with open(os.environ["FAKE_GCLOUD_STATE"], encoding="utf-8") as stream: return json.load(stream)
    except OSError: return {"role": None, "project_bindings": [], "lifecycle": None}
def save(state):
    with open(os.environ["FAKE_GCLOUD_STATE"], "w", encoding="utf-8") as stream: json.dump(state, stream)
def flag(name):
    prefix = name + "="
    return next((item[len(prefix):] for item in args if item.startswith(prefix)), None)
def missing(): sys.stderr.write("ERROR: NOT_FOUND: missing\\n"); raise SystemExit(1)
if args[:2] == ["services", "enable"]: raise SystemExit(0)
if args[:3] == ["iam", "roles", "describe"]:
    if bad == "role-missing": missing()
    role = load()["role"]
    if role is None: missing()
    perms = list(role["permissions"]) + (["storage.objects.get"] if bad == "wrong-permission" else [])
    doc = {"name": "projects/p/roles/wiltedCloudPrepare", "includedPermissions": perms}
    if role.get("deleted") or bad == "role-deleted": doc["deleted"] = True
    print(json.dumps(doc)); raise SystemExit(0)
if args[:3] == ["iam", "roles", "create"]:
    state = load()
    if state["role"] is not None and not state["role"].get("deleted"): sys.stderr.write("ERROR: ALREADY_EXISTS\\n"); raise SystemExit(1)
    state["role"] = {"deleted": False, "permissions": [p for p in (flag("--permissions") or "").split(",") if p]}
    save(state); raise SystemExit(0)
if args[:3] == ["iam", "roles", "update"]:
    state = load()
    if state["role"] is None: missing()
    state["role"] = {"deleted": False, "permissions": [p for p in (flag("--permissions") or "").split(",") if p]}
    save(state); raise SystemExit(0)
if args[:3] == ["iam", "roles", "undelete"]:
    state = load()
    if state["role"] is None: missing()
    state["role"]["deleted"] = False; save(state); raise SystemExit(0)
if args[:3] == ["iam", "roles", "delete"]:
    state = load()
    if state["role"] is None: missing()
    state["role"] = None; save(state); raise SystemExit(0)
if args[:2] == ["projects", "get-iam-policy"]:
    bindings = [] if bad == "wrong-binding" else load()["project_bindings"]
    print(json.dumps({"bindings": bindings, "access_token": "SECRET_JSON_TOKEN=should-never-print"})); raise SystemExit(0)
if args[:2] == ["projects", "add-iam-policy-binding"]:
    state = load(); member, role, condition = flag("--member"), flag("--role"), flag("--condition")
    if not any(item.get("role") == role and member in item.get("members", []) for item in state["project_bindings"]):
        binding = {"role": role, "members": [member]}
        if condition not in (None, "None"): binding["condition"] = condition
        state["project_bindings"].append(binding)
    save(state); raise SystemExit(0)
if args[:2] == ["projects", "remove-iam-policy-binding"]:
    state = load(); member, role = flag("--member"), flag("--role"); kept = []
    for item in state["project_bindings"]:
        if item.get("role") == role and member in item.get("members", []):
            item["members"] = [m for m in item["members"] if m != member]
            if item["members"]: kept.append(item)
        else: kept.append(item)
    if kept == state["project_bindings"]: missing()
    state["project_bindings"] = kept; save(state); raise SystemExit(0)
if args[:3] in (["storage", "buckets", "create"], ["storage", "buckets", "update"]):
    path = flag("--lifecycle-file")
    if path:
        state = load()
        with open(path, encoding="utf-8") as stream: state["lifecycle"] = json.load(stream).get("rule")
        save(state)
    raise SystemExit(0)
if args[:3] == ["storage", "buckets", "describe"]:
    if bad == "not-json": print("not json"); raise SystemExit(0)
    if bad in ("wrong-rule", "old-rule"):
        rules = [{"action": {"type": "Delete"}, "condition": {"age": 1, **({} if bad == "old-rule" else {"matchesPrefix": ["in/"]})}}]
    elif load().get("lifecycle") is not None: rules = load()["lifecycle"]
    else:
        rules = [{"action": {"type": "Delete"}, "condition": {"age": 1, "matchesPrefix": ["in/", "out/", "req/", "probe/"]}},
                 {"action": {"type": "Delete"}, "condition": {"age": 14, "matchesPrefix": ["prep/"]}}]
    doc = {"name": "bucket", "soft_delete_policy": {"retentionDurationSeconds": os.environ.get("FAKE_GCLOUD_SOFT_DELETE", "0")},
           "lifecycle_config": {"rule": rules}, "access_token": os.environ.get("FAKE_GCLOUD_SECRET_JSON", "SECRET_JSON_TOKEN=should-never-print")}
    if bad == "no-soft-delete": doc.pop("soft_delete_policy")
    print(json.dumps(doc)); raise SystemExit(0)
if args[:3] == ["storage", "buckets", "get-iam-policy"]:
    member = "serviceAccount:" + ("someone@else" if bad == "wrong-bucket-binding" else os.environ["FAKE_GCLOUD_SA"])
    print(json.dumps({"bindings": [{"role": "roles/storage.objectUser", "members": [member]}],
                      "access_token": "SECRET_JSON_TOKEN=should-never-print"})); raise SystemExit(0)
if args[:3] == ["storage", "objects", "list"]:
    print(json.dumps([{"name": "in/a.raw"}, {"name": "out/a.json"}])); raise SystemExit(0)
if args[:4] == ["artifacts", "docker", "images", "describe"]:
    print(json.dumps({"image_summary": {"digest": os.environ["FAKE_GCLOUD_DIGEST"]}})); raise SystemExit(0)
if args[:3] == ["run", "jobs", "describe"]:
    containers = [{}] if bad == "no-job-image" else [{"image": os.environ["FAKE_GCLOUD_IMAGE"]}]
    print(json.dumps({"spec": {"template": {"spec": {"template": {"spec": {"containers": containers}}}}}})); raise SystemExit(0)
raise SystemExit(0)
'''

FAKE_DOCKER = '''#!/usr/bin/env python3
import json, os, sys

args = sys.argv[1:]
with open(os.environ["FAKE_DOCKER_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps(args) + "\\n")
if "--config" in args:
    config_dir = args[args.index("--config") + 1]
    config_file = os.path.join(config_dir, "config.json")
    try:
        with open(config_file, encoding="utf-8") as stream:
            config = json.load(stream)
    except OSError:
        config = None
    with open(os.environ["FAKE_DOCKER_CONFIG_LOG"], "a", encoding="utf-8") as log:
        log.write(json.dumps({"dir": config_dir, "config": config, "exists": os.path.exists(config_file)}) + "\\n")
sys.stderr.write(os.environ.get("FAKE_DOCKER_SECRET", "SECRET_DOCKER_TOKEN=should-never-print") + "\\n")
command = []
index = 0
while index < len(args):
    if args[index] in ("--host", "--config"):
        index += 2
    else:
        command = args[index:]
        break
bad = os.environ.get("FAKE_DOCKER_BAD", "")
if bad == "fail":
    sys.stderr.write("build failed\\n")
    raise SystemExit(1)
if bad == "auth":
    sys.stderr.write("UNAUTHORIZED: authentication required\\n")
    raise SystemExit(1)
if command and command[0] == "build":
    context = command[-1]
    files = []
    for root, directories, names in os.walk(context):
        directories.sort()
        for name in sorted(names):
            files.append(os.path.relpath(os.path.join(root, name), context))
    with open(os.environ["FAKE_DOCKER_CONTEXT_LOG"], "w", encoding="utf-8") as log:
        json.dump(sorted(files), log)
    raise SystemExit(0)
if command and command[0] == "push":
    if bad == "no-digest":
        print("push finished without a digest")
        raise SystemExit(0)
    if bad == "two-digests":
        print("a: digest: sha256:" + "b" * 64)
        print("b: digest: sha256:" + "c" * 64)
        raise SystemExit(0)
    print("tag: digest: " + os.environ["FAKE_DOCKER_DIGEST"] + " size: 1234")
    raise SystemExit(0)
if command[:2] == ["image", "rm"]:
    print("untagged")
    raise SystemExit(0)
raise SystemExit(0)
'''
