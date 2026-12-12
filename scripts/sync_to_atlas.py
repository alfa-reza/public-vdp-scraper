#!/usr/bin/env python3
"""Syncs staged platform JSON outputs to alfa-reza/vdp-atlas via lilac-pony.

Features:
- Sanity guard: refuses to overwrite a platform file if the new scrape is
  empty or drops by >50% compared to the existing dataset.
- Anti-churn: compares `programs` arrays ignoring `synced_at` so files with
  identical data are not touched.
- Safe auth: uses GIT_ASKPASS with GITHUB_TOKEN (never embeds tokens in URLs).
- Auto-merge: opens a non-draft PR on sync/platforms and enables GitHub
  auto-merge so changes land cleanly before the 00:00 UTC mirror job.
"""
import json
import os
import pathlib
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request

from datetime import datetime, timezone

ATLAS_REPO = os.environ.get("ATLAS_REPO", "alfa-reza/vdp-atlas")
SYNC_BRANCH = os.environ.get("SYNC_BRANCH", "main").strip() or "main"
BOT_NAME = "lilac-pony"
BOT_EMAIL = "235009506+lilac-pony@users.noreply.github.com"


def build_commit_message(sync_date: str | None = None) -> str:
    date_str = sync_date or datetime.now(timezone.utc).strftime("%Y-%m-%d")
    return f"chore(platforms): sync automated platform listings ({date_str})"


def gh_api(method: str, path: str, token: str, payload: dict | None = None) -> dict:
    url = f"https://api.github.com{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(
        url,
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read().decode("utf-8")
        return json.loads(raw) if raw else {}


def enable_auto_merge(pr_node_id: str, token: str) -> None:
    query = """
    mutation($prId: ID!) {
      enablePullRequestAutoMerge(input: {pullRequestId: $prId, mergeMethod: SQUASH}) {
        pullRequest { number }
      }
    }
    """
    try:
        gh_api("POST", "/graphql", token, {"query": query, "variables": {"prId": pr_node_id}})
    except urllib.error.HTTPError as e:
        print(f"Note: could not enable auto-merge ({e.code}); PR remains open for manual merge.")


def merge_preserved_records(new_doc: dict, old_progs: list, meta: dict) -> list:
    new_progs = list(new_doc.get("programs", []))
    new_by_id = {p.get("id"): p for p in new_progs if isinstance(p, dict) and p.get("id")}
    failed_ids = set(meta.get("failed_ids") or [])
    enrichment_skipped = bool(meta.get("enrichment_skipped"))
    platform = new_doc.get("platform")

    preserved = 0
    for old_p in old_progs:
        if not isinstance(old_p, dict):
            continue
        pid = old_p.get("id")
        if not pid or pid in new_by_id:
            continue
        if pid in failed_ids:
            new_progs.append(old_p)
            new_by_id[pid] = old_p
            preserved += 1
        elif (
            platform == "bugbountych"
            and enrichment_skipped
            and old_p.get("offers_bounties") is True
        ):
            new_progs.append(old_p)
            new_by_id[pid] = old_p
            preserved += 1

    if preserved:
        new_progs.sort(key=lambda p: p.get("id", ""))
        print(f"{platform}: preserved {preserved} prior record(s) from partial scrape.")
    return new_progs


