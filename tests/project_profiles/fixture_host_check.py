"""Fixed host command used by the disposable Stockroom verification profile."""

import json
import os
from pathlib import Path
import socket
import subprocess
import sys


def main():
    fixture = Path(__file__).resolve().parent
    workspace = Path.cwd()
    original = fixture / "stockroom" / ".ai" / "worktrees"
    assert not workspace.is_relative_to(original)
    assert Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()) == workspace
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    assert (workspace / "check_stock.py").is_file()
    assert not any(os.environ.get(key) for key in (
        "LINEAR_API_KEY", "SYMPHONY_OPERATOR_READ_TOKEN", "SYMPHONY_OPERATOR_WRITE_TOKEN", "SSH_AUTH_SOCK"
    ))
    step = sys.argv[1]
    with (fixture / "host-invocations.jsonl").open("a") as stream:
        stream.write(json.dumps({"step": step, "workspace": str(workspace), "head": head}) + "\n")
    if step == "prepare":
        if not (fixture / "host-prerequisite-ready").is_file():
            print("The fixture toolchain is unavailable.")
            return 1
        return 0
    assert step == "check"
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
    return subprocess.run([sys.executable, "-B", "check_stock.py"], cwd=workspace, check=False).returncode


if __name__ == "__main__":
    sys.exit(main())
