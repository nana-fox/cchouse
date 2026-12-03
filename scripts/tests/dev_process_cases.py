#!/usr/bin/env python3
"""Fixture cases for scripts/dev/devflow.py, plus mutants that prove each case can go red.

Every case drives devflow.main() against an in-memory GitHub world that answers the
`gh` command lines devflow builds, so retries, pagination and writes are exercised.
"""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
import re
import sys
import types
from pathlib import Path
from urllib.parse import parse_qs, urlsplit, unquote

ROOT = Path(__file__).resolve().parents[2]
LIB = ROOT / "scripts" / "dev" / "devflow.py"
REPO = "o/r"
HEAD = "a" * 40
HEAD2 = "b" * 40
MERGED = "c" * 40
OLD_MERGE = "d" * 40


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


class World:
    def __init__(self):
        self.clock = 0
        self.next_id = 1000
        self.issues, self.comments, self.events, self.pulls = {}, {}, {}, {}
        self.perms = {"maint": "admin", "outsider": "read"}
        self.subs = {}
        self.check_runs = {}
        self.statuses = {}
        self.posted_status = []
        self.fail = {}
        self.writes = []
        self.merge_calls = []
        self.before_merge = None
        self.gets = 0

    def now(self):
        self.clock += 1
        return "2026-01-01T%02d:%02d:%02dZ" % (self.clock // 3600, self.clock // 60 % 60, self.clock % 60)

    def issue(self, number, labels=(), state="open", reason=None):
        self.issues[number] = {"number": number, "state": state, "state_reason": reason,
                               "labels": [{"name": n} for n in labels]}
        self.comments.setdefault(number, [])
        self.events.setdefault(number, [])

    def comment(self, number, body, login="maint"):
        self.next_id += 1
        assoc = "OWNER" if login == "maint" else "NONE"
        self.comments.setdefault(number, []).append({
            "id": self.next_id, "body": body, "user": {"login": login},
            "author_association": assoc, "created_at": self.now()})
        return self.next_id

    def edit(self, number, cid, body):
        for c in self.comments[number]:
            if c["id"] == cid:
                c["body"] = body

    def delete(self, number, cid):
        self.comments[number] = [c for c in self.comments[number] if c["id"] != cid]

    def body(self, number, cid):
        return next(c["body"] for c in self.comments[number] if c["id"] == cid)

    def event(self, number, kind):
        self.next_id += 1
        self.events[number].append({"id": self.next_id, "event": kind, "created_at": self.now()})

    def pr(self, number, body, head=HEAD, ci=True):
        self.pulls[number] = {"number": number, "state": "open", "body": body, "head": {"sha": head},
                              "merged_at": None, "merge_commit_sha": None,
                              "html_url": f"https://github.com/{REPO}/pull/{number}"}
        self.issues[number] = {"number": number, "state": "open", "labels": [], "pull_request": {"url": f"{REPO}/pulls/{number}"}}
        self.comments.setdefault(number, [])
        if ci:
            self.check_runs[head] = [{"name": "scripts", "status": "completed", "conclusion": "success"}]

    # ---- fake `gh` -------------------------------------------------------------------------
    def run(self, argv, input=None, capture_output=True, text=True):
        try:
            out = self.handle(argv, input)
            return types.SimpleNamespace(returncode=0, stdout=out, stderr="")
        except LookupError as error:
            return types.SimpleNamespace(returncode=1, stdout="", stderr=f"gh: Not Found (HTTP 404) {error}")
        except RuntimeError as error:
            return types.SimpleNamespace(returncode=1, stdout="", stderr=f"gh: {error} (HTTP 502)")

    def handle(self, argv, stdin):
        if argv[:3] == ["gh", "repo", "view"]:
            return REPO + "\n"
        if argv[:3] == ["gh", "pr", "merge"]:
            return self.merge(argv)
        assert argv[:2] == ["gh", "api"], argv
        method, path = "GET", None
        rest = argv[2:]
        while rest:
            item = rest.pop(0)
            if item == "-X":
                method = rest.pop(0)
            elif item in ("-H", "--input"):
                rest.pop(0)
            else:
                path = item
        key = f"{method} {path.split('?')[0]}"
        for prefix, count in list(self.fail.items()):
            if key.startswith(prefix) and count:
                self.fail[prefix] = count - 1
                raise RuntimeError("Bad Gateway")
        payload = json.loads(stdin) if stdin else None
        parts = urlsplit(path)
        query = {k: v[0] for k, v in parse_qs(parts.query).items()}
        segs = [unquote(s) for s in parts.path.split("/")]
        assert segs[:3] == ["repos", "o", "r"], path
        segs = segs[3:]
        if method == "GET":
            self.gets += 1
            value = self.read(segs, query)
            if isinstance(value, list) or (isinstance(value, dict) and "check_runs" in value):
                size, page = int(query.get("per_page", 30)), int(query.get("page", 1))
                if isinstance(value, dict):
                    value = {"check_runs": value["check_runs"][(page - 1) * size:page * size]}
                else:
                    value = value[(page - 1) * size:page * size]
            return json.dumps(value)
        self.writes.append((method, "/".join(segs), payload))
        return json.dumps(self.write(method, segs, payload))

    def read(self, segs, query):
        if segs[0] == "issues":
            number = int(segs[1])
            if number not in self.issues:
                raise LookupError(number)
            if len(segs) == 2:
                return self.issues[number]
            if segs[2] == "comments":
                return self.comments[number]
            if segs[2] == "events":
                return self.events.get(number, [])
            if segs[2] == "sub_issues":
                return [{"number": n, "repository_url": f"https://api.github.com/repos/{REPO}"}
                        for n in self.subs.get(number, [])]
        if segs[0] == "pulls":
            if len(segs) == 1:
                return [p for p in self.pulls.values() if p["state"] == "open"]
            if int(segs[1]) not in self.pulls:
                raise LookupError(segs[1])
            return self.pulls[int(segs[1])]
        if segs[0] == "collaborators":
            return {"permission": self.perms.get(segs[1], "none")}
        if segs[0] == "commits" and segs[2] == "check-runs":
            return {"check_runs": self.check_runs.get(segs[1], [])}
        if segs[0] == "commits" and segs[2] == "status":
            return {"statuses": self.statuses.get(segs[1], [])}
        raise LookupError("/".join(segs))

    def write(self, method, segs, payload):
        if segs[0] == "statuses":
            self.posted_status.append((segs[1], payload))
            return {}
        number = int(segs[1])
        if number not in self.issues:
            raise LookupError(number)
        issue = self.issues[number]
        if method == "POST" and segs[2:] == ["comments"]:
            return {"id": self.comment(number, payload["body"], login="github-actions[bot]")}
        if method == "POST" and segs[2:] == ["labels"]:
            for name in payload["labels"]:
                if name not in [l["name"] for l in issue["labels"]]:
                    issue["labels"].append({"name": name})
            return issue["labels"]
        if method == "DELETE" and segs[2] == "labels":
            issue["labels"] = [l for l in issue["labels"] if l["name"] != segs[3]]
            return None
        if method == "PATCH" and len(segs) == 2:
            if payload["state"] != issue["state"]:
                self.event(number, "reopened" if payload["state"] == "open" else "closed")
            issue.update(payload)
            return issue
        raise LookupError("/".join(segs))

    def merge(self, argv):
        number = int(argv[3])
        self.merge_calls.append(argv)
        if self.before_merge:
            self.before_merge(self)
        pr = self.pulls[number]
        if "--match-head-commit" in argv and argv[argv.index("--match-head-commit") + 1] != pr["head"]["sha"]:
            raise RuntimeError("head moved")
        pr.update({"state": "closed", "merged_at": self.now(), "merge_commit_sha": MERGED})
        return ""

    def labels(self, number):
        return sorted(l["name"] for l in self.issues[number]["labels"])

    def status_for(self, head):
        found = [p for h, p in self.posted_status if h == head]
        return found[-1]["state"] if found else None


# ---- builders ---------------------------------------------------------------------------------
def design(w, n, text="## 设计 v1\n\n改法：……\n"):
    return w.comment(n, text)


def review(w, n, did, verdict="通过", login="maint", target_sha=None):
    target_sha = target_sha or sha(w.body(n, did))
    return w.comment(n, f"## 设计审查 · 审查对象: {did} sha256:{target_sha}\n\n- 无 P1\n\n结论：{verdict}\n", login)


def approve(w, n, did, rid, login="maint"):
    return w.comment(n, (f"## 批准\n\n设计评论: {did} sha256:{sha(w.body(n, did))}\n"
                         f"审查评论: {rid} sha256:{sha(w.body(n, rid))}\n"
                         "审查派工: ctx_review 模型: model-b\n范围: 只改门禁\n"), login)


def approved(w, n, labels=()):
    w.issue(n, labels)
    did = design(w, n)
    rid = review(w, n, did)
    aid = approve(w, n, did, rid)
    return did, rid, aid


def marker(w, n, pr=7, merge=MERGED):
    return w.comment(n, f"## 待验证\n\nPR: #{pr}\n合并 SHA: {merge}\n", "github-actions[bot]")


def verify(w, n, did, merge=MERGED, login="maint", items=("- [通过] 门禁红绿（替身）",), verdict="通过"):
    lines = "\n".join(items)
    return w.comment(n, f"## 验证\n\n合并 SHA: {merge}\n设计: {did}\n\n{lines}\n\n结论：{verdict}\n", login)


def register(w, n, vid, merge=MERGED, model="model-c", impl="model-a"):
    return w.comment(n, (f"## 验证登记\n\n验证派工: ctx_verify 模型: {model}\n实现模型: {impl}\n"
                         f"合并 SHA: {merge}\n验证评论: {vid} sha256:{sha(w.body(n, vid))}\n"))


def verified(w, n, items=("- [通过] 门禁红绿（替身）",), **kw):
    did, _, _ = approved(w, n)
    marker(w, n)
    vid = verify(w, n, did, items=items, **kw)
    register(w, n, vid)
    return did, vid


def closed(w, n, reason="completed"):
    w.issues[n].update({"state": "closed", "state_reason": reason})
    w.event(n, "closed")


def code_review(w, pr, head=HEAD, verdict="通过"):
    return w.comment(pr, f"## 代码审查\n\nHead SHA: {head}\n审查派工: ctx_cr 模型: model-b\n\n结论：{verdict}\n")


# ---- harness ----------------------------------------------------------------------------------
def load(path):
    spec = importlib.util.spec_from_file_location("devflow_under_test", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def call(lib, w, *argv):
    lib.subprocess = types.SimpleNamespace(run=w.run)
    lib.time = types.SimpleNamespace(sleep=lambda _: None)
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = lib.main([str(a) for a in argv])
    return code, out.getvalue(), err.getvalue()


CASES = []


def case(name):
    def register_case(fn):
        CASES.append((name, fn))
        return fn
    return register_case


def gate(lib, w, pr=7, head=HEAD):
    call(lib, w, "gate", "--pr", pr)
    return w.status_for(head)


def expect(condition, message="unexpected result"):
    if not condition:
        raise AssertionError(message)


# ---- design-gate ------------------------------------------------------------------------------
@case("gate: 有效批准 → success，描述带 PR 号")
def _(lib, w):
    approved(w, 1)
    w.pr(7, "说明\n\nRefs #1\n")
    expect(gate(lib, w) == "success")
    expect(w.posted_status[-1][1]["description"].startswith("PR #7:"))
    expect(w.posted_status[-1][1]["context"] == "design-gate")


@case("gate: 无 Refs → failure")
def _(lib, w):
    approved(w, 1)
    w.pr(7, "没有引用")
    expect(gate(lib, w) == "failure")


@case("gate: Refs 不存在的 issue → failure")
def _(lib, w):
    approved(w, 1)
    w.pr(7, "Refs #1\nRefs #404\n")
    expect(gate(lib, w) == "failure")


@case("gate: Refs 指向 PR 而非 issue → failure")
def _(lib, w):
    approved(w, 1)
    w.pr(8, "Refs #1\n", head=HEAD2)
    w.pr(7, "Refs #8\n")
    expect(gate(lib, w) == "failure" and "是 PR" in w.posted_status[-1][1]["description"])


@case("gate: Closes 关键字 → failure")
def _(lib, w):
    approved(w, 1)
    w.pr(7, "Refs #1\nCloses #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 无批准 → failure")
def _(lib, w):
    w.issue(1)
    did = design(w, 1)
    review(w, 1, did)
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 批准后设计被编辑 → failure")
def _(lib, w):
    did, _, _ = approved(w, 1)
    w.edit(1, did, "## 设计 v1\n\n改法：偷偷改了\n")
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 批准后审查被编辑 → failure")
def _(lib, w):
    _, rid, _ = approved(w, 1)
    w.edit(1, rid, w.body(1, rid).replace("无 P1", "有 P1"))
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 审查评论被删除 → failure")
def _(lib, w):
    _, rid, _ = approved(w, 1)
    w.delete(1, rid)
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 撤销批准 → failure；重新批准 → success")
def _(lib, w):
    did, rid, _ = approved(w, 1)
    w.comment(1, "## 撤销批准\n\n原因：范围变了\n")
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")
    approve(w, 1, did, rid)
    expect(gate(lib, w) == "success")


@case("gate: 非协作者伪造批准 → failure")
def _(lib, w):
    w.issue(1)
    did = design(w, 1)
    rid = review(w, 1, did)
    approve(w, 1, did, rid, login="outsider")
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 非协作者伪造设计不会成为当前设计")
def _(lib, w):
    approved(w, 1)
    w.comment(1, "## 设计 v9\n\n外部改写\n", login="outsider")
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "success")


@case("gate: 非协作者撤销不生效")
def _(lib, w):
    approved(w, 1)
    w.comment(1, "## 撤销批准\n", login="outsider")
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "success")


