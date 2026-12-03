#!/usr/bin/env python3
"""Shared rules for the issue-driven development process (docs/dev-process.md).

Pure functions take already-fetched GitHub data so fixtures can drive them; the
Client class is the only place that talks to GitHub, always through `gh api`.
Run with `python3 -I`. Comment bodies are data: they never reach a shell.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
import time

TRUSTED_BOTS = {"github-actions[bot]"}
WRITE_PERMISSIONS = {"admin", "maintain", "write"}
WRITE_ASSOCIATIONS = {"OWNER", "MEMBER", "COLLABORATOR"}
STATUS_CONTEXT = "design-gate"
STATUS_LABELS = (
    "status:triage", "status:design", "status:design-review", "status:approved",
    "status:implementing", "status:verify",
)
MARKER = "<!-- dev-process:post-merge pr={pr} sha={sha} -->"
REOPEN_MARKER = "<!-- dev-process:verify-gate closed-event={event} -->"

HEADERS = {
    "design": re.compile(r"^## 设计(?:\s*v\d+)?(?:\s*（[^）]*）|\s*\([^)]*\))?\s*$"),
    "review": re.compile(r"^## 设计审查(?:\s|·|$)"),
    "approval": re.compile(r"^## 批准\s*$"),
    "revoke": re.compile(r"^## 撤销批准\s*$"),
    "verify-registration": re.compile(r"^## 验证登记\s*$"),
    "verify": re.compile(r"^## 验证\s*$"),
    "coverage": re.compile(r"^## 验证覆盖\s*$"),
    "code-review": re.compile(r"^## 代码审查\s*$"),
    "post-merge": re.compile(r"^## 待验证\s*$"),
}
REF_WITH_DIGEST = re.compile(r"^(\d+)\s+sha256:([0-9a-f]{64})\s*$")
DISPATCH_WITH_MODEL = re.compile(r"^(\S+)\s+模型[:：]\s*(\S.*?)\s*$")
CONCLUSION = re.compile(r"^结论[:：]\s*(通过|改了再审|方向不对|不通过|失败)\s*$")
SHA = re.compile(r"^[0-9a-f]{40}$")
REFS_LINE = re.compile(r"^Refs #([0-9]+)\s*$")
CLOSING_KEYWORD = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\b\s*:?\s*(?:[\w.-]+/[\w.-]+)?#[0-9]+", re.I)
VERIFY_ITEM = re.compile(r"^[-*]\s*\[(通过|失败|未测)\]\s*(.*)$")
COVERS = re.compile(r"覆盖[:：]\s*#([0-9]+)")


class Denied(Exception):
    """A rule rejected the request; the message is safe to publish."""


class ApiError(Exception):
    """GitHub could not be read or written after retries."""


def is_pr(issue):
    """Issues API marks pull requests with a `pull_request` key."""
    return "pull_request" in issue


def digest(body):
    return hashlib.sha256((body or "").encode("utf-8")).hexdigest()


def lines_of(body):
    return [line.strip() for line in (body or "").replace("\r\n", "\n").split("\n")]


def kind_of(comment):
    for line in lines_of(comment.get("body")):
        if line:
            for kind, pattern in HEADERS.items():
                if pattern.match(line):
                    return kind
            return None
    return None


def fields(body):
    """First value of each `name: value` line; list markers are ignored."""
    found = {}
    for line in lines_of(body):
        line = re.sub(r"^[-*]\s+", "", line).replace("`", "")
        match = re.match(r"^([^:：\s][^:：]{0,15})[:：]\s*(.+)$", line)
        if match and match.group(1) not in found:
            found[match.group(1).strip()] = match.group(2).strip()
    return found


def review_target(body):
    """`审查对象: <id> sha256:<hex>` in the heading or the first non-empty line after it."""
    nonblank = [line for line in lines_of(body) if line][:2]
    for line in nonblank:
        match = re.search(r"审查对象[:：]\s*(\d+)\s+sha256:([0-9a-f]{64})", line)
        if match:
            return int(match.group(1)), match.group(2)
    return None


def conclusion(body):
    nonblank = [line for line in lines_of(body) if line]
    match = CONCLUSION.match(nonblank[-1]) if nonblank else None
    return match.group(1) if match else None


def order(comment):
    return (comment.get("created_at") or "", int(comment.get("id") or 0))


def author(comment):
    return (comment.get("user") or {}).get("login") or ""


def authorized(comment, permissions):
    """Write access; `permissions` maps login -> permission, None when unreadable."""
    login = author(comment)
    if login in TRUSTED_BOTS:
        return True
    permission = permissions.get(login)
    if permission is None:
        return comment.get("author_association") in WRITE_ASSOCIATIONS
    return permission in WRITE_PERMISSIONS


def trusted(comments, permissions, kind):
    return sorted((c for c in comments if kind_of(c) == kind and authorized(c, permissions)), key=order)


def ref_field(value, name):
    match = REF_WITH_DIGEST.match(value or "")
    if not match:
        raise Denied(f"{name} 应写成 `<评论 id> sha256:<64 位摘要>`")
    return int(match.group(1)), match.group(2)


def current_design(comments, permissions):
    designs = trusted(comments, permissions, "design")
    if not designs:
        raise Denied("没有授权账号发布的 `## 设计` 评论")
    return designs[-1]


def approval_status(comments, permissions):
    """Return the approval record when the latest approval binds the current design."""
    design = current_design(comments, permissions)
    approvals = trusted(comments, permissions, "approval")
    if not approvals:
        raise Denied(f"当前设计 {design['id']} 没有 `## 批准`")
    approval = approvals[-1]
    revokes = [c for c in trusted(comments, permissions, "revoke") if order(c) > order(approval)]
    if revokes:
        raise Denied(f"批准 {approval['id']} 之后有撤销批准 {revokes[-1]['id']}")
    values = fields(approval["body"])
    design_id, design_sha = ref_field(values.get("设计评论"), "设计评论")
    review_id, review_sha = ref_field(values.get("审查评论"), "审查评论")
    if design_id != design["id"]:
        raise Denied(f"批准 {approval['id']} 指向设计 {design_id}，当前设计是 {design['id']}")
    if design_sha != digest(design["body"]):
        raise Denied(f"设计 {design_id} 在批准后被编辑，摘要不一致")
    dispatch = DISPATCH_WITH_MODEL.match(values.get("审查派工") or "")
    if not dispatch or not values.get("范围"):
        raise Denied(f"批准 {approval['id']} 缺少 `审查派工: <id> 模型: <模型>` 或 `范围:`")
    by_id = {c["id"]: c for c in comments}
    review = by_id.get(review_id)
    if review is None or kind_of(review) != "review" or not authorized(review, permissions):
        raise Denied(f"审查评论 {review_id} 不存在、已删除或不是授权的 `## 设计审查`")
    if review_sha != digest(review["body"]):
        raise Denied(f"审查 {review_id} 在批准后被编辑，摘要不一致")
    if review_target(review["body"]) != (design["id"], design_sha):
        raise Denied(f"审查 {review_id} 的审查对象不是当前设计 {design['id']} 及其摘要")
    if conclusion(review["body"]) != "通过":
        raise Denied(f"审查 {review_id} 的结论不是「通过」")
    if not order(design) < order(review) < order(approval):
        raise Denied("时间顺序必须是 设计 → 审查 → 批准")
    return {
        "issue_design_comment": design["id"], "design_sha256": design_sha,
        "review_comment": review_id, "review_sha256": review_sha,
        "approval_comment": approval["id"], "review_dispatch": dispatch.group(1),
        "review_model": dispatch.group(2), "scope": values["范围"],
    }


def parse_refs(body):
    """Return (refs, problems) from a PR body. Closing keywords are refused."""
    refs, problems = [], []
    text = (body or "").replace("\r\n", "\n")
    if CLOSING_KEYWORD.search(text):
        problems.append("PR 正文含关闭关键字（Closes/Fixes/Resolves），请改为每行一个 `Refs #N`")
    for line in text.split("\n"):
        match = REFS_LINE.match(line.strip())
        if match and int(match.group(1)) not in refs:
            refs.append(int(match.group(1)))
    if not refs:
        problems.append("PR 正文没有 `Refs #N` 行")
    return refs, problems


def pr_problems(pr, open_prs, issues):
    """Gate rules for one PR. `issues` maps number -> (issue, comments, permissions) or None."""
    problems = []
    refs, ref_problems = parse_refs(pr.get("body"))
    problems += ref_problems
    head = pr["head"]["sha"]
    twins = sorted(p["number"] for p in open_prs if p["head"]["sha"] == head and p["number"] != pr["number"])
    if twins:
        problems.append("同一提交被多个开放 PR 共用（" + "、".join(f"#{n}" for n in twins) + "），不支持")
    for number in refs:
        entry = issues.get(number)
        if entry is None:
            problems.append(f"#{number} 不是本仓库的 issue")
            continue
        issue, comments, permissions = entry
        if is_pr(issue):
            problems.append(f"#{number} 是 PR，不是 issue")
        elif issue.get("state") != "open":
            problems.append(f"#{number} 已关闭")
        else:
            try:
                approval_status(comments, permissions)
            except Denied as error:
                problems.append(f"#{number}: {error}")
    return refs, problems


def code_review_status(pr_comments, permissions, head):
    reviews = [c for c in trusted(pr_comments, permissions, "code-review")
               if (fields(c["body"]).get("Head SHA") or "").lower() == head]
    if not reviews:
        raise Denied(f"没有绑定当前 head {head[:12]} 的 `## 代码审查`")
    if conclusion(reviews[-1]["body"]) != "通过":
        raise Denied(f"当前 head 最新的代码审查 {reviews[-1]['id']} 结论不是「通过」")
    return reviews[-1]["id"]


def ci_problems(check_runs, combined_status):
    problems = []
    if not check_runs:
        problems.append("head 上没有 CI 检查运行")
    for run in check_runs:
        if run.get("status") != "completed":
            problems.append(f"CI {run.get('name')} 尚未完成")
        elif run.get("conclusion") not in {"success", "neutral", "skipped"}:
            problems.append(f"CI {run.get('name')} 结论 {run.get('conclusion')}")
    for status in (combined_status or {}).get("statuses", []):
        if status.get("context") != STATUS_CONTEXT and status.get("state") != "success":
            problems.append(f"状态 {status.get('context')} 为 {status.get('state')}")
    return problems


def merge_round(comments, permissions):
    """Latest post-merge marker: (comment, pr, merge_sha) or None."""
    markers = trusted(comments, permissions, "post-merge")
    for marker in reversed(markers):
        values = fields(marker["body"])
        sha = (values.get("合并 SHA") or "").lower()
        pr = re.match(r"^#(\d+)$", values.get("PR") or "")
        if SHA.match(sha) and pr:
            return marker, int(pr.group(1)), sha
    return None


def last_reopen(events):
    reopens = [e.get("created_at") or "" for e in events if e.get("event") == "reopened"]
    return max(reopens) if reopens else ""


def verification_status(comments, permissions, events):
    """Return the passing verification of the current round, or raise Denied."""
    design = current_design(comments, permissions)
    current = merge_round(comments, permissions)
    if current is None:
        raise Denied("没有合并后的 `## 待验证` 记录，本轮还没有可验证的合并")
    marker, pr, merge_sha = current
    since = max(marker.get("created_at") or "", last_reopen(events))
    by_id = {c["id"]: c for c in comments}
    reasons = []
    for registration in reversed(trusted(comments, permissions, "verify-registration")):
        values = fields(registration["body"])
        try:
            dispatch = DISPATCH_WITH_MODEL.match(values.get("验证派工") or "")
            implementer = values.get("实现模型")
            if not dispatch or not implementer:
                raise Denied(f"验证登记 {registration['id']} 缺少验证派工、模型或实现模型")
            if dispatch.group(2) == implementer:
                raise Denied(f"验证登记 {registration['id']} 的验证者与实现者是同一模型")
            if (values.get("合并 SHA") or "").lower() != merge_sha:
                raise Denied(f"验证登记 {registration['id']} 的合并 SHA 不是本轮 {merge_sha[:12]}")
            if "验证评论" not in values:
                raise Denied(f"验证登记 {registration['id']} 还没有补登验证评论")
            verify_id, verify_sha = ref_field(values["验证评论"], "验证评论")
            verify = by_id.get(verify_id)
            if verify is None or kind_of(verify) != "verify" or not authorized(verify, permissions):
                raise Denied(f"验证评论 {verify_id} 不存在或不是授权的 `## 验证`")
            if digest(verify["body"]) != verify_sha:
                raise Denied(f"验证评论 {verify_id} 在登记后被编辑")
            result = verify_problems(verify, design, merge_sha, since)
            if result:
                raise Denied(f"验证评论 {verify_id}: {result}")
            if order(registration) < order(verify):
                raise Denied(f"验证登记 {registration['id']} 早于验证评论 {verify_id}")
            return {"verify_comment": verify_id, "registration": registration["id"], "pr": pr,
                    "merge_sha": merge_sha, "covers": covered_issues(verify["body"])}
        except Denied as error:
            reasons.append(str(error))
    raise Denied(reasons[0] if reasons else "没有 `## 验证登记`")


def verify_problems(verify, design, merge_sha, since):
    values = fields(verify["body"])
    if (values.get("合并 SHA") or "").lower() != merge_sha:
        return "合并 SHA 不是本轮合并"
    if values.get("设计") != str(design["id"]):
        return f"设计不是当前设计 {design['id']}"
    if (verify.get("created_at") or "") <= since:
        return "早于本轮合并或最近一次重开"
    items = [VERIFY_ITEM.match(line) for line in lines_of(verify["body"])]
    items = [m for m in items if m]
    if not items:
        return "没有 `- [通过] 条目` 形式的逐项结果"
    if any(m.group(1) == "失败" for m in items):
        return "有失败条目"
    if conclusion(verify["body"]) != "通过":
        return "结论不是「通过」"
    return None


def covered_issues(body):
    found = set()
    for line in lines_of(body):
        match = VERIFY_ITEM.match(line)
        if match and match.group(1) == "通过":
            found.update(int(n) for n in COVERS.findall(match.group(2)))
    return found


def coverage_status(number, comments, permissions, events, parent_data):
    """Child closure via a parent's verification. parent_data(n) -> (comments, permissions, events, children)."""
    reopened = last_reopen(events)
    reasons = []
    for cover in reversed(trusted(comments, permissions, "coverage")):
        values = fields(cover["body"])
        try:
            if (cover.get("created_at") or "") <= reopened:
                raise Denied(f"验证覆盖 {cover['id']} 早于最近一次重开")
            parent = re.match(r"^#(\d+)$", values.get("母 issue") or "")
            verify_id = re.match(r"^(\d+)$", values.get("验证评论") or "")
            if not parent or not verify_id or not values.get("覆盖条目"):
                raise Denied(f"验证覆盖 {cover['id']} 缺少母 issue、验证评论或覆盖条目")
            parent_number = int(parent.group(1))
            data = parent_data(parent_number)
            if data is None:
                raise Denied(f"母 issue #{parent_number} 不存在")
            parent_comments, parent_permissions, parent_events, children = data
            if number not in children:
                raise Denied(f"#{number} 不是 #{parent_number} 的 sub-issue")
            verified = verification_status(parent_comments, parent_permissions, parent_events)
            if verified["verify_comment"] != int(verify_id.group(1)):
                raise Denied(f"验证评论 {verify_id.group(1)} 不是 #{parent_number} 当前有效的验证")
            if (values.get("合并 SHA") or "").lower() != verified["merge_sha"]:
                raise Denied("验证覆盖的合并 SHA 与母 issue 本轮合并不一致")
            if number not in verified["covers"]:
                raise Denied(f"母 issue 的验证没有一条通过条目写明 `覆盖: #{number}`")
            return {"coverage": cover["id"], "parent": parent_number, **verified}
        except Denied as error:
            reasons.append(str(error))
    raise Denied(reasons[0] if reasons else "没有 `## 验证覆盖`")


