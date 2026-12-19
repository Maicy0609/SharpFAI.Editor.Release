#!/usr/bin/env bash
# 同步上游（upstream）更新到本仓库（origin），并推送回【自己的仓库】。
# 推送后 GitHub Actions（.github/workflows/build.yml）会自动触发编译。
#
# 安全约束：本脚本只会向 ORIGIN_REMOTE（默认 origin，必须是你的仓库）推送，
# 绝不向上游仓库推送；检测到 origin 指向被禁止的仓库时直接拒绝执行。
#
# 用法：
#   bash scripts/sync-upstream.sh                # 合并 upstream/main → 本地 main → 推送 origin
#   bash scripts/sync-upstream.sh --dry-run      # 只查看将要发生什么，不改动仓库
#   bash scripts/sync-upstream.sh --no-ff        # 强制生成合并提交（保证每次都有提交触发 CI）
#   bash scripts/sync-upstream.sh --no-push      # 只在本地合并，不推送
#   bash scripts/sync-upstream.sh --rebase --allow-force   # 用变基代替合并（需要强推）
#   bash scripts/sync-upstream.sh --branch dev --upstream upstream
set -euo pipefail

UPSTREAM_REMOTE="upstream"
ORIGIN_REMOTE="origin"
BRANCH="main"
STRATEGY="merge"
NO_FF=0
DO_PUSH=1
ALLOW_FORCE=0
UPDATE_SUBMODULES=1
DRY_RUN=0
# 只允许向这些 GitHub 账号下的仓库推送（不区分大小写）。留空表示不限制。
# 换自己的其他账号或做本地测试时，可用环境变量覆盖，例如：
#   SYNC_UPSTREAM_ALLOWED_OWNERS="myaccount" bash scripts/sync-upstream.sh
ALLOWED_PUSH_OWNERS="${SYNC_UPSTREAM_ALLOWED_OWNERS-Maicy0609}"
# 明确禁止推送的仓库（上游仓库）。即使误配成 origin 也会被拦下。
FORBIDDEN_PUSH_REPOS="adofaiex/SharpFAI.Editor"

usage() {
    cat <<'EOF'
用法: sync-upstream.sh [选项]

  --branch <name>       要同步的分支（默认 main）
  --upstream <name>     上游远程名（默认 upstream）
  --origin <name>       本仓库远程名（默认 origin）
  --no-ff               合并时总是生成合并提交，即使可以快进
  --rebase              用 rebase 代替 merge（改写本地提交，推送需要 --allow-force）
  --allow-force         rebase 之后允许使用 --force-with-lease 推送
  --no-submodules       合并后不更新子模块
  --no-push             只在本地同步，不推送到本仓库
  --dry-run             只打印将要执行的操作，不修改仓库
  -h, --help            显示本帮助

安全约束：只会向 --origin 指定的远程推送；该远程必须属于
Maicy0609，且不能是上游仓库 adofaiex/SharpFAI.Editor。
EOF
}

log() { printf '[sync-upstream] %s\n' "$*"; }
die() { printf '[sync-upstream] 错误: %s\n' "$*" >&2; exit 1; }

# 只对会改动仓库状态的命令做 dry-run 保护；fetch / 查询类命令照常执行。
run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '[dry-run] %s\n' "$*"
        return 0
    fi
    "$@"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --branch) [ $# -ge 2 ] || die "--branch 需要参数"; BRANCH="$2"; shift 2 ;;
        --upstream) [ $# -ge 2 ] || die "--upstream 需要参数"; UPSTREAM_REMOTE="$2"; shift 2 ;;
        --origin) [ $# -ge 2 ] || die "--origin 需要参数"; ORIGIN_REMOTE="$2"; shift 2 ;;
        --no-ff) NO_FF=1; shift ;;
        --rebase) STRATEGY="rebase"; shift ;;
        --allow-force) ALLOW_FORCE=1; shift ;;
        --no-submodules) UPDATE_SUBMODULES=0; shift ;;
        --no-push) DO_PUSH=0; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知选项: $1（使用 --help 查看用法）" ;;
    esac
done

command -v git >/dev/null 2>&1 || die "未找到 git"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "当前目录不在 Git 仓库中"

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"
GIT_DIR="$(git rev-parse --git-dir)"

# 1. 仓库状态检查 ---------------------------------------------------------
for state in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do
    if [ -e "$GIT_DIR/$state" ]; then
        die "仓库存在未完成的合并/拣选操作，请先处理完再运行"
    fi
done
if [ -e "$GIT_DIR/rebase-merge" ] || [ -e "$GIT_DIR/rebase-apply" ]; then
    die "仓库存在未完成的 rebase，请先处理完再运行"