@case("gate: v1 批准在 v2 发布后失效")
def _(lib, w):
    approved(w, 1)
    design(w, 1, "## 设计 v2\n\n新方案\n")
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 新设计配旧审查（审查对象不是当前设计）→ failure")
def _(lib, w):
    w.issue(1)
    v1 = design(w, 1)
    v2 = design(w, 1, "## 设计 v2\n\n新方案\n")
    rid = review(w, 1, v1)
    w.comment(1, (f"## 批准\n\n设计评论: {v2} sha256:{sha(w.body(1, v2))}\n"
                  f"审查评论: {rid} sha256:{sha(w.body(1, rid))}\n审查派工: x 模型: m\n范围: s\n"))
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: `## 设计审查` 不会被当成下一版设计")
def _(lib, w):
    approved(w, 1)
    w.comment(1, "## 设计审查\n\n追加意见\n\n结论：改了再审\n")
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "success")


@case("gate: 审查结论非「通过」→ failure")
def _(lib, w):
    w.issue(1)
    did = design(w, 1)
    rid = review(w, 1, did, verdict="改了再审")
    approve(w, 1, did, rid)
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 批准早于审查 → failure")
def _(lib, w):
    w.issue(1)
    did = design(w, 1)
    review_body = f"## 设计审查 · 审查对象: {did} sha256:{sha(w.body(1, did))}\n\n结论：通过\n"
    future = w.next_id + 2
    w.comment(1, (f"## 批准\n\n设计评论: {did} sha256:{sha(w.body(1, did))}\n"
                  f"审查评论: {future} sha256:{sha(review_body)}\n审查派工: x 模型: m\n范围: s\n"))
    expect(w.comment(1, review_body) == future)
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 多 issue 其一无批准 → failure")
def _(lib, w):
    approved(w, 1)
    w.issue(2)
    w.pr(7, "Refs #1\nRefs #2\n")
    expect(gate(lib, w) == "failure")