def closure_status(number, comments, permissions, events, parent_data):
    """Same rule for the coordinator's close and the verify-gate fallback."""
    try:
        return verification_status(comments, permissions, events)
    except Denied as own:
        try:
            return coverage_status(number, comments, permissions, events, parent_data)
        except Denied as cover:
            raise Denied(f"{own}；{cover}" if trusted(comments, permissions, "coverage") else str(own))


def dispatch_decision(role, model, issue, comments, permissions, events, author_model=None, impl_model=None):
    """Release record for a dispatch, or Denied. Status labels never decide."""
    if is_pr(issue):
        raise Denied("编号是 PR，不是 issue")
    if issue.get("state") != "open":
        raise Denied("issue 已关闭")
    labels = {label["name"] for label in issue.get("labels", [])}
    record = {"issue": issue["number"], "role": role, "model": model}
    if role == "design":
        return record
    design = current_design(comments, permissions)
    record.update({"design_comment": design["id"], "design_sha256": digest(design["body"])})
    if role == "review":
        if not author_model:
            raise Denied("派审查需要 --author-model（设计者模型，取自派工记录）")
        if author_model == model:
            raise Denied("审稿人与设计者是同一模型")
        return record
    if role == "implement":
        try:
            record.update(approval_status(comments, permissions))
        except Denied as error:
            if "hotfix" not in labels:
                raise
            record.update({"hotfix": True, "approval": f"待批准：{error}"})
        return record
    if role == "verify":
        current = merge_round(comments, permissions)
        if current is None:
            raise Denied("PR 尚未合并（没有 `## 待验证` 记录）")
        if not impl_model:
            raise Denied("派验证需要 --impl-model（实现者模型，取自派工记录）")
        if impl_model == model:
            raise Denied("验证者与实现者是同一模型")
        record.update({"pr": current[1], "merge_sha": current[2], "impl_model": impl_model})
        return record
    raise Denied(f"未知角色 {role}")


