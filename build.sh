#!/usr/bin/env bash
# Xiaomi cannon / cannong (MT6853T) — LineageOS 21 一键构建
#
#   ./build.sh doctor   环境体检
#   ./build.sh init     repo init + 安装 local_manifests
#   ./build.sh sync     repo sync
#   ./build.sh check    校验各项目是否仍是浅克隆
#   ./build.sh repair   删除退化项目的记录后单项目重拉
#   ./build.sh apply    只重放构建期补丁（幂等）
#   ./build.sh build    lunch + m bacon
#   ./build.sh all      init + sync + apply 补丁 + build（A14 / LineageOS 21，默认）
#   ./build.sh a14      同 all（A14，显式别名）
#   ./build.sh a15      A15 专用：init + sync + apply 补丁 + build（LineageOS 22.2）
#   ./build.sh a16      A16 专用：init + sync + apply 补丁 + build（LineageOS 23.2 / Android 16）
#   ./build.sh a17      A17 专用：init + sync + apply 补丁 + build（LineageOS 24.0 / Android 17）
#
# A17 推荐走 ./build-a17.sh（锁定清单模式，默认 PROFILE=a17 CANNON_VARIANT=userdebug，
# 用 manifests/a17-pinned-*.xml 的全 SHA 清单 init，保证每次 sync 出的树一致）。
#
# 【2026-10-31】A14 也改为「上游 LineageOS/AOSP + build-time 补丁」：
#   原 top-android/android_* 快照仓已删，A14 现在与 A15/A16 同一套 apply 机制
#   （local_manifests/cannon.xml 只覆盖自有仓，其余走上游 + apply_a14 补丁）。
# 也可用环境变量覆盖：PROFILE=a15 ./build.sh all
#
set -euo pipefail

ROM_DIR="${ROM_DIR:-/cannon/rom}"
OUT_DIR="${OUT_DIR:-/cannon/out}"
LOG="${LOG:-/cannon/build.log}"
CCACHE_DIR="${CCACHE_DIR:-/cannon/ccache}"
JOBS="${JOBS:-$(nproc)}"                # 默认取系统最大线程数；内存不足时用 JOBS=N 覆盖
# 固定内核版本串里的 #N（scripts/mkcompile_h 在未设置时会读 .version 自增）。
# 注意：固定后无法再用 #N 区分构建，只能看 uname 里的编译时间戳。
export KBUILD_BUILD_VERSION="${KBUILD_BUILD_VERSION:-1}"
LUNCH_TARGET="${LUNCH_TARGET:-lineage_cannon-ap2a-userdebug}"
MANIFEST_URL="${MANIFEST_URL:-https://github.com/LineageOS/android.git}"
MANIFEST_BRANCH="${MANIFEST_BRANCH:-lineage-21.0}"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

# ---- local_manifests 与补丁开关（A14 默认 = 上游 + patch）----
LOCAL_MANIFEST_NAME="${LOCAL_MANIFEST_NAME:-cannon.xml}"
APPLY_PATCHES="${APPLY_PATCHES:-1}"                       # A14 也走 build-time 补丁（原快照仓已删）
# 非空 = 锁定清单模式：cmd_init 不再装 local_manifests + 跟分支，而是用
# `repo manifest -r` 导出的全 SHA 清单（见 manifests/ 与 build-a17.sh）。
# 取值：绝对路径 / 相对本仓的路径 / "latest"（manifests/ 下最新的 .xml）。
PINNED_MANIFEST="${PINNED_MANIFEST:-}"
# ---- 按 profile 选择的辅助变量（A14 默认值见下；a15/a16 profile 覆盖）----
LUNCH_ARGS=()          # 非空时 cmd_build 用多参 lunch（A16 需三参：product release variant）
APPLY_SCRIPT="$SRC_DIR/scripts/apply_a14_cannon_patches.sh"   # A14 默认补丁脚本
PATCH_SUBDIR="a14_orphan"                                     # repro/patches/<PATCH_SUBDIR>（a14_orphan/a15/a16）

# ---- A15 profile（LineageOS 22.2 / Android 15）----
# 仅在选中 a15 子命令、或有 top-android 已建好 lineage-22.2-cannon 分支时使用。
# 目标：lunch lineage_cannon-bp1a-user，local_manifests 用 cannon-22.2.xml，
#       编译前重放 A15 构建期补丁（幂等：仓库里已提交的改动会自动跳过）。
apply_a15_profile() {
    MANIFEST_BRANCH="lineage-22.2"
    LUNCH_TARGET="lineage_cannon-bp1a-user"
    LOCAL_MANIFEST_NAME="cannon-22.2.xml"
    APPLY_PATCHES="1"
    APPLY_SCRIPT="$SRC_DIR/scripts/apply_a15_cannon_patches.sh"
    PATCH_SUBDIR="a15"
}
[ "${PROFILE:-}" = "a15" ] && apply_a15_profile

