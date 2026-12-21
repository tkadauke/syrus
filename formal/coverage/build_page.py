import glob, json, os, sys, html
from load_coverage import load_coverage, load_plugin_coverage

standalone = "--standalone" in sys.argv
args = [a for a in sys.argv[1:] if a != "--standalone"]
src = args[0]
out = args[1]
d = load_coverage(src)

# Each plugin keeps its own coverage inventory under plugins/<name>/formal/.
# Split registries take precedence over the consolidated files that remain in
# packages not yet touched by the per-item layout. Legacy packages may also
# keep new independent items under coverage/items/. A deleted plugin is absent.
repo = os.path.dirname(os.path.dirname(os.path.abspath(src))) if os.path.isdir(src) else os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(src))))
split_plugins = sorted(glob.glob(os.path.join(repo, "plugins", "*", "formal", "coverage", "index.json")))
split_roots = [os.path.dirname(path) for path in split_plugins]
split_names = {path.split(os.sep)[-3] for path in split_roots}
legacy_plugins = [
    path for path in sorted(glob.glob(os.path.join(repo, "plugins", "*", "formal", "coverage.json")))
    if path.split(os.sep)[-3] not in split_names
]
for plugin_src in split_roots + legacy_plugins:
    plugin = load_coverage(plugin_src)
    name = plugin_src.split(os.sep)[-3]
    for area in plugin.get("areas", []):
        area.setdefault("plugin", name)
    for item in plugin.get("items", []):
        item.setdefault("plugin", name)
    d["areas"] += plugin.get("areas", [])
    d["items"] += plugin.get("items", [])
    d["needs_you"] = d.get("needs_you", []) + plugin.get("needs_you", [])

P1 = """review-evidence-matches-head run-before-review-barrier epic-linear-children implemented-or-approved-without-pr
stale-workflow-fails-job merge-train-merged-implies-evidence locked-landing-recheck lock-acquisition-nil-owner
superseded-active-runtime-work one-active-run-per-step serial-barrier-ready-set epic-wide-workflow-conflict
dependencies-respected landing-queue-order single-live-executor""".split()
P2 = """classifier-executor-agreement reconciler-respects-domain queued-step-without-run queued-workflow-without-first-run
active-step-with-terminal-runs job-state-matches-latest-workflow terminal-workflow-active-descendants
running-workflow-with-failed-step running-workflow-nothing-left two-definitions-of-active-step
review-loop-needs-work-no-repair queued-run-without-claim merge-train-failed-member-landed stranded-landing-job
landing-work-job-state in-place-retry-reconciled-away""".split()

rank = {}
for i, x in enumerate(P1): rank[x] = ("p1", i)
for i, x in enumerate(P2): rank[x] = ("p2", i)

for it in d["items"]:
    if it["status"] == "done":
        it["tier"] = "done"
    elif it["status"] == "by-design":
        it["tier"] = "design"
    elif it["id"] in rank:
        it["tier"] = rank[it["id"]][0]
    elif it.get("class") == "a":
        it["tier"] = "p3"
    elif it.get("class") == "b":
        it["tier"] = "p4"
    else:
        it["tier"] = "p5"
    it["order"] = rank.get(it["id"], ("", 999))[1]

missing = [x for x in P1 + P2 if x not in {i["id"] for i in d["items"]}]
if missing:
    print("UNKNOWN IDS", missing); sys.exit(1)

data = json.dumps({"areas": d["areas"], "items": d["items"], "commit": d.get("generated_from_commit"), "needs_you": d.get("needs_you", [])}).replace("</", "<\\/")
tpl = open(args[2]).read()
page = tpl.replace("__DATA__", data)
if standalone:
    page = ('<!doctype html>\n<html lang="en">\n<meta charset="utf-8">\n'
            '<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">\n') + page
open(out, "w").write(page)
counts = {}
for it in d["items"]:
    counts[it["tier"]] = counts.get(it["tier"], 0) + 1
print(counts)