class Client:
    """Thin `gh api` wrapper: manual pagination, retries, JSON bodies via stdin."""

    def __init__(self, repo=None):
        self.retries = int(os.environ.get("DEVFLOW_RETRIES", "3"))
        self.pause = float(os.environ.get("DEVFLOW_RETRY_SLEEP", "2"))
        self.repo = repo or os.environ.get("GITHUB_REPOSITORY") or self.run(
            ["gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"]).strip()
        self.permission_cache = {}

    def run(self, argv, stdin=None, missing_ok=False):
        last = ""
        for attempt in range(self.retries):
            result = subprocess.run(argv, input=stdin, capture_output=True, text=True)
            if result.returncode == 0:
                return result.stdout
            last = (result.stderr or "").strip().splitlines()[-1:] or [""]
            last = last[0]
            if missing_ok and "HTTP 404" in result.stderr:
                return None
            if "HTTP 404" in result.stderr or "HTTP 422" in result.stderr:
                break
            if attempt + 1 < self.retries:
                time.sleep(self.pause * (attempt + 1))
        raise ApiError(f"{' '.join(argv[:4])} 失败：{last}")

    def get(self, path, missing_ok=False):
        out = self.run(["gh", "api", "-H", "Accept: application/vnd.github+json", path], missing_ok=missing_ok)
        return None if out is None else json.loads(out)

    def pages(self, path, key=None):
        items, page = [], 1
        while True:
            sep = "&" if "?" in path else "?"
            chunk = self.get(f"{path}{sep}per_page=100&page={page}")
            chunk = chunk.get(key, []) if key else chunk
            items += chunk
            if len(chunk) < 100:
                return items
            page += 1

    def send(self, method, path, payload):
        out = self.run(["gh", "api", "-X", method, path, "--input", "-"], stdin=json.dumps(payload))
        return json.loads(out) if out and out.strip() else None

    def r(self, suffix):
        return f"repos/{self.repo}/{suffix}"

    def issue(self, number):
        return self.get(self.r(f"issues/{number}"), missing_ok=True)

    def comments(self, number):
        return self.pages(self.r(f"issues/{number}/comments"))

    def events(self, number):
        return self.pages(self.r(f"issues/{number}/events"))

    def children(self, number):
        items = self.pages(self.r(f"issues/{number}/sub_issues"))
        same = f"/repos/{self.repo}"
        return {i["number"] for i in items if (i.get("repository_url") or "").endswith(same)}

    def permissions(self, comments):
        for login in {author(c) for c in comments} - set(self.permission_cache) - TRUSTED_BOTS:
            try:
                data = self.get(self.r(f"collaborators/{login}/permission"), missing_ok=True)
                self.permission_cache[login] = (data or {}).get("permission") or "none"
            except ApiError:
                self.permission_cache[login] = None
        return self.permission_cache

    def issue_bundle(self, number):
        issue = self.issue(number)
        if issue is None:
            return None
        comments = self.comments(number)
        return issue, comments, dict(self.permissions(comments))

    def parent_data(self, number):
        bundle = self.issue_bundle(number)
        if bundle is None or is_pr(bundle[0]):
            return None
        issue, comments, permissions = bundle
        return comments, permissions, self.events(number), self.children(number)