@case("gate: hotfix 标签不放宽合并前批准 → failure")
def _(lib, w):
    w.issue(1, labels=("hotfix",))
    design(w, 1)
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "failure")


@case("gate: 同 head SHA 双 PR 都失败（含关联完整的一条）")
def _(lib, w):
    approved(w, 1)
    w.pr(7, "Refs #1\n")
    w.pr(9, "没有引用\n")
    expect(gate(lib, w, 7) == "failure")
    expect(gate(lib, w, 9) == "failure")
    expect("同一提交" in w.posted_status[-2][1]["description"])


@case("gate: 归并只校验母 issue；直接 Refs 子 issue → failure")
def _(lib, w):
    approved(w, 1)
    w.issue(2)
    w.subs[1] = [2]
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "success")
    w.pulls[7]["body"] = "Refs #1\nRefs #2\n"
    expect(gate(lib, w) == "failure")


@case("gate: issue 事件为所有引用它的开放 PR 重算并覆盖旧结果")
def _(lib, w):
    approved(w, 1)
    w.pr(7, "Refs #1\n")
    w.pr(8, "Refs #1\n", head=HEAD2)
    w.pr(10, "Refs #3\n", head="e" * 40)
    call(lib, w, "gate", "--pr", 7)
    expect(w.status_for(HEAD) == "success")
    w.comment(1, "## 撤销批准\n")
    call(lib, w, "gate", "--issue", 1)
    expect(w.status_for(HEAD) == "failure" and w.status_for(HEAD2) == "failure")
    expect(w.status_for("e" * 40) is None)