# ---- A16 profile（LineageOS 23.2 / Android 16，release=bp4a）----
# 关键差异：A16 的 lunch 需三参（product release variant）。
# 目标：lunch lineage_cannon bp4a user（发布变体），local_manifests 用 cannon-a16.xml
#       （5 自有仓 lineage-23.2-cannon 双轨 + 上游 + build-time 补丁），
#       编译前重放 A16 构建期补丁（apply_a16，幂等）。
# 变体默认 user（正式发布）；调试期可 CANNON_VARIANT=userdebug ./build.sh a16 覆盖。
apply_a16_profile() {
    MANIFEST_BRANCH="lineage-23.2"
    local variant="${CANNON_VARIANT:-user}"
    LUNCH_TARGET="lineage_cannon-bp4a-${variant}"   # 仅用于显示/兼容旧逻辑
    LUNCH_ARGS=(lineage_cannon bp4a "$variant")     # A16 三参：product release variant
    LOCAL_MANIFEST_NAME="cannon-a16.xml"
    APPLY_PATCHES="1"
    APPLY_SCRIPT="$SRC_DIR/scripts/apply_a16_cannon_patches.sh"
    PATCH_SUBDIR="a16"
}
[ "${PROFILE:-}" = "a16" ] && apply_a16_profile

# ---- A17 profile（LineageOS 24.0 / Android 17）----
# 目标：lunch lineage_cannon <release> userdebug（调试变体，默认），local_manifests 用 cannon-a17.xml
#       （全 fork 单轨，2026-11-11 起：所有修复已 commit 到 top-android 各仓的 cannon-a17 分支，
#         repo sync 后代码自带修复，不再 build-time apply。repro/patches/a17 只作归档。）
# A17 的 lunch release 代号 = cp2a（2026-11-05 实测：本树 vendor/lineage/release/
# release_config_map.mk 只声明了 cp2a；A16 是 bp4a）。可用 CANNON_RELEASE=<code> 覆盖。
apply_a17_profile() {
    MANIFEST_BRANCH="lineage-24.0"
    local variant="${CANNON_VARIANT:-userdebug}"
    local release="${CANNON_RELEASE:-cp2a}"
    LUNCH_TARGET="lineage_cannon-${release}-${variant}"   # 仅用于显示/兼容旧逻辑
    LUNCH_ARGS=(lineage_cannon "$release" "$variant")     # A17 三参：product release variant
    LOCAL_MANIFEST_NAME="cannon-a17.xml"
    APPLY_PATCHES="0"
    APPLY_SCRIPT="$SRC_DIR/scripts/apply_a17_cannon_patches.sh"
    PATCH_SUBDIR="a17"
}
[ "${PROFILE:-}" = "a17" ] && apply_a17_profile

c_red()  { printf '\033[31m%s\033[0m\n' "$*"; }
c_grn()  { printf '\033[32m%s\033[0m\n' "$*"; }
c_ylw()  { printf '\033[33m%s\033[0m\n' "$*"; }
step()   { printf '\n\033[36m==> %s\033[0m\n' "$*"; }
die()    { c_red "错误: $*"; exit 1; }

# repo 在非交互 shell 里通常不在 PATH，优先用工作区自带的
repo_bin() {
    if [ -x "$ROM_DIR/.repo/repo/repo" ]; then
        echo "python3 $ROM_DIR/.repo/repo/repo"
    elif command -v repo >/dev/null 2>&1; then
        echo "repo"
    else
        die "找不到 repo，先装: mkdir -p ~/bin && curl -o ~/bin/repo https://storage.googleapis.com/git-repo-downloads/repo && chmod a+x ~/bin/repo"
    fi
}

# 宿主依赖：缺什么装什么。ccache 缺失会让 USE_CCACHE=1 静默失效（全量编译），
# git-lfs 缺失会让 repo init --git-lfs 拉不到 LFS 文件，所以统一在 sync/init 前补齐，
# 并把 ccache 缓存目录建好。
ensure_host_deps() {
    local pkgs=()
    command -v git-lfs >/dev/null 2>&1 || pkgs+=(git-lfs)
    command -v ccache  >/dev/null 2>&1 || pkgs+=(ccache)
    if [ "${#pkgs[@]}" -gt 0 ]; then
        step "安装缺失的宿主依赖: ${pkgs[*]}"
        if [ "$(id -u)" = "0" ]; then
            DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" >/dev/null 2>&1 \
                && c_grn "已安装: ${pkgs[*]}" \
                || c_ylw "安装失败: ${pkgs[*]}（继续执行，可能影响编译速度/完整性）"
        else
            c_ylw "非 root，跳过安装；请手动执行: sudo apt install -y ${pkgs[*]}"
        fi
    fi
    mkdir -p "$CCACHE_DIR" 2>/dev/null || true
    if [ -w "$CCACHE_DIR" ]; then
        c_grn "ccache 目录就绪: $CCACHE_DIR"
    else
        c_ylw "ccache 目录 $CCACHE_DIR 不可写 —— 本次编译可能无缓存"
    fi
    return 0
}

