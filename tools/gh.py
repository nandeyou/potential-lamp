#!/usr/bin/env python3
"""NovelReader 的 GitHub 小工具（只用标准库 + curl，不依赖 gh CLI）。

本机网络环境：api.github.com 可达，github.com 主站不可达，因此不走 git push，
而是用 Git Data API 把本地 HEAD 快照推成一次提交（整棵树一次提交，不产生多余历史）。

令牌读取顺序：环境变量 GH_TOKEN / GITHUB_TOKEN → 文件 ~/.novelreader/github_token。
仓库配置：~/.novelreader/config.json  {"owner": ..., "repo": ..., "private": false}

用法：
  python tools/gh.py whoami
  python tools/gh.py ensure-repo [--name NovelReader] [--private]
  python tools/gh.py push [-m "commit message"]      # 推送当前 HEAD
  python tools/gh.py runs [--limit 5]
  python tools/gh.py wait [--sha SHA] [--timeout 1800]
  python tools/gh.py logs [--run-id ID]              # 失败 job 的关键日志行
  python tools/gh.py artifacts [--run-id ID] --out DIR
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

API = "https://api.github.com"
ROOT = Path(__file__).resolve().parent.parent
STATE_DIR = Path.home() / ".novelreader"
CONFIG_PATH = STATE_DIR / "config.json"
TOKEN_PATH = STATE_DIR / "github_token"
LOGS_DIR = ROOT / ".workbuddy" / "ci-logs"


def token() -> str:
    for key in ("GH_TOKEN", "GITHUB_TOKEN"):
        value = os.environ.get(key, "").strip()
        if value:
            return value
    if TOKEN_PATH.exists():
        value = TOKEN_PATH.read_text(encoding="utf-8").strip()
        if value:
            return value
    sys.exit("缺少 GitHub 令牌：设置 GH_TOKEN，或写入 %s" % TOKEN_PATH)


def load_config() -> dict:
    if not CONFIG_PATH.exists():
        sys.exit("尚未配置仓库：先运行 python tools/gh.py ensure-repo")
    return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))


def save_config(cfg: dict) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    CONFIG_PATH.write_text(json.dumps(cfg, ensure_ascii=False, indent=2), encoding="utf-8")


def api(method: str, path: str, body=None, ok=(200, 201), allow_404=False, allow_409=False):
    """返回 (status, parsed_json_or_None)。"""
    url = path if path.startswith("http") else API + path
    data = None
    headers = {
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "novelreader-ci",
        "Authorization": "Bearer " + token(),
    }
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            status = resp.status
            raw = resp.read()
    except urllib.error.HTTPError as err:
        status = err.code
        raw = err.read()
    if allow_404 and status == 404:
        return status, None
    if allow_409 and status == 409:
        return status, None
    if status not in ok:
        text = raw.decode("utf-8", "replace")
        sys.exit("GitHub API %s %s -> %s\n%s" % (method, path, status, text[:2000]))
    if not raw:
        return status, None
    try:
        return status, json.loads(raw.decode("utf-8"))
    except json.JSONDecodeError:
        return status, raw.decode("utf-8", "replace")


def git(*args: str) -> str:
    out = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, check=True)
    return out.stdout.decode("utf-8")


# ---------------------------------------------------------------- commands

def cmd_whoami(_args) -> None:
    _, me = api("GET", "/user")
    print("login:", me["login"], "id:", me["id"])
    if CONFIG_PATH.exists():
        print("repo config:", load_config())


def cmd_ensure_repo(args) -> None:
    _, me = api("GET", "/user")
    owner = me["login"]
    name = args.name
    cfg = {"owner": owner, "repo": name, "private": bool(args.private)}
    status, repo = api("GET", "/repos/%s/%s" % (owner, name), allow_404=True)
    if status == 404:
        _, repo = api(
            "POST",
            "/user/repos",
            {
                "name": name,
                "private": bool(args.private),
                "description": "NovelReader — 个人自用 iOS 小说阅读器（SwiftUI + GRDB）",
                "has_issues": True,
                "auto_init": False,
            },
        )
        print("created repo:", repo["full_name"], "private:", repo["private"])
    else:
        cfg["private"] = bool(repo["private"])
        print("repo exists:", repo["full_name"], "private:", repo["private"])
    save_config(cfg)
    print("default_branch:", repo.get("default_branch"))


def build_tree_entries() -> list:
    cfg = load_config()
    base = "/repos/%s/%s" % (cfg["owner"], cfg["repo"])
    raw = subprocess.run(
        ["git", "-C", str(ROOT), "ls-tree", "-r", "-z", "HEAD"], capture_output=True, check=True
    ).stdout
    entries = []
    for record in raw.split(b"\0"):
        if not record:
            continue
        meta, path = record.split(b"\t", 1)
        mode, kind, _sha = meta.decode("ascii").split(" ")
        if kind != "blob":
            continue
        rel = path.decode("utf-8")
        file_path = ROOT / rel
        content = file_path.read_bytes()
        entry = {"path": rel, "mode": mode, "type": "blob"}
        try:
            text = content.decode("utf-8")
            if "\x00" not in text:
                entry["content"] = text
            else:
                raise UnicodeDecodeError("utf-8", content, 0, 1, "nul")
        except UnicodeDecodeError:
            _, blob = api("POST", base + "/git/blobs", {"content": base64.b64encode(content).decode("ascii"), "encoding": "base64"})
            entry["sha"] = blob["sha"]
        entries.append(entry)
    return entries


def bootstrap_empty_repo(owner: str, name: str, branch: str) -> None:
    """空仓库（0 个提交）不接受直接建 tree：先用 Contents API 写入 .gitignore 造出首个提交。"""
    content = (ROOT / ".gitignore").read_bytes()
    _, res = api(
        "PUT",
        "/repos/%s/%s/contents/.gitignore" % (owner, name),
        {"message": "chore: bootstrap repository", "content": base64.b64encode(content).decode("ascii"), "branch": branch},
    )
    print("bootstrapped empty repo:", res["commit"]["sha"][:10])


def cmd_push(args) -> None:
    cfg = load_config()
    owner, name = cfg["owner"], cfg["repo"]
    branch = args.branch
    message = args.message or git("log", "-1", "--pretty=%B").strip()
    head = git("rev-parse", "HEAD").strip()

    status, ref = api("GET", "/repos/%s/%s/git/ref/heads/%s" % (owner, name, branch), allow_404=True, allow_409=True)
    parent_sha = None
    if status == 200 and ref and ref.get("object", {}).get("sha"):
        parent_sha = ref["object"]["sha"]
        if parent_sha == head:
            print("远端已是本地 HEAD:", head)
    else:
        _, repo = api("GET", "/repos/%s/%s" % (owner, name))
        if repo.get("size") == 0:
            bootstrap_empty_repo(owner, name, branch)
            _, ref = api("GET", "/repos/%s/%s/git/ref/heads/%s" % (owner, name, branch))
            parent_sha = ref["object"]["sha"]
        else:
            print("remote default_branch:", repo.get("default_branch"), "size:", repo.get("size"))

    entries = build_tree_entries()
    _, tree = api("POST", "/repos/%s/%s/git/trees" % (owner, name), {"tree": entries})
    commit_body = {"message": message, "tree": tree["sha"], "parents": [parent_sha] if parent_sha else []}
    _, commit = api("POST", "/repos/%s/%s/git/commits" % (owner, name), commit_body)
    if parent_sha:
        api("PATCH", "/repos/%s/%s/git/refs/heads/%s" % (owner, name, branch), {"sha": commit["sha"], "force": False})
    else:
        api("POST", "/repos/%s/%s/git/refs" % (owner, name), {"ref": "refs/heads/" + branch, "sha": commit["sha"]})
    print("pushed local HEAD %s -> remote %s (%d files)" % (head[:10], commit["sha"][:10], len(entries)))
    print("commit:", "https://github.com/%s/%s/commit/%s" % (owner, name, commit["sha"]))
    print("actions:", "https://github.com/%s/%s/actions" % (owner, name))


def remote_head_sha(cfg) -> str | None:
    status, ref = api("GET", "/repos/%s/%s/commits/HEAD" % (cfg["owner"], cfg["repo"]), allow_404=True)
    return ref["sha"] if status == 200 and ref else None


def find_run(cfg, sha: str | None, run_id: int | None) -> dict:
    if run_id:
        _, run = api("GET", "/repos/%s/%s/actions/runs/%d" % (cfg["owner"], cfg["repo"], run_id))
        return run
    if not sha:
        sha = remote_head_sha(cfg)
    _, data = api("GET", "/repos/%s/%s/actions/runs?per_page=20&head_sha=%s" % (cfg["owner"], cfg["repo"], sha))
    runs = data.get("workflow_runs", [])
    if not runs:
        sys.exit("没有找到 %s 对应的 workflow run（可能尚未触发）" % sha[:10])
    runs.sort(key=lambda r: r["created_at"], reverse=True)
    return runs[0]


def cmd_runs(args) -> None:
    cfg = load_config()
    _, data = api("GET", "/repos/%s/%s/actions/runs?per_page=%d" % (cfg["owner"], cfg["repo"], args.limit))
    for run in data.get("workflow_runs", []):
        print(
            "#%s %-10s %-12s %s  %s"
            % (run["run_number"], run["status"], run["conclusion"] or "-", run["head_sha"][:8], run["html_url"])
        )


def job_summary(cfg, run_id: int) -> list:
    _, data = api("GET", "/repos/%s/%s/actions/runs/%d/jobs?per_page=50" % (cfg["owner"], cfg["repo"], run_id))
    jobs = data.get("jobs", [])
    for job in jobs:
        print("  job %-40s %s" % (job["name"], job["conclusion"] or job["status"]))
        for step in job.get("steps", []):
            mark = "OK " if step["conclusion"] == "success" else ("-- " if step["conclusion"] is None else "FAIL")
            print("    [%s] %s (%s)" % (mark, step["name"], step["conclusion"]))
    return jobs


def cmd_wait(args) -> None:
    cfg = load_config()
    sha = args.sha
    if not sha:
        sha = git("rev-parse", "HEAD").strip()
    run = None
    deadline = time.time() + args.timeout
    while time.time() < deadline:
        try:
            run = find_run(cfg, sha, args.run_id)
        except SystemExit:
            time.sleep(10)
            continue
        if run["status"] == "completed":
            break
        time.sleep(15)
    if not run or run["status"] != "completed":
        sys.exit("等待超时：run 尚未完成")
    print("run #%s %s  %s" % (run["run_number"], run["conclusion"], run["html_url"]))
    job_summary(cfg, run["id"])
    if run["conclusion"] != "success":
        sys.exit(2)


def http_download(url: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    cmd = ["curl", "-sS", "-L", "--max-time", "180", "-H", "Authorization: Bearer " + token(),
           "-H", "Accept: application/vnd.github+json", "-o", str(dest), url]
    subprocess.run(cmd, check=True)


def cmd_logs(args) -> None:
    cfg = load_config()
    run = find_run(cfg, None, args.run_id)
    print("run #%s %s %s" % (run["run_number"], run["conclusion"], run["html_url"]))
    jobs = job_summary(cfg, run["id"])
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    for job in jobs:
        if job["conclusion"] == "success":
            continue
        dest = LOGS_DIR / ("job-%s-%s.log" % (run["run_number"], job["id"]))
        http_download(API + "/repos/%s/%s/actions/jobs/%s/logs" % (cfg["owner"], cfg["repo"], job["id"]), dest)
        text = dest.read_text(encoding="utf-8", errors="replace")
        print("saved", dest, "lines", text.count("\n"))
        lines = text.splitlines()
        keys = ("error:", "warning:", "failed", "XCTAssert", "Executed ", "Test Case", "error ", "fatal")
        hits = [i for i, l in enumerate(lines) if any(k in l for k in keys)]
        keep = set()
        for i in hits:
            for j in range(max(0, i - 2), min(len(lines), i + 3)):
                keep.add(j)
        shown = sorted(keep)
        if not shown:
            shown = list(range(max(0, len(lines) - 40), len(lines)))
        for j in shown:
            print("%5d| %s" % (j + 1, lines[j][:400]))


def cmd_artifacts(args) -> None:
    cfg = load_config()
    run = find_run(cfg, None, args.run_id)
    _, data = api("GET", "/repos/%s/%s/actions/runs/%d/artifacts" % (cfg["owner"], cfg["repo"], run["id"]))
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    for art in data.get("artifacts", []):
        dest = out / (art["name"] + ".zip")
        http_download(API + "/repos/%s/%s/actions/artifacts/%s/zip" % (cfg["owner"], cfg["repo"], art["id"]), dest)
        print("artifact", art["name"], "->", dest, "(%d bytes)" % dest.stat().st_size)
        with zipfile.ZipFile(dest) as zf:
            zf.extractall(out)
            for name in zf.namelist():
                print("   ", name)


def main() -> None:
    parser = argparse.ArgumentParser(description="NovelReader GitHub helper")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("whoami")

    p = sub.add_parser("ensure-repo")
    p.add_argument("--name", default="NovelReader")
    p.add_argument("--private", action="store_true")
    p.set_defaults(func=cmd_ensure_repo)

    p = sub.add_parser("push")
    p.add_argument("-m", "--message", default=None)
    p.add_argument("--branch", default="main")
    p.set_defaults(func=cmd_push)

    p = sub.add_parser("runs")
    p.add_argument("--limit", type=int, default=5)
    p.set_defaults(func=cmd_runs)

    p = sub.add_parser("wait")
    p.add_argument("--sha", default=None)
    p.add_argument("--run-id", type=int, default=None)
    p.add_argument("--timeout", type=int, default=1800)
    p.set_defaults(func=cmd_wait)

    p = sub.add_parser("logs")
    p.add_argument("--run-id", type=int, default=None)
    p.set_defaults(func=cmd_logs)

    p = sub.add_parser("artifacts")
    p.add_argument("--run-id", type=int, default=None)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_artifacts)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