@case("gate: 评论分页（250 条）中的批准能读到")
def _(lib, w):
    w.issue(1)
    for i in range(140):
        w.comment(1, f"闲聊 {i}")
    did = design(w, 1)
    rid = review(w, 1, did)
    for i in range(100):
        w.comment(1, f"闲聊 {i}")
    approve(w, 1, did, rid)
    w.pr(7, "Refs #1\n")
    expect(gate(lib, w) == "success")


@case("gate: API 暂时失败重试后成功；持续失败退出码 2")
def _(lib, w):
    approved(w, 1)
    w.pr(7, "Refs #1\n")
    w.fail["GET repos/o/r/issues/1/comments"] = 2
    expect(gate(lib, w) == "success")
    w.fail["GET repos/o/r/pulls/7"] = 99
    code, _, err = call(lib, w, "gate", "--pr", 7)
    expect(code == 2 and "失败" in err)


# ---- dispatch ---------------------------------------------------------------------------------
@case("dispatch: implement 无批准拒绝；有批准放行并带放行记录")
def _(lib, w):
    w.issue(1)
    did = design(w, 1)
    code, _, _ = call(lib, w, "dispatch", 1, "implement", "--model", "model-a")
    expect(code == 1)
    rid = review(w, 1, did)
    aid = approve(w, 1, did, rid)
    code, out, _ = call(lib, w, "dispatch", 1, "implement", "--model", "model-a")
    record = json.loads(out)
    expect(code == 0 and record["design_comment"] == did and record["approval_comment"] == aid)
    expect(record["design_sha256"] == sha(w.body(1, did)) and record["kind"] == "dispatch-release")


@case("dispatch: 设计失效后续派也被拒")
def _(lib, w):
    approved(w, 1)
    design(w, 1, "## 设计 v2\n\n改了\n")
    code, _, err = call(lib, w, "dispatch", 1, "implement", "--model", "model-a")
    expect(code == 1 and "当前设计" in err)


@case("dispatch: hotfix 允许审查与实现并行派出")
def _(lib, w):
    w.issue(1, labels=("hotfix",))
    design(w, 1)
    code, out, _ = call(lib, w, "dispatch", 1, "implement", "--model", "model-a")
    expect(code == 0 and json.loads(out)["hotfix"] is True)
    w.issue(2)
    design(w, 2)
    code, _, _ = call(lib, w, "dispatch", 2, "implement", "--model", "model-a")
    expect(code == 1)


@case("dispatch: 审稿人与设计者同模型被拒")
def _(lib, w):
    w.issue(1)
    design(w, 1)
    expect(call(lib, w, "dispatch", 1, "review", "--model", "m", "--author-model", "m")[0] == 1)
    expect(call(lib, w, "dispatch", 1, "review", "--model", "m", "--author-model", "n")[0] == 0)


@case("dispatch: verify 需已合并且验证者不是实现模型")
def _(lib, w):
    approved(w, 1)
    expect(call(lib, w, "dispatch", 1, "verify", "--model", "c", "--impl-model", "a")[0] == 1)
    marker(w, 1)
    expect(call(lib, w, "dispatch", 1, "verify", "--model", "a", "--impl-model", "a")[0] == 1)
    code, out, _ = call(lib, w, "dispatch", 1, "verify", "--model", "c", "--impl-model", "a")
    expect(code == 0 and json.loads(out)["merge_sha"] == MERGED)


@case("dispatch: 已关闭 issue 拒绝")
def _(lib, w):
    approved(w, 1)
    closed(w, 1)
    expect(call(lib, w, "dispatch", 1, "design", "--model", "m")[0] == 1)


# ---- merge.sh ---------------------------------------------------------------------------------
def mergeable(w):
    approved(w, 1, labels=("status:implementing",))
    w.pr(7, "Refs #1\n")
    code_review(w, 7)