cmd_doctor() {
    step "环境体检"
    local ok=1

    command -v git    >/dev/null || { c_red "缺 git"; ok=0; }
    command -v ccache >/dev/null || { c_ylw "缺 ccache —— 会全量编译"; ok=0; }
    command -v python3 >/dev/null || { c_red "缺 python3"; ok=0; }
    [ -e /usr/bin/python ] || c_ylw "/usr/bin/python 不存在（A14 某些脚本还要它）"

    if command -v ccache >/dev/null; then
        echo "ccache: $(command -v ccache)"
        CCACHE_DIR="$CCACHE_DIR" ccache -s 2>/dev/null | sed -n '1,8p' || true
    fi

    local mem_gb swap_gb
    mem_gb=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 / 1024 ))
    swap_gb=$(( $(awk '/SwapTotal/{print $2}' /proc/meminfo) / 1024 / 1024 ))
    echo "内存: ${mem_gb}G  交换: ${swap_gb}G"
    [ $((mem_gb + swap_gb)) -lt 40 ] && c_ylw "内存+交换 < 40G，-j8 bacon 可能仍会 OOM"

    df -h "$(dirname "$OUT_DIR")" | tail -1 | awk '{print "磁盘: 已用 "$3" 可用 "$4}'

    if [ -f "$ROM_DIR/vendor/lineage-priv/keys/keys.mk" ]; then
        c_grn "签名密钥: vendor/lineage-priv/keys 已就位"
        grep -m1 'PRODUCT_DEFAULT_DEV_CERTIFICATE' "$ROM_DIR/vendor/lineage-priv/keys/keys.mk" || true
    else
        c_ylw "签名密钥缺失 —— 会退回 AOSP testkey（ro.build.tags=test-keys）"
    fi

    [ "$ok" = 1 ] && c_grn "基本可用" || c_ylw "有缺项，见上面"
}

cmd_init() {
    ensure_host_deps
    if [ -n "${PINNED_MANIFEST:-}" ]; then
        cmd_init_pinned
        return 0
    fi
    step "repo init → $ROM_DIR ($MANIFEST_BRANCH)"
    mkdir -p "$ROM_DIR"
    cd "$ROM_DIR"
    $(repo_bin) init -u "$MANIFEST_URL" -b "$MANIFEST_BRANCH" \
        --git-lfs --depth=1 -g default,-notdefault,-infra --no-clone-bundle

    step "安装 local_manifests/$LOCAL_MANIFEST_NAME → .repo/local_manifests/cannon.xml"
    mkdir -p .repo/local_manifests
    [ -f "$SRC_DIR/local_manifests/$LOCAL_MANIFEST_NAME" ] || die "缺 local_manifests/$LOCAL_MANIFEST_NAME"
    cp "$SRC_DIR/local_manifests/$LOCAL_MANIFEST_NAME" .repo/local_manifests/cannon.xml
    c_grn "已写入 .repo/local_manifests/cannon.xml（源=$LOCAL_MANIFEST_NAME）"
}