fi

CURRENT_BRANCH="$(git symbolic-ref --quiet --short HEAD || true)"
[ -n "$CURRENT_BRANCH" ] || die "当前处于分离 HEAD，请先 git switch $BRANCH"
[ "$CURRENT_BRANCH" = "$BRANCH" ] || die "当前分支是 $CURRENT_BRANCH，请先 git switch $BRANCH（或用 --branch 指定）"

# 不再自行预检「工作区是否干净」。
#
# 原因：本机同时装了多套 Git（PortableGit 2.55 与 C:\Program Files\Git 2.54），
# 共用同一个 .git/index。任何一方执行 status / update-index 都会重写索引，
# 导致另一方的 stat 缓存失效，500+ 文件被误报成「已修改」，预检因此反复误拦。
#
# 改由 Git 自身保护：merge / rebase 会在覆盖本地改动前直接中止（脚本随后回滚）。
# 这样既不会丢改动，也不会被 stat 缓存误伤。
log "工作区检查交由 Git 自身处理（合并会覆盖本地改动时 Git 会中止）"

git config user.email >/dev/null 2>&1 || die "未配置 git user.email，合并提交需要提交身份"
git config user.name >/dev/null 2>&1 || die "未配置 git user.name，合并提交需要提交身份"

# 2. 远程检查与拉取 -------------------------------------------------------
git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1 \
    || die "未配置远程 $UPSTREAM_REMOTE，可执行: git remote add $UPSTREAM_REMOTE <上游仓库地址>"
git remote get-url "$ORIGIN_REMOTE" >/dev/null 2>&1 \
    || die "未配置远程 $ORIGIN_REMOTE"

# 把各种形式的 Git 地址归一成 小写 owner/repo；无法解析时返回空串。
normalize_repo() {
    local url="$1" path
    path="${url%.git}"
    path="${path%/}"
    case "$path" in
        *github.com[:/]*) path="${path#*github.com}"; path="${path#:}"; path="${path#/}" ;;
    esac
    path="$(printf '%s' "$path" | tr '[:upper:]' '[:lower:]')"
    printf '%s' "$path"
}

# 推送目标护栏：绝不允许向上游仓库推送，只允许推送到自己的仓库。
# 拉取前和真正推送前都会调用一次，防止运行期间远程地址被改动。
assert_push_target_safe() {
    if [ "$ORIGIN_REMOTE" = "$UPSTREAM_REMOTE" ]; then
        die "--origin 与 --upstream 不能是同一个远程（$ORIGIN_REMOTE），拒绝执行以免推送到上游"
    fi

    local origin_url upstream_url origin_repo upstream_repo forbidden owner origin_owner owner_ok
    origin_url="$(git remote get-url "$ORIGIN_REMOTE")"
    upstream_url="$(git remote get-url "$UPSTREAM_REMOTE")"
    origin_repo="$(normalize_repo "$origin_url")"
    upstream_repo="$(normalize_repo "$upstream_url")"

    if [ -n "$origin_repo" ] && [ "$origin_repo" = "$upstream_repo" ]; then
        die "origin 与 upstream 指向同一个仓库 $origin_repo，拒绝执行以免向上游推送"
    fi

    for forbidden in $FORBIDDEN_PUSH_REPOS; do
        if [ -n "$origin_repo" ] && [ "$origin_repo" = "$(printf '%s' "$forbidden" | tr '[:upper:]' '[:lower:]')" ]; then
            die "origin 指向被禁止推送的仓库 $origin_repo（上游仓库），已拒绝执行"
        fi
    done

    if [ -n "$ALLOWED_PUSH_OWNERS" ]; then
        origin_owner="${origin_repo%%/*}"
        owner_ok=0
        for owner in $ALLOWED_PUSH_OWNERS; do
            if [ "$origin_owner" = "$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')" ]; then
                owner_ok=1
                break
            fi
        done
        if [ "$owner_ok" -ne 1 ]; then
            die "origin 属于 $origin_owner，不在允许推送的账号列表（$ALLOWED_PUSH_OWNERS）内，已拒绝执行"
        fi
    fi
}

assert_push_target_safe

ORIGIN_URL="$(git remote get-url "$ORIGIN_REMOTE")"
UPSTREAM_URL="$(git remote get-url "$UPSTREAM_REMOTE")"

log "上游（只读，不会推送）: $UPSTREAM_URL"
log "本仓库（唯一推送目标）: $ORIGIN_URL"

log "拉取 $UPSTREAM_REMOTE 与 $ORIGIN_REMOTE …"
git fetch --prune "$UPSTREAM_REMOTE"
git fetch --prune "$ORIGIN_REMOTE"