@case("merge: 现场授权通过 → --match-head-commit 合并 → 转 status:verify 并留言")
def _(lib, w):
    mergeable(w)
    code, _, err = call(lib, w, "merge", 7)
    expect(code == 0, err)
    argv = w.merge_calls[-1]
    expect("--match-head-commit" in argv and argv[argv.index("--match-head-commit") + 1] == HEAD)
    expect("--merge" in argv)
    expect(w.labels(1) == ["status:verify"])
    markers = [c for c in w.comments[1] if c["body"].startswith("## 待验证")]
    expect(len(markers) == 1 and MERGED in markers[0]["body"])


@case("merge: 授权前撤销批准 → 拒绝")
def _(lib, w):
    mergeable(w)
    w.comment(1, "## 撤销批准\n")
    expect(call(lib, w, "merge", 7)[0] == 1 and not w.merge_calls)


@case("merge: PR 正文删掉 Refs → 拒绝")
def _(lib, w):
    mergeable(w)
    w.pulls[7]["body"] = "改了正文"
    expect(call(lib, w, "merge", 7)[0] == 1 and not w.merge_calls)


@case("merge: 同 head SHA 另有开放 PR → 拒绝")
def _(lib, w):
    mergeable(w)
    w.pr(9, "Refs #1\n")
    expect(call(lib, w, "merge", 7)[0] == 1 and not w.merge_calls)


@case("merge: 代码审查绑定旧 head 或最新结论非通过 → 拒绝")
def _(lib, w):
    mergeable(w)
    w.pulls[7]["head"]["sha"] = HEAD2
    w.check_runs[HEAD2] = w.check_runs[HEAD]
    expect(call(lib, w, "merge", 7)[0] == 1)
    code_review(w, 7, head=HEAD2)
    code_review(w, 7, head=HEAD2, verdict="改了再审")
    expect(call(lib, w, "merge", 7)[0] == 1 and not w.merge_calls)


@case("merge: CI 未完成或失败 → 拒绝；design-gate 状态不计入 CI")
def _(lib, w):
    mergeable(w)
    w.check_runs[HEAD] = [{"name": "native", "status": "in_progress", "conclusion": None}]
    expect(call(lib, w, "merge", 7)[0] == 1)
    w.check_runs[HEAD] = [{"name": "native", "status": "completed", "conclusion": "failure"}]
    expect(call(lib, w, "merge", 7)[0] == 1)
    w.check_runs[HEAD] = [{"name": "native", "status": "completed", "conclusion": "success"}]
    w.statuses[HEAD] = [{"context": "other", "state": "pending"}]
    expect(call(lib, w, "merge", 7)[0] == 1)
    w.statuses[HEAD] = [{"context": "design-gate", "state": "failure"}]
    expect(call(lib, w, "merge", 7)[0] == 0)


@case("merge: hotfix 未批准仍不能合并")
def _(lib, w):
    w.issue(1, labels=("hotfix",))
    design(w, 1)
    w.pr(7, "Refs #1\n")
    code_review(w, 7)
    expect(call(lib, w, "merge", 7)[0] == 1 and not w.merge_calls)


@case("merge: 授权后 head 被推进 → gh 的 head 匹配拒绝合并")
def _(lib, w):
    mergeable(w)
    w.before_merge = lambda world: world.pulls[7]["head"].update(sha=HEAD2)
    code, _, _ = call(lib, w, "merge", 7)
    expect(code == 2 and w.pulls[7]["merged_at"] is None)


@case("post-merge: 合并成功但写标签失败，重试后补齐且不重复留言")
def _(lib, w):
    mergeable(w)
    w.fail["POST repos/o/r/issues/1/labels"] = 99
    code, _, _ = call(lib, w, "merge", 7)
    expect(code == 2 and w.pulls[7]["merged_at"])
    w.fail.clear()
    expect(call(lib, w, "merge", 7)[0] == 0)
    expect(call(lib, w, "post-merge", 7)[0] == 0)
    expect(w.labels(1) == ["status:verify"])
    expect(len([c for c in w.comments[1] if c["body"].startswith("## 待验证")]) == 1)


@case("post-merge: 维护者手动合并后由事件补偿，重复投递幂等")
def _(lib, w):
    approved(w, 1, labels=("status:implementing",))
    w.pr(7, "Refs #1\n")
    w.pulls[7].update({"state": "closed", "merged_at": w.now(), "merge_commit_sha": MERGED})
    expect(call(lib, w, "post-merge", 7)[0] == 0)
    expect(call(lib, w, "post-merge", 7)[0] == 0)
    expect(w.labels(1) == ["status:verify"])
    expect(len([c for c in w.comments[1] if c["body"].startswith("## 待验证")]) == 1)


@case("merge --dry-run: 只授权，不合并也不写入（含已合并 PR）")
def _(lib, w):
    mergeable(w)
    expect(call(lib, w, "merge", 7, "--dry-run")[0] == 0)
    w.pulls[7].update({"state": "closed", "merged_at": w.now(), "merge_commit_sha": MERGED})
    expect(call(lib, w, "merge", 7, "--dry-run")[0] == 0)
    expect(not w.merge_calls and not w.writes)


@case("post-merge: 未合并的 PR 拒绝")
def _(lib, w):
    approved(w, 1)
    w.pr(7, "Refs #1\n")
    expect(call(lib, w, "post-merge", 7)[0] == 1 and not w.writes)


# ---- verify-gate / close ----------------------------------------------------------------------
def still_closed(lib, w, n=1):
    call(lib, w, "verify-closed", n)
    return w.issues[n]["state"] == "closed"