def evaluate_pr(client, number):
    pr = client.get(client.r(f"pulls/{number}"))
    open_prs = client.pages(client.r("pulls?state=open"))
    refs, _ = parse_refs(pr.get("body"))
    issues = {n: client.issue_bundle(n) for n in refs}
    refs, problems = pr_problems(pr, open_prs, issues)
    return pr, refs, problems


def publish_gate(client, number):
    pr, refs, problems = evaluate_pr(client, number)
    if pr.get("state") != "open":
        return 0
    state = "failure" if problems else "success"
    summary = problems[0] if problems else "设计批准有效：" + "、".join(f"#{n}" for n in refs)
    description = f"PR #{number}: {summary}"
    if len(description) > 140:
        description = description[:139] + "…"
    client.send("POST", client.r(f"statuses/{pr['head']['sha']}"), {
        "state": state, "context": STATUS_CONTEXT, "description": description,
        "target_url": pr.get("html_url"),
    })
    print(f"design-gate PR #{number} {pr['head']['sha'][:12]} {state}")
    for problem in problems:
        print(f"  - {problem}")
    return 0


def affected_prs(client, issue_number):
    found = []
    for pr in client.pages(client.r("pulls?state=open")):
        refs, _ = parse_refs(pr.get("body"))
        if issue_number in refs or pr["number"] == issue_number:
            found.append(pr["number"])
    return found