# 锁定清单 init：每个 project 都钉在 40 位 SHA 上，sync 出来的树与导出当天完全一致。
# 注意两点（与分支模式的区别）：
#   1) 同样用 --depth=1：repo 对 SHA revision 是直接 `git fetch --depth=1 <url> <sha>`，
#      GitHub 支持按 SHA 浅取（2026-11-10 实测：system/bpf 钉 1787201，3 秒取到，
#      本地只有 1 条提交 + .git/shallow）。所以浅克隆不影响锁定，克隆速度也保住。
#      代价：本地没有历史，要看旧提交得 `git fetch --unshallow`。
#   2) 锁定清单本身已经包含 local_manifests 的内容（repo manifest -r 是合并后的结果），
#      所以要把 .repo/local_manifests 挪开，否则同一 project 定义两次。
cmd_init_pinned() {
    local pm="$PINNED_MANIFEST"
    case "$pm" in
        /*)     ;;
        latest) pm="$(ls -1t "$SRC_DIR"/manifests/*.xml 2>/dev/null | head -1 || true)"
                [ -n "$pm" ] || die "manifests/ 下没有锁定清单（先 repo manifest -r -o ...）" ;;
        *)      pm="$SRC_DIR/$pm" ;;
    esac
    [ -f "$pm" ] || die "找不到锁定清单: $pm"
    local name; name="$(basename "$pm")"

    step "repo init → $ROM_DIR（先建 .repo，分支 $MANIFEST_BRANCH）"
    mkdir -p "$ROM_DIR"
    cd "$ROM_DIR"
    $(repo_bin) init -u "$MANIFEST_URL" -b "$MANIFEST_BRANCH" \
        --git-lfs --depth=1 -g default,-notdefault,-infra --no-clone-bundle

    step "切换到锁定清单 $name"
    mkdir -p .repo/manifests
    cp "$pm" ".repo/manifests/$name"

    # 私有签名 keys 仓默认走 https（local manifest 覆盖了 pinned 的 top-ssh），
    # 需要 gh 的 credential helper；没有 keys 也能编，只是退回 testkey。
    if [ ! -e "$ROM_DIR/vendor/lineage-priv/keys/keys.mk" ] && ! command -v gh >/dev/null 2>&1; then
        c_ylw "未装 gh：keys 私有仓 https 拉取可能认证失败（或配 SSH key / 接受 testkey）"
    fi

    # 新环境的关键一步：pinned 清单里 23 个 fork 仓仍是上游 SHA，必须靠 local manifest
    # 覆盖到 top-android:cannon-a17。缺了它 sync 出来就是裸上游，且 A17 已关闭 apply，
    # 编出的包会缺全部修复。
    step "安装 local_manifests/$LOCAL_MANIFEST_NAME（全 fork 单轨）"
    mkdir -p .repo/local_manifests
    [ -f "$SRC_DIR/local_manifests/$LOCAL_MANIFEST_NAME" ] || die "缺 local_manifests/$LOCAL_MANIFEST_NAME"
    cp "$SRC_DIR/local_manifests/$LOCAL_MANIFEST_NAME" ".repo/local_manifests/$LOCAL_MANIFEST_NAME"
    c_grn "已写入 .repo/local_manifests/$LOCAL_MANIFEST_NAME（23 仓指向 top-android cannon-a17）"

    if [ -d .repo/local_manifests ]; then
        # 全 fork 单轨（2026-11-11 起）：cannon-a17.xml 必须保留——它把 26 个 project 指到
        # top-android 各仓的 cannon-a17 分支，pinned manifest 里这些 project 仍是上游 SHA；
        # 其余旧 local manifest 移到备份目录，避免同一 path 重复定义。
        local bak=".repo/local_manifests.bak.$(date +%Y%m%d%H%M%S)"
        mkdir -p "$bak"
        local kept=0
        for f in .repo/local_manifests/*; do
            [ -e "$f" ] || continue
            case "$(basename "$f")" in
                cannon-a17.xml|cannon.xml) kept=1; continue ;;
            esac
            mv "$f" "$bak"/
        done
        if [ "$kept" = 1 ]; then
            c_grn "已保留 .repo/local_manifests 中的 cannon-a17.xml（全 fork 单轨）"
        else
            c_ylw "cannon-a17.xml 未就位 —— fork 单轨不会生效"
        fi
        c_ylw "其余 local manifest 已移到 $bak（锁定清单已含自有仓，避免重复 project）"
    fi
    $(repo_bin) init -m "$name"
    c_grn "已切到锁定清单: $name（全 SHA，不再跟分支）"
}

cmd_sync() {
    [ -d "$ROM_DIR/.repo" ] || die "$ROM_DIR 不是 repo 工作区，先跑 ./build.sh init"
    ensure_host_deps
    check_googlesource_auth
    # 硬门槛：repo sync 带 --force-remove-dirty，未提交且未归档进补丁的改动会被抹掉。
    # 历史上 Connectivity 漏归档 7 个文件（BpfUtils.h 等），导致每次全量包都卡开机动画。
    if [ "${CANNON_SKIP_PATCH_CHECK:-0}" != "1" ] && [ "${APPLY_PATCHES:-1}" = "1" ]; then
        step "sync 前补丁覆盖自检（漏归档改动会被 --force-remove-dirty 抹掉）"
        CANNON_PATCH_SUBDIR="${PATCH_SUBDIR:-a17}" \
            bash "$SRC_DIR/scripts/check_patch_coverage.sh" "$ROM_DIR" \
            || die "补丁覆盖自检未通过：先把上面 [阻断] 的改动导出进 repro/patches/${PATCH_SUBDIR:-a17}；确认要跳过设 CANNON_SKIP_PATCH_CHECK=1"
    fi
    step "repo sync（首次约 60-80G，浅克隆守卫开启）"
    cmd_check
    sync_with_guard
    cmd_check

    if [ -f vendor/lineage-priv/keys/keys.mk ]; then
        c_grn "签名密钥已同步"
    else
        c_ylw "vendor/lineage-priv/keys 没拉到（private 仓库，检查 ssh key 和 org 权限）"
    fi
}

# googlesource 的 shared_anonymous 配额是短时按 IP 限流，匿名拉 AOSP 很容易 429；
# 配了实名 cookie 就走账号配额。没有只提醒，不阻断。
check_googlesource_auth() {
    local cf
    cf="$(git config --global --get http.cookiefile 2>/dev/null || true)"
    if [ -n "$cf" ] && [ -f "$cf" ] && grep -q "android\.googlesource\.com" "$cf" 2>/dev/null; then
        return 0
    fi
    c_ylw "================================================================"
    c_ylw " 未配置 googlesource 实名 cookie —— 匿名配额很容易 429，sync 会反复中断"
    c_ylw " 去 https://android.googlesource.com/new-password 复制脚本执行，或手动："
    c_ylw "   git config --global http.cookiefile ~/.gitcookies"
    c_ylw " 继续执行 sync（会慢，遇到 429 自动退避重试）"
    c_ylw "================================================================"
    return 0
}

# ---- 浅克隆守卫 ----
# 退化机制：repo 对「已有 gitdir 但没有 .git/shallow」的项目会主动去掉 --depth
# （project.py: not is_new and not _HasShallow() → depth=None），于是拉全量历史。
# 中断（429/EOF/被 kill）恰好会留下这种状态，所以必须在两个时机拦：
#   1) fetch 进行中：扫 /proc 里不带 --depth 的 git fetch；
#   2) fetch 完成后：无 shallow 且 HEAD 可解析。
_sync_find_degraded() {
    local g settle="${1:-60}"
    while IFS= read -r g; do
        [ -f "$g/shallow" ] && continue
        [ -d "$g" ] || continue
        git --git-dir="$g" rev-parse -q --verify HEAD >/dev/null 2>&1 || continue
        if [ "$settle" = 0 ] ||
            [ -z "$(find "$g" -maxdepth 2 -newermt "-${settle} seconds" -print -quit 2>/dev/null)" ]; then
            printf '%s\n' "$g"
        fi
    done < <(find "$ROM_DIR/.repo/projects" -name '*.git' -type d 2>/dev/null)
}

_sync_find_live_degraded() {
    local p f t cmd pack
    for p in /proc/[0-9]*; do
        cmd=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null) || continue
        case "$cmd" in *"git fetch"*) ;; *) continue ;; esac
        case "$cmd" in *"--depth"*) continue ;; esac
        pack=""
        for f in "$p"/fd/*; do
            t=$(readlink "$f" 2>/dev/null) || continue
            case "$t" in
                "$ROM_DIR"/.repo/project-objects/*/objects/pack/tmp_pack*) pack="$t"; break ;;
            esac
        done
        [ -n "$pack" ] || continue
        printf '%s %s\n' "${p#/proc/}" "$pack"
    done
}