@case("verify-gate: completed 且无验证 → 重开留言；同一关闭事件重复投递不重复留言")
def _(lib, w):
    approved(w, 1)
    marker(w, 1)
    closed(w, 1)
    expect(not still_closed(lib, w))
    w.issues[1]["state"] = "closed"
    expect(not still_closed(lib, w))
    expect(len([c for c in w.comments[1] if c["body"].startswith("verify-gate")]) == 1)


@case("verify-gate: not planned / duplicate 关闭不受影响")
def _(lib, w):
    w.issue(1)
    closed(w, 1, "not_planned")
    expect(still_closed(lib, w))
    w.issue(2)
    closed(w, 2, "duplicate")
    expect(still_closed(lib, w, 2))


@case("verify-gate: 有效验证 → 保持关闭")
def _(lib, w):
    verified(w, 1)
    closed(w, 1)
    expect(still_closed(lib, w))


@case("verify-gate: 验证结论失败或含失败条目 → 重开")
def _(lib, w):
    verified(w, 1, verdict="失败")
    closed(w, 1)
    expect(not still_closed(lib, w))
    verified(w, 2, items=("- [通过] A", "- [失败] B"))
    closed(w, 2)
    expect(not still_closed(lib, w, 2))


@case("verify-gate: 旧合并 SHA 的验证 → 重开")
def _(lib, w):
    did, _, _ = approved(w, 1)
    marker(w, 1, merge=OLD_MERGE)
    vid = verify(w, 1, did, merge=OLD_MERGE)
    register(w, 1, vid, merge=OLD_MERGE)
    marker(w, 1, pr=8)
    closed(w, 1)
    expect(not still_closed(lib, w))
    stale = verify(w, 1, did, merge=OLD_MERGE)
    register(w, 1, stale)
    closed(w, 1)
    expect(not still_closed(lib, w))


@case("verify-gate: 未登记的验证（实现者自贴格式正确的通过）→ 重开")
def _(lib, w):
    did, _, _ = approved(w, 1)
    marker(w, 1)
    verify(w, 1, did)
    closed(w, 1)
    expect(not still_closed(lib, w))


@case("verify-gate: 非协作者发的验证即使被登记也无效 → 重开")
def _(lib, w):
    did, _, _ = approved(w, 1)
    marker(w, 1)
    vid = verify(w, 1, did, login="outsider")
    register(w, 1, vid)
    closed(w, 1)
    expect(not still_closed(lib, w))


@case("verify-gate: 登记后验证被编辑 → 重开")
def _(lib, w):
    _, vid = verified(w, 1)
    w.edit(1, vid, w.body(1, vid).replace("门禁红绿", "门禁红绿（改过）"))
    closed(w, 1)
    expect(not still_closed(lib, w))


@case("verify-gate: 验证者与实现者同模型 → 重开")
def _(lib, w):
    did, _, _ = approved(w, 1)
    marker(w, 1)
    vid = verify(w, 1, did)
    register(w, 1, vid, model="model-a", impl="model-a")
    closed(w, 1)
    expect(not still_closed(lib, w))


@case("verify-gate: 验证绑定的不是当前设计 → 重开")
def _(lib, w):
    did, _, _ = approved(w, 1)
    marker(w, 1)
    vid = verify(w, 1, did + 999)
    register(w, 1, vid)
    closed(w, 1)
    expect(not still_closed(lib, w))


@case("verify-gate: 重开后再关，沿用重开前的验证 → 重开")
def _(lib, w):
    verified(w, 1)
    closed(w, 1)
    w.issues[1]["state"] = "open"
    w.event(1, "reopened")
    closed(w, 1)
    expect(not still_closed(lib, w))


@case("verify-gate: 提交信息关闭关键字关闭（无合并记录）→ 重开")
def _(lib, w):
    approved(w, 1)
    closed(w, 1)
    expect(not still_closed(lib, w))


@case("verify-gate: 子 issue 覆盖条目有效 → 保持关闭；未覆盖的子 issue → 重开")
def _(lib, w):
    _, vid = verified(w, 1, items=("- [通过] 根因修复 覆盖: #2",))
    w.issue(2)
    w.issue(3)
    w.subs[1] = [2, 3]
    w.comment(2, f"## 验证覆盖\n\n母 issue: #1\n验证评论: {vid}\n合并 SHA: {MERGED}\n覆盖条目: 根因修复\n")
    closed(w, 2)
    closed(w, 3)
    expect(still_closed(lib, w, 2))
    expect(not still_closed(lib, w, 3))


@case("verify-gate: 母报告有效但填的是另一子 issue 的条目 → 重开")
def _(lib, w):
    _, vid = verified(w, 1, items=("- [通过] 修 A 覆盖: #2", "- [未测] 修 B 覆盖: #3"))
    w.issue(2)
    w.issue(3)
    w.subs[1] = [2, 3]
    w.comment(3, f"## 验证覆盖\n\n母 issue: #1\n验证评论: {vid}\n合并 SHA: {MERGED}\n覆盖条目: 修 A\n")
    closed(w, 3)
    expect(not still_closed(lib, w, 3))


@case("verify-gate: 母报告通过且覆盖，但子 issue 不是 sub-issue → 重开")
def _(lib, w):
    _, vid = verified(w, 1, items=("- [通过] 修 A 覆盖: #2",))
    w.issue(2)
    w.comment(2, f"## 验证覆盖\n\n母 issue: #1\n验证评论: {vid}\n合并 SHA: {MERGED}\n覆盖条目: 修 A\n")
    closed(w, 2)
    expect(not still_closed(lib, w, 2))