def post_merge(client, number):
    """Idempotent: label every Refs issue status:verify and leave one marker comment."""
    pr = client.get(client.r(f"pulls/{number}"))
    if not pr.get("merged_at") or not pr.get("merge_commit_sha"):
        raise Denied(f"PR #{number} 尚未合并")
    sha = pr["merge_commit_sha"]
    refs, _ = parse_refs(pr.get("body"))
    marker = MARKER.format(pr=number, sha=sha)
    for issue_number in refs:
        issue = client.issue(issue_number)
        if issue is None or is_pr(issue):
            print(f"跳过 #{issue_number}：不是本仓库 issue", file=sys.stderr)
            continue
        labels = {label["name"] for label in issue.get("labels", [])}
        if "status:verify" not in labels:
            client.send("POST", client.r(f"issues/{issue_number}/labels"), {"labels": ["status:verify"]})
        for stale in sorted(labels & set(STATUS_LABELS) - {"status:verify"}):
            client.run(["gh", "api", "-X", "DELETE",
                        client.r(f"issues/{issue_number}/labels/{stale.replace(':', '%3A')}")], missing_ok=True)
        if not any(marker in (c.get("body") or "") for c in client.comments(issue_number)):
            body = (f"## 待验证\n\nPR: #{number}\n合并 SHA: {sha}\n\n"
                    "请主控派出与实现者不同模型的验证者，并按 docs/dev-process.md 留 `## 验证登记`。\n\n"
                    f"{marker}\n")
            client.send("POST", client.r(f"issues/{issue_number}/comments"), {"body": body})
        print(f"#{issue_number}: status:verify，合并 SHA {sha[:12]}")
    return 0


