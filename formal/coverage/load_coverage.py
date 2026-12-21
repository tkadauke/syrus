import glob
import json
import os


def load_coverage(path):
    if os.path.isfile(path):
        with open(path) as stream:
            return json.load(stream)

    with open(os.path.join(path, "index.json")) as stream:
        data = json.load(stream)
    for section in ("areas", "needs_you"):
        with open(os.path.join(path, section + ".json")) as stream:
            data[section] = json.load(stream)
    data["items"] = []
    for item_path in sorted(glob.glob(os.path.join(path, "items", "*.json"))):
        with open(item_path) as stream:
            data["items"].append(json.load(stream))
    return data


def load_plugin_coverage(path):
    with open(os.path.join(path, "coverage.json")) as stream:
        data = json.load(stream)
    split_items = []
    for item_path in sorted(glob.glob(os.path.join(path, "coverage", "items", "*.json"))):
        with open(item_path) as stream:
            split_items.append(json.load(stream))
    data["items"] = data.get("items", []) + split_items
    return data
