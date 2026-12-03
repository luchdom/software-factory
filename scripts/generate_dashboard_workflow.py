#!/usr/bin/env python3
"""Generate the standalone browser replay workflow from the host workflow."""

import argparse
import json

from symphony_project import SYMPHONY, load_workflow


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if the generated replay is stale")
    args = parser.parse_args()
    _, reporting = load_workflow(SYMPHONY / "workflows" / "WORKFLOW.md")
    agents = {
        role["id"]: {
            "name": role["label"], "group": role["group"], "color": role["color"],
            "definition": role["description"], "output": role["output"],
        }
        for role in reporting["roles"]
    }
    stages = [{"id": stage["id"], "name": stage["label"], "team": stage["team"]} for stage in reporting["stages"]]
    target = SYMPHONY / "dashboard-template" / "workflow.js"
    data = json.dumps({"agents": agents, "stages": stages}, ensure_ascii=False, indent=2)
    generated = "/* Generated from workflows/WORKFLOW.md by scripts/generate_dashboard_workflow.py. */\nwindow.FactoryWorkflow = " + data + ";\n"
    if args.check:
        if target.read_text(encoding="utf-8") != generated:
            parser.exit(1, "The standalone workflow needs to be regenerated.\n")
    else:
        target.write_text(generated, encoding="utf-8")


if __name__ == "__main__":
    main()