def merge(client, number, dry_run=False):
    """Live authorization, then merge pinned to the authorized head, then post-merge."""
    pr, refs, problems = evaluate_pr(client, number)
    if pr.get("merged_at"):
        if dry_run:
            print(f"PR #{number} 已合并；去掉 --dry-run 才会补做合并后处理")
            return 0
        print(f"PR #{number} 已合并，继续合并后处理")
        return post_merge(client, number)
    if pr.get("state") != "open":
        raise Denied(f"PR #{number} 不是开放状态")
    head = pr["head"]["sha"]
    pr_comments = client.comments(number)
    try:
        code_review_status(pr_comments, dict(client.permissions(pr_comments)), head)
    except Denied as error:
        problems.append(str(error))
    runs = client.pages(client.r(f"commits/{head}/check-runs"), key="check_runs")
    problems += ci_problems(runs, client.get(client.r(f"commits/{head}/status")))
    if problems:
        raise Denied("；".join(problems))
    if dry_run:
        print(f"现场授权通过：PR #{number} head {head}")
        return 0
    client.run(["gh", "pr", "merge", str(number), "--repo", client.repo, "--merge",
                "--match-head-commit", head])
    return post_merge(client, number)


def verify_closed(client, number):
    """verify-gate fallback for a closed issue. Idempotent per closed event."""
    issue = client.issue(number)
    if issue is None or is_pr(issue) or issue.get("state") != "closed":
        return 0
    if issue.get("state_reason") not in (None, "completed"):
        print(f"#{number} 以 {issue.get('state_reason')} 关闭，不需要验证")
        return 0
    events = client.events(number)
    closed = [e for e in events if e.get("event") == "closed"]
    marker = REOPEN_MARKER.format(event=closed[-1]["id"] if closed else "unknown")
    comments = client.comments(number)
    permissions = dict(client.permissions(comments))
    try:
        result = closure_status(number, comments, permissions, events, client.parent_data)
        print(f"#{number} 有有效验证：{json.dumps(result, ensure_ascii=False, default=sorted)}")
        return 0
    except Denied as error:
        reason = str(error)
    client.send("PATCH", client.r(f"issues/{number}"), {"state": "open"})
    if not any(marker in (c.get("body") or "") for c in comments):
        body = ("verify-gate：本 issue 以「已完成」关闭，但没有本轮有效验证，已重新打开。\n\n"
                f"原因：{reason}\n\n"
                "有效验证见 docs/dev-process.md；重复或不成立请以 not planned / duplicate 关闭。\n\n"
                f"{marker}\n")
        client.send("POST", client.r(f"issues/{number}/comments"), {"body": body})
    print(f"#{number} 已重开：{reason}")
    return 0