_sync_kill_orphan_git() {
    local p f t pid n=0
    for p in /proc/[0-9]*; do
        for f in "$p"/fd/*; do
            t=$(readlink "$f" 2>/dev/null) || continue
            case "$t" in
                "$ROM_DIR"/*deleted*)
                    pid=${p#/proc/}
                    kill -9 "$pid" 2>/dev/null && n=$((n + 1))
                    break ;;
            esac
        done
    done
    [ "$n" -gt 0 ] && c_ylw "清理孤儿 git 进程 $n 个（释放已删除的 tmp pack）"
    return 0
}

_sync_cleanup_degraded() {
    local g path name
    while IFS= read -r g; do
        [ -n "$g" ] || continue
        path="${g#"$ROM_DIR"/.repo/projects/}"
        path="${path%.git}"
        name="$(git --git-dir="$g" config --get-regexp '^remote\..*\.projectname$' 2>/dev/null |
            head -1 | awk '{print $2}')"
        c_ylw "清理退化项目: $path (${name:-unknown})"
        rm -rf "$g"
        [ -n "$name" ] && rm -rf "$ROM_DIR/.repo/project-objects/$name.git"
        rm -rf "$ROM_DIR/$path"
    done
}

_sync_cleanup_partials() {
    local g path name n=0
    while IFS= read -r g; do
        [ -f "$g/shallow" ] && continue
        git --git-dir="$g" rev-parse -q --verify HEAD >/dev/null 2>&1 && continue
        path="${g#"$ROM_DIR"/.repo/projects/}"
        path="${path%.git}"
        name="$(git --git-dir="$g" config --get-regexp '^remote\..*\.projectname$' 2>/dev/null |
            head -1 | awk '{print $2}')"
        rm -rf "$g"
        [ -n "$name" ] && rm -rf "$ROM_DIR/.repo/project-objects/$name.git"
        rm -rf "$ROM_DIR/$path"
        n=$((n + 1))
    done < <(find "$ROM_DIR/.repo/projects" -name '*.git' -type d 2>/dev/null)
    [ "$n" -gt 0 ] && c_ylw "清理半截项目 $n 个（强制下次按 depth=1 重取）"
    return 0
}

# 工作树和 index 不一致时（checkout 报 untracked/覆盖），直接把工作树删掉重检出；
# gitdir 保留，repo 会重新 checkout，不用重下。
_sync_fix_bad_worktrees() {
    local since="$1" p n=0
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        [ -e "$ROM_DIR/$p" ] || continue
        c_ylw "重置工作树: $p"
        rm -rf "${ROM_DIR:?}/$p"
        n=$((n + 1))
    done < <(tail -c +"$since" "$LOG" 2>/dev/null | tr '\r' '\n' |
        sed -n 's/^error: \(.*\)\/: .*checkout .*/\1/p' | sort -u)
    [ "$n" -gt 0 ] && c_ylw "共重置 $n 个工作树"
    return 0
}