@case("close: 主控关闭与 verify-gate 同一判定")
def _(lib, w):
    approved(w, 1)
    marker(w, 1)
    expect(call(lib, w, "close", 1)[0] == 1 and w.issues[1]["state"] == "open")
    verified(w, 2)
    expect(call(lib, w, "close", 2)[0] == 0 and w.issues[2]["state"] == "closed")


# ---- comment generators -----------------------------------------------------------------------
@case("approve/register-verify/cover 生成的评论能通过判定")
def _(lib, w):
    w.issue(1)
    did = design(w, 1)
    code, out, _ = call(lib, w, "design-ref", 1)
    expect(code == 0 and out.strip() == f"审查对象: {did} sha256:{sha(w.body(1, did))}")
    rid = w.comment(1, f"## 设计审查 · {out.strip()}\n\n结论：通过\n")
    code, body, _ = call(lib, w, "approve", 1, "--review", rid, "--review-dispatch", "ctx", "--review-model", "b",
                         "--scope", "只改门禁")
    expect(code == 0)
    w.comment(1, body)
    expect(call(lib, w, "approval-status", 1)[0] == 0)
    marker(w, 1)
    vid = verify(w, 1, did, items=("- [通过] 修复 覆盖: #2",))
    code, body, _ = call(lib, w, "register-verify", 1, "--dispatch", "ctx_v", "--model", "c",
                         "--impl-model", "a", "--verify-comment", vid)
    expect(code == 0)
    w.comment(1, body)
    w.issue(2)
    w.subs[1] = [2]
    code, body, _ = call(lib, w, "cover", 2, "--parent", 1, "--verify-comment", vid, "--item", "修复")
    expect(code == 0)
    w.comment(2, body)
    expect(call(lib, w, "close", 2)[0] == 0)


@case("digest: 与线上评论的 sha256 算法一致（原文 UTF-8）")
def _(lib, w):
    expect(lib.digest("## 设计 v4\n") == sha("## 设计 v4\n"))
    expect(lib.kind_of({"body": "## 设计 v4（定稿）\n"}) == "design")
    expect(lib.kind_of({"body": "## 设计审查 · 审查对象: 1 sha256:" + "0" * 64}) == "review")