def close_issue(client, number):
    comments = client.comments(number)
    result = closure_status(number, comments, dict(client.permissions(comments)),
                            client.events(number), client.parent_data)
    client.send("PATCH", client.r(f"issues/{number}"), {"state": "closed", "state_reason": "completed"})
    print(f"#{number} 已关闭：{json.dumps(result, ensure_ascii=False, default=sorted)}")
    return 0


def emit(client, body, issue, post):
    if post:
        client.send("POST", client.r(f"issues/{issue}/comments"), {"body": body})
        print(f"已发布到 #{issue}")
    else:
        sys.stdout.write(body)
    return 0


def approval_body(client, issue, review_id, dispatch, model, scope):
    comments = client.comments(issue)
    permissions = dict(client.permissions(comments))
    design = current_design(comments, permissions)
    review = {c["id"]: c for c in comments}.get(review_id)
    if review is None or kind_of(review) != "review":
        raise Denied(f"{review_id} 不是 `## 设计审查`")
    if review_target(review["body"]) != (design["id"], digest(design["body"])):
        raise Denied(f"审查 {review_id} 审的不是当前设计 {design['id']}")
    if conclusion(review["body"]) != "通过":
        raise Denied(f"审查 {review_id} 的结论不是「通过」")
    return (f"## 批准\n\n设计评论: {design['id']} sha256:{digest(design['body'])}\n"
            f"审查评论: {review_id} sha256:{digest(review['body'])}\n"
            f"审查派工: {dispatch} 模型: {model}\n范围: {scope}\n")


def registration_body(client, issue, dispatch, model, impl_model, verify_id):
    comments = client.comments(issue)
    current = merge_round(comments, dict(client.permissions(comments)))
    if current is None:
        raise Denied("没有 `## 待验证` 记录，PR 尚未合并")
    body = (f"## 验证登记\n\n验证派工: {dispatch} 模型: {model}\n实现模型: {impl_model}\n"
            f"合并 SHA: {current[2]}\n")
    if verify_id:
        verify = {c["id"]: c for c in comments}.get(verify_id)
        if verify is None or kind_of(verify) != "verify":
            raise Denied(f"{verify_id} 不是 `## 验证`")
        body += f"验证评论: {verify_id} sha256:{digest(verify['body'])}\n"
    return body