def sync_staged_files(staged_dir: pathlib.Path, dest_dir: pathlib.Path) -> tuple[list[str], list[str], list[str]]:
    updated = []
    unchanged = []
    skipped_guard = []

    for src in sorted(staged_dir.glob("*.json")):
        if src.name.endswith(".meta.json"):
            continue
        new_doc = json.loads(src.read_text(encoding="utf-8"))
        meta_path = src.with_suffix(".meta.json")
        meta = json.loads(meta_path.read_text(encoding="utf-8")) if meta_path.is_file() else {}
        new_progs = new_doc.get("programs", [])
        dst = dest_dir / src.name

        if dst.is_file():
            old_doc = json.loads(dst.read_text(encoding="utf-8"))
            old_progs = old_doc.get("programs", []) if isinstance(old_doc, dict) else old_doc
            if meta.get("failed_ids") or meta.get("enrichment_skipped"):
                new_progs = merge_preserved_records(new_doc, old_progs, meta)
                new_doc["programs"] = new_progs

            if old_progs and (not new_progs or len(new_progs) < len(old_progs) * 0.5):
                skipped_guard.append(f"{src.stem} ({len(old_progs)} -> {len(new_progs)})")
                continue
            if new_progs == old_progs:
                unchanged.append(src.stem)
                continue
        elif not new_progs:
            skipped_guard.append(f"{src.stem} (empty)")
            continue

        dst.write_text(json.dumps(new_doc, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        updated.append(f"{src.stem}: {len(new_progs)}")

    # Retire legacy monolithic hackerone.json once hackerone-hosted.json is in place.
    legacy_h1 = dest_dir / "hackerone.json"
    if legacy_h1.is_file() and (dest_dir / "hackerone-hosted.json").is_file():
        legacy_h1.unlink()
        updated.append("hackerone: removed legacy file (migrated to hackerone-hosted)")

    return updated, unchanged, skipped_guard


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: sync_to_atlas.py <staged_json_dir>", file=sys.stderr)
        return 2

    staged_dir = pathlib.Path(sys.argv[1])
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    if not token:
        print("ERROR: GITHUB_TOKEN is required to sync to vdp-atlas.", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = pathlib.Path(tmp)
        askpass = tmp_path / "git-askpass.sh"
        askpass.write_text("#!/bin/sh\necho \"$GITHUB_TOKEN\"\n", encoding="utf-8")
        askpass.chmod(askpass.stat().st_mode | stat.S_IXUSR)

        env = os.environ.copy()
        env["GIT_ASKPASS"] = str(askpass)
        env["GIT_TERMINAL_PROMPT"] = "0"

        repo_dir = tmp_path / "vdp-atlas"
        subprocess.run(
            ["git", "clone", "--depth=1", f"https://x-access-token@github.com/{ATLAS_REPO}.git", str(repo_dir)],
            check=True,
            env=env,
        )

        dest_dir = repo_dir / "data" / "platforms"
        dest_dir.mkdir(parents=True, exist_ok=True)

        updated, unchanged, skipped_guard = sync_staged_files(staged_dir, dest_dir)

        if skipped_guard:
            print("Sanity guard preserved existing data for:", ", ".join(skipped_guard))

        if not updated and not unchanged and skipped_guard:
            print("ERROR: all staged platform updates were rejected by sanity guard.", file=sys.stderr)
            return 1

        if not updated:
            print("No platform dataset changes detected; skipping sync.")
            return 0

        subprocess.run(["python3", "scripts/validate_platforms.py", "data"], cwd=repo_dir, check=True)

        subprocess.run(["git", "config", "user.name", BOT_NAME], cwd=repo_dir, check=True)
        subprocess.run(["git", "config", "user.email", BOT_EMAIL], cwd=repo_dir, check=True)
        if SYNC_BRANCH != "main":
            subprocess.run(["git", "checkout", "-B", SYNC_BRANCH], cwd=repo_dir, check=True)
        subprocess.run(["git", "add", "-A", "data/platforms/"], cwd=repo_dir, check=True)

        diff = subprocess.run(["git", "diff", "--cached", "--quiet"], cwd=repo_dir)
        if diff.returncode == 0:
            print("Nothing staged after git add; skipping sync.")
            return 0

        commit_msg = build_commit_message()
        subprocess.run(
            ["git", "commit", "-m", commit_msg],
            cwd=repo_dir,
            check=True,
        )

        if SYNC_BRANCH == "main":
            subprocess.run(
                ["git", "pull", "--rebase", "origin", "main"],
                cwd=repo_dir,
                check=True,
                env=env,
            )
            subprocess.run(
                ["git", "push", "origin", "main"],
                cwd=repo_dir,
                check=True,
                env=env,
            )
            print(f"Pushed updated platform datasets directly to {ATLAS_REPO}@main.")
            return 0

        subprocess.run(
            ["git", "push", "--force", "origin", SYNC_BRANCH],
            cwd=repo_dir,
            check=True,
            env=env,
        )

        body = (
            "Automated daily sync from `vdp-atlas-scraper`.\n\n"
            "Updated platforms:\n" + "\n".join(f"- {u}" for u in updated)
        )
        if skipped_guard:
            body += "\n\nPreserved existing data (sanity guard):\n" + "\n".join(f"- {s}" for s in skipped_guard)

        owner = ATLAS_REPO.split("/")[0]
        existing = gh_api("GET", f"/repos/{ATLAS_REPO}/pulls?head={owner}:{SYNC_BRANCH}&state=open", token)
        if existing:
            pr = existing[0]
            gh_api("PATCH", f"/repos/{ATLAS_REPO}/pulls/{pr['number']}", token, {"body": body})
            print(f"Updated PR #{pr['number']}: {pr['html_url']}")
        else:
            pr = gh_api(
                "POST",
                f"/repos/{ATLAS_REPO}/pulls",
                token,
                {
                    "title": "chore(platforms): automated daily platform sync",
                    "head": SYNC_BRANCH,
                    "base": "main",
                    "body": body,
                    "draft": False,
                },
            )
            print(f"Opened PR #{pr['number']}: {pr['html_url']}")
        enable_auto_merge(pr["node_id"], token)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