# ---- mutants: each one must turn at least one named case red ----------------------------------
MUTANTS = [
    ("撤销不检查", "    if revokes:\n        raise Denied(f\"批准", "    if False:\n        raise Denied(f\"批准",
     "gate: 撤销批准"),
    ("设计摘要不检查", "if design_sha != digest(design[\"body\"]):", "if False:", "gate: 批准后设计被编辑"),
    ("审查摘要不检查", "if review_sha != digest(review[\"body\"]):", "if False:", "gate: 批准后审查被编辑"),
    ("审查删除不检查", "if review is None or kind_of(review) != \"review\" or not authorized(review, permissions):",
     "if False:", "gate: 审查评论被删除"),
    ("审查对象不检查", "if review_target(review[\"body\"]) != (design[\"id\"], design_sha):", "if False:",
     "gate: 新设计配旧审查"),
    ("审查结论不检查", "及其摘要\")\n    if conclusion(review[\"body\"]) != \"通过\":", "及其摘要\")\n    if False:",
     "gate: 审查结论非"),
    ("时间顺序不检查", "if not order(design) < order(review) < order(approval):", "if False:", "gate: 批准早于审查"),
    ("当前设计取最早一条", "return designs[-1]", "return designs[0]", "gate: v1 批准在 v2 发布后失效"),
    ("任何账号都算授权", "    login = author(comment)\n", "    return True\n", "gate: 非协作者伪造批准"),
    ("审查头被当成设计", "\"design\": re.compile(r\"^## 设计(?:", "\"design\": re.compile(r\"^## 设计(?:审查)?(?:",
     "gate: `## 设计审查` 不会被当成下一版设计"),
    ("关闭关键字不检查", "if CLOSING_KEYWORD.search(text):", "if False:", "gate: Closes 关键字"),
    ("无 Refs 不报错", "    if not refs:\n        problems.append", "    if False:\n        problems.append",
     "gate: 无 Refs"),
    ("同 SHA 不检查", "    if twins:\n", "    if False:\n", "gate: 同 head SHA 双 PR"),
    ("不存在的 issue 不报错", "            problems.append(f\"#{number} 不是本仓库的 issue\")\n            continue",
     "            continue", "gate: Refs 不存在"),
    ("PR 当 issue", "if is_pr(issue):\n            problems", "if False:\n            problems",
     "gate: Refs 指向 PR"),
    ("issue 事件只重算自身", "if issue_number in refs or pr[\"number\"] == issue_number:",
     "if pr[\"number\"] == issue_number:", "gate: issue 事件"),
    ("只读第一页", "            page += 1\n", "            return items\n", "gate: 评论分页"),
    ("不重试", "self.retries = int(os.environ.get(\"DEVFLOW_RETRIES\", \"3\"))", "self.retries = 1",
     "gate: API 暂时失败"),
    ("hotfix 免实现批准", "            if \"hotfix\" not in labels:\n                raise",
     "            if False:\n                raise", "dispatch: implement 无批准"),
    ("审稿同模型放行", "if author_model == model:", "if False:", "dispatch: 审稿人与设计者同模型"),
    ("验证同模型派工放行", "if impl_model == model:", "if False:", "dispatch: verify 需已合并"),
    ("代码审查不绑 head", "if (fields(c[\"body\"]).get(\"Head SHA\") or \"\").lower() == head]", "]",
     "merge: 代码审查绑定旧 head"),
    ("CI 不检查", "    problems += ci_problems(runs,", "    _ = (runs,", "merge: CI 未完成"),
    ("合并不带 head 匹配", "\"--match-head-commit\", head])", "])", "merge: 现场授权通过"),
    ("合并后留言不去重", "if not any(marker in (c.get(\"body\") or \"\") for c in client.comments(issue_number)):",
     "if True:", "post-merge: 维护者手动合并"),
    ("合并后不改标签", "client.send(\"POST\", client.r(f\"issues/{issue_number}/labels\")",
     "print(client.r(f\"issues/{issue_number}/labels\")", "post-merge: 维护者手动合并"),
    ("dry-run 已合并仍写入", "        if dry_run:\n            print(f\"PR #{number} 已合并；", "        if False:\n            print(f\"PR #{number} 已合并；",
     "merge --dry-run"),
    ("关闭原因不区分", "if issue.get(\"state_reason\") not in (None, \"completed\"):", "if False:",
     "verify-gate: not planned"),
    ("重开留言不去重", "    if not any(marker in (c.get(\"body\") or \"\") for c in comments):\n        body = (\"verify-gate",
     "    if True:\n        body = (\"verify-gate", "verify-gate: completed 且无验证"),
    ("验证 SHA 不检查", "        return \"合并 SHA 不是本轮合并\"", "        pass", "verify-gate: 旧合并 SHA"),
    ("验证设计不检查", "        return f\"设计不是当前设计 {design['id']}\"", "        pass", "verify-gate: 验证绑定的不是当前设计"),
    ("验证不看重开时间", "        return \"早于本轮合并或最近一次重开\"", "        pass", "verify-gate: 重开后再关"),
    ("失败条目不检查", "        return \"有失败条目\"", "        pass", "verify-gate: 验证结论失败"),
    ("验证结论不检查", "        return \"结论不是「通过」\"", "        pass", "verify-gate: 验证结论失败"),
    ("验证摘要不检查", "if digest(verify[\"body\"]) != verify_sha:", "if False:", "verify-gate: 登记后验证被编辑"),
    ("验证者同模型", "if dispatch.group(2) == implementer:", "if False:", "verify-gate: 验证者与实现者同模型"),
    ("验证作者不检查", "if verify is None or kind_of(verify) != \"verify\" or not authorized(verify, permissions):",
     "if verify is None or kind_of(verify) != \"verify\":", "verify-gate: 非协作者发的验证"),
    ("覆盖条目不检查", "if number not in verified[\"covers\"]:", "if False:", "verify-gate: 母报告有效但填的是另一子"),
    ("失败条目也算覆盖", "if match and match.group(1) == \"通过\":\n            found", "if match:\n            found",
     "verify-gate: 母报告有效但填的是另一子"),
    ("sub-issue 不检查", "if number not in children:", "if False:", "verify-gate: 母报告通过且覆盖，但子 issue 不是"),
    ("无合并记录也放行", "        raise Denied(\"没有合并后的 `## 待验证` 记录，本轮还没有可验证的合并\")",
     "        return {\"verify_comment\": 0, \"covers\": set(), \"merge_sha\": \"\"}", "verify-gate: 提交信息关闭关键字"),
]


def run_cases(lib_path, quiet=False):
    lib = load(lib_path)
    failed = []
    for name, fn in CASES:
        try:
            fn(lib, World())
            if not quiet:
                print(f"ok   {name}")
        except Exception as error:  # noqa: BLE001 - any exception is a red case
            failed.append(name)
            if not quiet:
                print(f"FAIL {name}: {type(error).__name__}: {error}")
    return failed


def run_mutants(workdir):
    source = LIB.read_text(encoding="utf-8")
    problems = []
    for label, old, new, target in MUTANTS:
        if source.count(old) != 1:
            problems.append(f"mutant {label}: 原文出现 {source.count(old)} 次")
            continue
        path = Path(workdir) / "devflow_mutant.py"
        path.write_text(source.replace(old, new), encoding="utf-8")
        red = run_cases(path, quiet=True)
        hit = [name for name in red if name.startswith(target)]
        print(f"{'red ' if hit else 'MISS'} 变异「{label}」→ {len(red)} 个用例红：" + "；".join(red))
        if not hit:
            problems.append(f"mutant {label}: 目标用例「{target}」没有变红")
    return problems


def main():
    os.environ.update({"GITHUB_REPOSITORY": REPO, "DEVFLOW_RETRY_SLEEP": "0"})
    failed = run_cases(LIB)
    if failed:
        print(f"{len(failed)} 个用例失败", file=sys.stderr)
        return 1
    print(f"{len(CASES)} 个夹具用例全绿")
    if "--no-mutants" in sys.argv:
        return 0
    workdir = sys.argv[sys.argv.index("--workdir") + 1]
    problems = run_mutants(workdir)
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        return 1
    print(f"{len(MUTANTS)} 个变异各自让目标用例变红")
    return 0


if __name__ == "__main__":
    sys.exit(main())
