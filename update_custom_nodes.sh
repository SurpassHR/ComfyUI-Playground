#!/bin/bash
# 并行更新 custom_nodes 下所有有效的 git 仓库。
# 用法：./update_custom_nodes.sh [并行数]
# 并行数默认 8，也可通过 UPDATE_CUSTOM_NODES_JOBS 环境变量设置。
set -u
export GIT_TERMINAL_PROMPT=0

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
nodes_dir="$script_dir/custom_nodes"

case "${1:-}" in
    -h|--help)
        echo "用法：$0 [并行数]"
        echo "并行数默认 8，也可通过 UPDATE_CUSTOM_NODES_JOBS 环境变量设置。"
        exit 0
        ;;
esac

parallel_jobs="${1:-${UPDATE_CUSTOM_NODES_JOBS:-8}}"
case "$parallel_jobs" in
    ''|*[!0-9]*)
        echo "错误：并行数必须是正整数：$parallel_jobs"
        exit 1
        ;;
esac
if [ "$parallel_jobs" -lt 1 ]; then
    echo "错误：并行数必须大于 0：$parallel_jobs"
    exit 1
fi

if [ ! -d "$nodes_dir" ]; then
    echo "错误：找不到 custom_nodes 目录：$nodes_dir"
    exit 1
fi

tmp_dir="$(mktemp -d)" || {
    echo "错误：无法创建临时目录"
    exit 1
}
slots=()

cleanup() {
    trap - EXIT INT TERM
    if [ ${#slots[@]} -gt 0 ]; then
        for pid in "${slots[@]}"; do
            if [ -n "$pid" ]; then
                kill "$pid" 2>/dev/null || true
            fi
        done
        for pid in "${slots[@]}"; do
            if [ -n "$pid" ]; then
                wait "$pid" 2>/dev/null || true
            fi
        done
    fi
    rm -rf "$tmp_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

update_one() {
    local node_dir="$1"
    local index="$2"
    local result="$tmp_dir/$index.result"
    local name
    local repo_root
    local branch
    local upstream
    local before
    local after
    local pull_output
    local pull_status
    local reason
    local stashed=0

    name="$(basename "$node_dir")"

    if [ ! -e "$node_dir/.git" ]; then
        printf '[跳过] %s：不是 git 仓库\n' "$name"
        printf '%s\n' skipped > "$result"
        return 0
    fi

    # 损坏的 .git 可能让 git 把父目录当成仓库，必须确认仓库根目录就是节点目录
    repo_root="$(git -C "$node_dir" rev-parse --show-toplevel 2>/dev/null)" || {
        printf '[跳过] %s：不是有效的 git 仓库\n' "$name"
        printf '%s\n' skipped > "$result"
        return 0
    }
    if [ "$(cd "$repo_root" && pwd -P)" != "$(cd "$node_dir" && pwd -P)" ]; then
        printf '[跳过] %s：git 仓库根目录不是节点目录（%s）\n' "$name" "$repo_root"
        printf '%s\n' skipped > "$result"
        return 0
    fi

    if ! git -C "$node_dir" remote get-url origin >/dev/null 2>&1; then
        printf '[跳过] %s：没有 origin 远程\n' "$name"
        printf '%s\n' skipped > "$result"
        return 0
    fi

    branch="$(git -C "$node_dir" symbolic-ref --quiet --short HEAD 2>/dev/null)" || {
        printf '[跳过] %s：处于 detached HEAD 状态\n' "$name"
        printf '%s\n' skipped > "$result"
        return 0
    }

    upstream="$(git -C "$node_dir" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null)" || upstream=""

    if [ -n "$(git -C "$node_dir" status --porcelain --untracked-files=no)" ]; then
        if ! git -C "$node_dir" stash push --quiet -m "update_custom_nodes: $name" >/dev/null 2>&1; then
            printf '[失败] %s：无法暂存本地改动\n' "$name"
            printf '%s\n' failed > "$result"
            return 0
        fi
        stashed=1
    fi

    before="$(git -C "$node_dir" rev-parse --short HEAD 2>/dev/null)"
    if [ -n "$upstream" ]; then
        pull_output="$(git -C "$node_dir" pull --ff-only --no-rebase --quiet 2>&1)"
        pull_status=$?
    else
        pull_output="$(git -C "$node_dir" pull --ff-only --no-rebase --quiet origin "$branch" 2>&1)"
        pull_status=$?
    fi

    if [ "$pull_status" -ne 0 ]; then
        reason="$(printf '%s\n' "$pull_output" | sed -n '/^fatal:/{p;q;}')"
        if [ -z "$reason" ]; then
            reason="$(printf '%s\n' "$pull_output" | sed -n '1p')"
        fi
        if [ -n "$reason" ]; then
            printf '[失败] %s：git pull 失败（%s）\n' "$name" "$reason"
        else
            printf '[失败] %s：git pull 失败\n' "$name"
        fi
        printf '%s\n' failed > "$result"
    else
        after="$(git -C "$node_dir" rev-parse --short HEAD 2>/dev/null)"
        if [ "$before" = "$after" ]; then
            printf '[最新] %s（%s）\n' "$name" "$after"
            printf '%s\n' current > "$result"
        else
            printf '[更新] %s（%s -> %s）\n' "$name" "$before" "$after"
            printf '%s\n' updated > "$result"
        fi
    fi

    if [ "$stashed" -eq 1 ]; then
        if ! git -C "$node_dir" stash pop --quiet >/dev/null 2>&1; then
            printf '[警告] %s：本地改动未能自动恢复，stash 仍保留，请手动处理\n' "$name"
            printf '%s\n' failed > "$result"
        fi
    fi
}

node_dirs=()
for node_dir in "$nodes_dir"/*/; do
    [ -d "$node_dir" ] || continue
    node_dirs+=("$node_dir")
done

total=${#node_dirs[@]}
if [ "$total" -eq 0 ]; then
    echo "custom_nodes 下没有可处理的目录"
    exit 0
fi

if [ "$parallel_jobs" -gt "$total" ]; then
    parallel_jobs=$total
fi

echo "开始并行更新 $total 个目录（并发 $parallel_jobs，各仓库完成后立即输出状态）..."

for ((slot = 0; slot < parallel_jobs; slot++)); do
    slots[slot]=""
done

next_slot=0
for i in "${!node_dirs[@]}"; do
    slot=$next_slot
    if [ -n "${slots[$slot]}" ]; then
        wait "${slots[$slot]}" 2>/dev/null || true
    fi
    update_one "${node_dirs[$i]}" "$i" &
    slots[$slot]=$!
    next_slot=$(( (next_slot + 1) % parallel_jobs ))
done

for pid in "${slots[@]}"; do
    if [ -n "$pid" ]; then
        wait "$pid" 2>/dev/null || true
    fi
done
slots=()

updated=0
current=0
skipped=0
failed=0

for i in "${!node_dirs[@]}"; do
    name="$(basename "${node_dirs[$i]}")"
    if [ -f "$tmp_dir/$i.result" ]; then
        result="$(cat "$tmp_dir/$i.result")"
    else
        printf '[失败] %s：更新进程异常退出\n' "$name"
        result=failed
    fi

    case "$result" in
        updated) updated=$((updated + 1)) ;;
        current) current=$((current + 1)) ;;
        skipped) skipped=$((skipped + 1)) ;;
        *) failed=$((failed + 1)) ;;
    esac
done

echo
echo "完成：共 $total 个目录，更新 $updated 个，已是最新 $current 个，跳过 $skipped 个，失败 $failed 个。"

[ "$failed" -eq 0 ]