# 伪 tty 跑一轮 repo sync，日志实时追加到 $LOG；监控退化，发现就整组杀掉重来。
sync_with_guard() {
    local args pid killed bad live hit log_off fails=0 wait_s
    local -A repeat=()
    local max_attempts="${SYNC_MAX_ATTEMPTS:-50}"
    args="-d -c --force-sync --force-remove-dirty --no-tags --no-clone-bundle \
-j${SYNC_JOBS:-$(nproc)} --retry-fetches=6 --optimized-fetch --prune"
    mkdir -p "$(dirname "$LOG")"

    local attempt=0
    while [ "$attempt" -lt "$max_attempts" ]; do
        attempt=$((attempt + 1))
        printf '\n[guard] ======== sync 第 %d 次 %s ========\n' "$attempt" "$(date -Is)" >>"$LOG"
        log_off=$(( $(stat -c%s "$LOG" 2>/dev/null || echo 0) + 1 ))

        # 起 sync 前没有 fetch 在跑，此时无 shallow 的既有项目必然是退化项
        bad="$(_sync_find_degraded 0)"
        [ -n "$bad" ] && { c_ylw "sync 前清理已有退化项目"; printf '%s\n' "$bad" | _sync_cleanup_degraded; }
        _sync_cleanup_partials

        setsid script -qef -a -c "cd '$ROM_DIR' && exec $(repo_bin) sync $args" \
            "$LOG" >/dev/null 2>&1 </dev/null &
        pid=$!
        killed=0

        while kill -0 "$pid" 2>/dev/null; do
            sleep "${SYNC_SCAN_INTERVAL:-10}"
            kill -0 "$pid" 2>/dev/null || break

            live="$(_sync_find_live_degraded)"
            if [ -n "$live" ]; then
                c_ylw "!! 发现正在进行的全量 fetch（无 --depth），立即中断"
                printf '%s\n' "$live" | while IFS= read -r l; do c_ylw "   $l"; done
                kill -TERM -- "-$pid" 2>/dev/null || true
                sleep 5
                kill -KILL -- "-$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
                _sync_kill_orphan_git
                _sync_cleanup_partials
                killed=1
                break
            fi

            bad="$(_sync_find_degraded)"
            [ -n "$bad" ] || continue

            hit=""
            while IFS= read -r l; do
                [ -n "$l" ] || continue
                repeat[$l]=$(( ${repeat[$l]:-0} + 1 ))
                if [ "${repeat[$l]}" -gt 3 ]; then
                    c_ylw "跳过反复退化项目（第 ${repeat[$l]} 次）: ${l#"$ROM_DIR"/}"
                    continue
                fi
                hit+="$l"$'\n'
            done <<< "$bad"
            if [ -z "${hit//[$'\n']/}" ]; then
                c_ylw "本轮退化项目都是反复项，不 kill，等 sync 自己收尾"
                continue
            fi

            c_ylw "!! 检测到全量克隆回退，立即中断 sync"
            while IFS= read -r l; do
                [ -n "$l" ] && c_ylw "   退化: ${l#"$ROM_DIR"/}"
            done <<< "$hit"
            kill -TERM -- "-$pid" 2>/dev/null || true
            sleep 5
            kill -KILL -- "-$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            printf '%s' "$hit" | _sync_cleanup_degraded
            _sync_kill_orphan_git
            _sync_cleanup_partials
            killed=1
            break
        done

        if [ "$killed" = 1 ]; then
            c_ylw "已清理，重新浅克隆（attempt $((attempt + 1))）"
            continue
        fi

        local rc=0
        wait "$pid" || rc=$?
        if [ "$rc" -eq 0 ]; then
            c_grn "sync 完成（attempt $attempt）"
            return 0
        fi

        c_ylw "sync 退出码 $rc（429/网络等），清理后重试"
        bad="$(_sync_find_degraded)"
        [ -n "$bad" ] && printf '%s\n' "$bad" | _sync_cleanup_degraded
        _sync_kill_orphan_git
        _sync_cleanup_partials
        _sync_fix_bad_worktrees "$log_off"
        fails=$((fails + 1))
        wait_s=$((60 * (1 << (fails - 1))))
        [ "$wait_s" -gt 300 ] && wait_s=300
        c_ylw "第 $fails 次失败，等待 ${wait_s}s 后重试"
        sleep "$wait_s"
    done
    die "sync 连续失败 $max_attempts 次，放弃；看 $LOG"
}

# 浅克隆完整性校验：repo 的 fetch 被中断（early EOF）后，项目会丢失 `.git/shallow`，
# 之后任何一次 sync 都会把它当成普通项目拉完整历史（prebuilts/sdk 从 1 个 commit /
# 1.8G 涨到 20582 个 commit / 17.4G）。sync 前后各跑一次 check。
cmd_check() {
    cd "$ROM_DIR"
    [ -d .repo ] || die "不是 repo 工作区：$ROM_DIR"
    local total=0 missing=0
    while IFS= read -r gitdir; do
        total=$((total + 1))
        if [ ! -f "$gitdir/shallow" ]; then
            echo "MISSING: $gitdir"
            missing=$((missing + 1))
        fi
    done < <(find .repo/projects -name '*.git' -type d)
    echo "projects=$total missing=$missing"
    if [ "$missing" -ne 0 ]; then
        die "有项目退化成了完整历史：运行 ./build.sh repair"
    fi
}

# 对退化的项目删掉三处记录（gitdir / project-objects / 工作树），再单项目重拉，
# 让 repo 把它当成全新项目，从而重新遵守 --depth=1。
cmd_repair() {
    cd "$ROM_DIR"
    [ -d .repo ] || die "不是 repo 工作区：$ROM_DIR"
    local broken=()
    while IFS= read -r gitdir; do
        [ -f "$gitdir/shallow" ] || broken+=("$gitdir")
    done < <(find .repo/projects -name '*.git' -type d)
    [ "${#broken[@]}" -gt 0 ] || { c_grn "所有项目仍是浅克隆，无需修复"; return; }

    for gitdir in "${broken[@]}"; do
        local path="${gitdir#.repo/projects/}"
        path="${path%.git}"
        local name
        name="$(git -C "$gitdir" config --get-regexp '^remote\..*\.projectname$' |
            head -1 | awk '{print $2}')" || true
        c_grn "修复 $path（${name:-unknown}）"
        rm -rf "$gitdir"
        [ -n "$name" ] && rm -rf ".repo/project-objects/$name.git"
        rm -rf "$path"
        $(repo_bin) sync -j1 --fail-fast -c --no-tags --no-clone-bundle "$path" ||
            die "重拉失败：$path"
    done
    cmd_check
}