def main(argv=None):
    parser = argparse.ArgumentParser(prog="devflow")
    parser.add_argument("--repo")
    sub = parser.add_subparsers(dest="command", required=True)
    gate = sub.add_parser("gate", help="publish design-gate statuses for a PR or an issue's PRs")
    gate.add_argument("--pr", type=int)
    gate.add_argument("--issue", type=int)
    for name in ("merge", "post-merge", "verify-closed", "close", "approval-status", "design-ref"):
        item = sub.add_parser(name)
        item.add_argument("number", type=int)
        if name == "merge":
            item.add_argument("--dry-run", action="store_true")
    dispatch = sub.add_parser("dispatch")
    dispatch.add_argument("number", type=int)
    dispatch.add_argument("role", choices=["design", "review", "implement", "verify"])
    dispatch.add_argument("--model", required=True)
    dispatch.add_argument("--author-model")
    dispatch.add_argument("--impl-model")
    approve = sub.add_parser("approve")
    approve.add_argument("number", type=int)
    approve.add_argument("--review", type=int, required=True)
    approve.add_argument("--review-dispatch", required=True)
    approve.add_argument("--review-model", required=True)
    approve.add_argument("--scope", required=True)
    approve.add_argument("--post", action="store_true")
    register = sub.add_parser("register-verify")
    register.add_argument("number", type=int)
    register.add_argument("--dispatch", required=True)
    register.add_argument("--model", required=True)
    register.add_argument("--impl-model", required=True)
    register.add_argument("--verify-comment", type=int)
    register.add_argument("--post", action="store_true")
    cover = sub.add_parser("cover")
    cover.add_argument("number", type=int)
    cover.add_argument("--parent", type=int, required=True)
    cover.add_argument("--verify-comment", type=int, required=True)
    cover.add_argument("--item", required=True)
    cover.add_argument("--post", action="store_true")
    args = parser.parse_args(argv)
    try:
        client = Client(args.repo)
        if args.command == "gate":
            numbers = [args.pr] if args.pr else affected_prs(client, args.issue) if args.issue else []
            for number in numbers:
                publish_gate(client, number)
            return 0
        if args.command == "merge":
            return merge(client, args.number, args.dry_run)
        if args.command == "post-merge":
            return post_merge(client, args.number)
        if args.command == "verify-closed":
            return verify_closed(client, args.number)
        if args.command == "close":
            return close_issue(client, args.number)
        if args.command in ("approval-status", "design-ref"):
            comments = client.comments(args.number)
            permissions = dict(client.permissions(comments))
            if args.command == "design-ref":
                design = current_design(comments, permissions)
                print(f"审查对象: {design['id']} sha256:{digest(design['body'])}")
            else:
                print(json.dumps(approval_status(comments, permissions), ensure_ascii=False))
            return 0
        if args.command == "dispatch":
            issue = client.issue(args.number)
            if issue is None:
                raise Denied(f"#{args.number} 不存在")
            comments = client.comments(args.number)
            record = dispatch_decision(args.role, args.model, issue, comments,
                                       dict(client.permissions(comments)), client.events(args.number),
                                       args.author_model, args.impl_model)
            record["released_at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            record["kind"] = "dispatch-release"
            print(json.dumps(record, ensure_ascii=False, sort_keys=True))
            return 0
        if args.command == "approve":
            body = approval_body(client, args.number, args.review, args.review_dispatch,
                                 args.review_model, args.scope)
            return emit(client, body, args.number, args.post)
        if args.command == "register-verify":
            body = registration_body(client, args.number, args.dispatch, args.model,
                                     args.impl_model, args.verify_comment)
            return emit(client, body, args.number, args.post)
        if args.command == "cover":
            data = client.parent_data(args.parent)
            if data is None:
                raise Denied(f"#{args.parent} 不是 issue")
            verified = verification_status(*data[:3])
            if verified["verify_comment"] != args.verify_comment:
                raise Denied(f"{args.verify_comment} 不是 #{args.parent} 当前有效的验证")
            body = (f"## 验证覆盖\n\n母 issue: #{args.parent}\n验证评论: {args.verify_comment}\n"
                    f"合并 SHA: {verified['merge_sha']}\n覆盖条目: {args.item}\n")
            return emit(client, body, args.number, args.post)
    except Denied as error:
        print(f"拒绝：{error}", file=sys.stderr)
        return 1
    except ApiError as error:
        print(f"GitHub 读写失败：{error}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    sys.exit(main())