UPSTREAM_REF="$UPSTREAM_REMOTE/$BRANCH"
ORIGIN_REF="$ORIGIN_REMOTE/$BRANCH"
git rev-parse --verify --quiet "$UPSTREAM_REF" >/dev/null \
    || die "上游没有分支 $UPSTREAM_REF"

# 本仓库有本地没有的提交时直接拒绝，避免推送被拒或误覆盖别人的提交。
if git rev-parse --verify --quiet "$ORIGIN_REF" >/dev/null; then
    ORIGIN_AHEAD="$(git rev-list --count "HEAD..$ORIGIN_REF")"
    if [ "$ORIGIN_AHEAD" -gt 0 ]; then
        die "$ORIGIN_REF 有 $ORIGIN_AHEAD 个本地没有的提交，请先 git pull 处理后再同步"
    fi
fi

# 3. 判断是否需要同步 -----------------------------------------------------
BEHIND="$(git rev-list --count "HEAD..$UPSTREAM_REF")"
AHEAD="$(git rev-list --count "$UPSTREAM_REF..HEAD")"
log "相对上游: 落后 $BEHIND 个提交，领先 $AHEAD 个本地提交"

LOCAL_UNPUSHED=0
if git rev-parse --verify --quiet "$ORIGIN_REF" >/dev/null; then
    LOCAL_UNPUSHED="$(git rev-list --count "$ORIGIN_REF..HEAD")"
else
    LOCAL_UNPUSHED="$(git rev-list --count "$UPSTREAM_REF..HEAD")"
fi

if [ "$BEHIND" -eq 0 ] && { [ "$DO_PUSH" -eq 0 ] || [ "$LOCAL_UNPUSHED" -eq 0 ]; }; then
    log "已是最新，无需同步。"
    exit 0
fi

if [ "$BEHIND" -gt 0 ]; then
    log "上游新增提交："
    git log --oneline --no-decorate -n 20 "HEAD..$UPSTREAM_REF" | sed 's/^/  /'

    if [ "$STRATEGY" = "rebase" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '[dry-run] git rebase %s\n' "$UPSTREAM_REF"
        elif ! git rebase "$UPSTREAM_REF"; then
            git rebase --abort || true
            die "rebase 出现冲突，已回滚到同步前的状态；请手动 rebase 并解决冲突"
        fi
    else
        UPSTREAM_TIP="$(git rev-parse --short "$UPSTREAM_REF")"
        MERGE_MESSAGE="chore(sync): merge $UPSTREAM_REF into $BRANCH (upstream $UPSTREAM_TIP)"
        MERGE_ARGS=(merge --no-edit -m "$MERGE_MESSAGE")
        if [ "$NO_FF" -eq 1 ]; then
            MERGE_ARGS+=(--no-ff)
        fi
        MERGE_ARGS+=("$UPSTREAM_REF")
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '[dry-run] git %s\n' "${MERGE_ARGS[*]}"
        elif ! git "${MERGE_ARGS[@]}"; then
            git merge --abort || true
            die "合并出现冲突，已回滚到同步前的状态；请手动 merge 并解决冲突"
        fi
    fi

    if [ "$UPDATE_SUBMODULES" -eq 1 ]; then
        log "更新子模块 …"
        run git submodule sync --recursive
        run git submodule update --init --recursive
    fi
fi

# 4. 推送回本仓库，触发 GitHub Actions ------------------------------------
if [ "$DO_PUSH" -eq 0 ]; then
    log "已按 --no-push 跳过推送；本地当前提交："
    git log --oneline -n 1
    exit 0
fi

# 推送前再次校验目标，防止运行期间远程地址被改动。
assert_push_target_safe

if [ "$STRATEGY" = "rebase" ]; then
    if [ "$ALLOW_FORCE" -eq 1 ]; then
        log "rebase 改写了历史，使用 --force-with-lease 推送 …"
        run git push --force-with-lease "$ORIGIN_REMOTE" "$BRANCH"
    else
        die "rebase 后推送需要 --allow-force（会改写本仓库分支历史），确认后再执行"
    fi
else
    log "推送到 $ORIGIN_REMOTE/$BRANCH …"
    run git push "$ORIGIN_REMOTE" "$BRANCH"
fi

log "完成。GitHub Actions 会在推送后自动编译："
log "  $(git remote get-url "$ORIGIN_REMOTE" | sed -e 's#\.git$##' -e 's#^git@github.com:#https://github.com/#')/actions"
log "当前提交：$(git log --oneline -n 1)"
