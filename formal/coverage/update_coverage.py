"""Small, explicit edits to the split formal coverage inventory.

usage: update_coverage.py <coverage-dir> <edits.json>
edits.json: {"items": {"<id>": {field: value, ...}}, "needs_you": [ {...} ]  (appended, by id)}
"""
import json, os, sys
path, edits_path = sys.argv[1], sys.argv[2]
e = json.load(open(edits_path))
for item_id, fields in e.get("items", {}).items():
    item_path = os.path.join(path, "items", item_id + ".json")
    if not os.path.isfile(item_path):
        sys.exit("unknown item " + item_id)
    item = json.load(open(item_path))
    item.update(fields)
    json.dump(item, open(item_path, "w"), indent=2, ensure_ascii=False)
    open(item_path, "a").write("\n")
needs_path = os.path.join(path, "needs_you.json")
ny = json.load(open(needs_path))
known = {q["id"] for q in ny}
for q in e.get("needs_you", []):
    if q["id"] in known:
        for existing in ny:
            if existing["id"] == q["id"]:
                existing.update(q)
    else:
        ny.append(q)
json.dump(ny, open(needs_path, "w"), indent=2, ensure_ascii=False)
open(needs_path, "a").write("\n")
print("ok", len(ny), "needs_you")