cmd_apply() {
    if [ "$APPLY_PATCHES" != "1" ]; then
        c_ylw "未启用补丁（APPLY_PATCHES=0），跳过"
        return 0
    fi
    # A17：Connectivity 的补丁必须打在固定提交 d468719 之上，所以 pin 必须先于补丁
    # 判据用 PATCH_SUBDIR（apply_a17_profile 里设），不用 PROFILE：
    # `./build.sh a17` 分支只调 apply_a17_profile，不会设置 PROFILE，用 PROFILE 判断会被静默跳过。
    if [ "${PATCH_SUBDIR:-}" = "a17" ]; then
        bash "$SRC_DIR/scripts/pin_a17_connectivity.sh" "$ROM_DIR" || die "Connectivity 固定失败"
    fi

    step "应用构建期补丁（幂等：仓库里已提交的改动会自动跳过）"
    local script="$APPLY_SCRIPT"
    [ -n "$script" ] || script="$SRC_DIR/scripts/apply_a14_cannon_patches.sh"
    [ -f "$script" ] || die "找不到 $script"
    CANNON_PATCHDIR="${CANNON_PATCHDIR:-$SRC_DIR/repro/patches/${PATCH_SUBDIR:-a15}}" \
        bash "$script" "$ROM_DIR"
}

# siso 1.5.8 的 --config_repo_dir 只认相对路径：OUT_DIR 是树外绝对路径时，
# soong 会传绝对的 --config_repo_dir，siso 直接报
#   failed to load @config//main.star: open main.star: no such file or directory
# 处理：在源码树内建 out -> $OUT_DIR 软链，把 OUT_DIR 换成相对的 out（产物仍在原位置）。
normalize_out_dir() {
    case "$OUT_DIR" in
        /*)
            [ "$OUT_DIR" = "$ROM_DIR/out" ] && return 0
            mkdir -p "$OUT_DIR"
            if [ -e "$ROM_DIR/out" ] && [ ! -L "$ROM_DIR/out" ]; then
                die "$ROM_DIR/out 是真实目录，与 OUT_DIR=$OUT_DIR 冲突；先移走它"
            fi
            ln -sfn "$OUT_DIR" "$ROM_DIR/out"
            c_ylw "OUT_DIR 在源码树外 → 已建软链 $ROM_DIR/out -> $OUT_DIR，改用 OUT_DIR=out（规避 siso 绝对路径 bug）"
            OUT_DIR="out"
            ;;
    esac
}

cmd_build() {
    [ -f "$ROM_DIR/build/envsetup.sh" ] || die "源码不完整，先跑 ./build.sh sync"
    normalize_out_dir
    [ -n "${OUT_DIR:-}" ] || die "OUT_DIR 必须设置"   # 不设会落到 $ROM_DIR/out，白编 17 万步

    step "编译 → $LUNCH_TARGET  (OUT_DIR=$OUT_DIR, -j$JOBS)"
    mkdir -p "$(dirname "$LOG")"
    : > "$LOG"
    cd "$ROM_DIR"

    export USE_CCACHE=1
    export CCACHE_EXEC="$(command -v ccache || true)"
    export CCACHE_DIR CCACHE_MAXSIZE=30G
    # GOGC 用 Go 默认 100。30 是 27G 内存时代为压低 soong_build 峰值堆设的；
    # 本机 64G，30 只会让 Go runtime 频繁 GC（siso 报 memory stall 500~900ms/s）。
    export GOGC="${GOGC:-100}"
    # GOMEMLIMIT 不设：软限低于实际需求时，runtime 会在极限附近疯狂 GC
    # （44GiB 时 heap 到 40GB+，memory stall 600~700ms/s，全量分析拖到 40 分钟以上）。
    # export GOMEMLIMIT="${GOMEMLIMIT:-44GiB}"
    export OUT_DIR

    # A17 铁律：一律 siso，绝不回退 ninja（见 docs/A17_SISO_NEVER_NINJA.md）。
    # 手动 `m` 时若漏掉上面这几个变量，命令指纹会变 → 整片重编，所以统一从这里进。
    if [ "${SOONG_NINJA:-siso}" != "siso" ]; then
        die "SOONG_NINJA 必须是 siso，禁止回退 ninja"
    fi
    export SOONG_NINJA=siso
    # 增量分析：只有显式 true 才走，不设=全量（config.go:359）。
    # soong_build 无论增量都要加载全图（~40G），增量省的是重算时间。
    export SOONG_INCREMENTAL_ANALYSIS=true

    # 不设的话 soong 会用 "eng.<用户名>.<时间戳>"（build/soong/ui/build/build.go:73），
    # ro.build.version.incremental 就变成 eng.root.20261027.103315 这种难看的串
    export BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d)}"

    c_ylw "环境: OUT_DIR=$OUT_DIR CCACHE_DIR=$CCACHE_DIR CCACHE_EXEC=$CCACHE_EXEC GOGC=$GOGC JOBS=$JOBS BUILD_NUMBER=$BUILD_NUMBER SOONG_NINJA=$SOONG_NINJA"

    # shellcheck disable=SC1091
    source build/envsetup.sh >/dev/null
    # A16 的 lunch 需三参（product release variant），已由 apply_a16_profile 写入 LUNCH_ARGS；
    # A14/A15 用单参 LUNCH_TARGET（三段式单串，旧 lunch 可解析）。
    if [ "${#LUNCH_ARGS[@]}" -gt 0 ]; then
        lunch "${LUNCH_ARGS[@]}"
    else
        lunch "$LUNCH_TARGET"
    fi

    # 2026-11-08: 原 workaround（先 m vendorimage 再 bacon）已删除。根因（target_files
    # 打包对 vendor.img 本体无依赖 → 并发抢跑：No such file / 无 AVB footer / sparse 头
    # 半截）已由 build/make/core/Makefile 的显式依赖修复（repro/patches/a17/build_make.patch）。
    # 正式版出包注意：zip 内日期取 kati 生成时的 date，出正式包前需清 kati ninja 缓存
    # （rm $OUT/soong/build.lineage_cannon.*.ninja）并显式传 BUILD_NUMBER=<正式版日期>。

    local start; start=$(date +%s)
    m -j"$JOBS" bacon 2>&1 | tee -a "$LOG"
    local rc=${PIPESTATUS[0]}
    [ "$rc" -eq 0 ] || die "编译失败（rc=$rc），看 $LOG"

    c_grn "完成，用时 $(( ($(date +%s) - start) / 60 )) 分钟"
    ls -lh "$OUT_DIR"/target/product/cannon/lineage-*.zip 2>/dev/null || true
}

# 单模块/单目标编译：走同一套环境、同一个日志，避免手敲漏变量
#   PROFILE=a17 CANNON_VARIANT=userdebug ./build.sh module librenderengine
cmd_module() {
    [ $# -ge 1 ] || die "用法: ./build.sh module <target> [target...]"
    [ -f "$ROM_DIR/build/envsetup.sh" ] || die "源码不完整，先跑 ./build.sh sync"
    normalize_out_dir
    step "编译目标: $*  (OUT_DIR=$OUT_DIR, -j$JOBS)"
    mkdir -p "$(dirname "$LOG")"
    cd "$ROM_DIR"

    export USE_CCACHE=1
    export CCACHE_EXEC="$(command -v ccache || true)"
    export CCACHE_DIR CCACHE_MAXSIZE=30G
    # GOGC 用 Go 默认 100。30 是 27G 内存时代为压低 soong_build 峰值堆设的；
    # 本机 64G，30 只会让 Go runtime 频繁 GC（siso 报 memory stall 500~900ms/s）。
    export GOGC="${GOGC:-100}"
    # GOMEMLIMIT 不设：软限低于实际需求时，runtime 会在极限附近疯狂 GC
    # （44GiB 时 heap 到 40GB+，memory stall 600~700ms/s，全量分析拖到 40 分钟以上）。
    # export GOMEMLIMIT="${GOMEMLIMIT:-44GiB}"
    export OUT_DIR
    export BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d)}"
    export SOONG_NINJA=siso
    export SOONG_INCREMENTAL_ANALYSIS=true

    c_ylw "环境: OUT_DIR=$OUT_DIR CCACHE_DIR=$CCACHE_DIR CCACHE_EXEC=$CCACHE_EXEC GOGC=$GOGC JOBS=$JOBS BUILD_NUMBER=$BUILD_NUMBER"

    # shellcheck disable=SC1091
    source build/envsetup.sh >/dev/null
    if [ "${#LUNCH_ARGS[@]}" -gt 0 ]; then
        lunch "${LUNCH_ARGS[@]}"
    else
        lunch "$LUNCH_TARGET"
    fi

    echo "=== module build: $* $(date -u '+%F %T') UTC ===" >> "$LOG"
    m -j"$JOBS" "$@" 2>&1 | tee -a "$LOG"
    local rc=${PIPESTATUS[0]}
    [ "$rc" -eq 0 ] || die "编译失败（rc=$rc），看 $LOG"
    c_grn "完成: $*"
}

case "${1:-}" in
    doctor) cmd_doctor ;;
    init)   cmd_init ;;
    sync)   cmd_sync ;;
    check)  cmd_check ;;
    repair) cmd_repair ;;
    apply)  cmd_apply ;;
    build)  cmd_build ;;
    module) shift; cmd_module "$@" ;;
    all)    cmd_init; cmd_sync; cmd_apply; cmd_build ;;
    a14)    cmd_init; cmd_sync; cmd_apply; cmd_build ;;
    a15)    apply_a15_profile; cmd_init; cmd_sync; cmd_apply; cmd_build ;;
    a16)    apply_a16_profile; cmd_init; cmd_sync; cmd_apply; cmd_build ;;
    a17)    apply_a17_profile; cmd_init; cmd_sync; cmd_apply; cmd_build ;;
    *)      sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//' ; exit 1 ;;
esac
