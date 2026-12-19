#!/usr/bin/env bash
# Local CI verification suite for hurleyus-sop (HurleyUS/hurleyus-sop).
# Headless, OOM-safe, fail-closed (zero GitHub Actions, zero external network calls).
#
# Usage:
#   scripts/ci-local.sh [--strict]
#   FLEET_CI_STRICT=1 scripts/ci-local.sh
set -euo pipefail

unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX \
  GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
  DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS \
  HYPRLAND_INSTANCE_SIGNATURE SWAYSOCK

while IFS= read -r env_var; do
  case "$env_var" in
    GITLEAKS_*) unset "$env_var" ;;
  esac
done < <(compgen -e)

usage() {
  cat <<'USAGE'
Usage: scripts/ci-local.sh [options]

Run hurleyus-sop's headless, fail-closed local CI verification suite:
  1. Shell syntax checks (bash -n)
  2. Markdown UTF-8, GFM anchor, relative link, and sensitive-file checks
  3. Standing-rules hygiene checks (no .github/workflows or gitleaks overrides)
  4. Fail-closed gitleaks secret scan (git history, staged, and working tree)

Options:
  --strict        Enforce strict mode (default behavior; kept for uniformity)
  -h, --help      Show this help and exit

Environment overrides:
  FLEET_CI_REPO_DIR   Override target repository root (non-symlink)
  FLEET_CI_STRICT=1   Equivalent to --strict
USAGE
}

die() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2
  exit 1
}

die_usage() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2
  exit 2
}

bootstrap_path() {
  local new_path="" entry
  local -a preferred=(
    "$HOME/.local/bin"
    "$HOME/.bun/bin"
    "$HOME/.cargo/bin"
    "$HOME/.local/share/mise/shims"
  )
  for entry in "${preferred[@]}"; do
    if [[ -d "$entry" ]]; then
      case ":${new_path}:" in
        *":$entry:"*) ;;
        *) new_path="${new_path:+$new_path:}$entry" ;;
      esac
    fi
  done
  local -a old_entries=()
  IFS=':' read -r -a old_entries <<< "${PATH:-}"
  for entry in "${old_entries[@]}"; do
    [[ -n "$entry" ]] || continue
    case ":${new_path}:" in
      *":$entry:"*) ;;
      *) new_path="${new_path:+$new_path:}$entry" ;;
    esac
  done
  export PATH="$new_path"
}

STRICT=0
if [[ "${FLEET_CI_STRICT:-0}" == "1" ]]; then
  STRICT=1
fi

while (( $# > 0 )); do
  case "$1" in
    --strict) STRICT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "Unknown option: $1 (use --help for usage)" ;;
  esac
done

bootstrap_path

SCRIPT_SOURCE="${BASH_SOURCE[0]}"
[[ -f "$SCRIPT_SOURCE" && ! -L "$SCRIPT_SOURCE" ]] || die "Refusing missing or symlinked script path: $SCRIPT_SOURCE"
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_SOURCE")" && pwd -P)"

if [[ -n "${FLEET_CI_REPO_DIR:-}" ]]; then
  [[ -d "$FLEET_CI_REPO_DIR" && ! -L "$FLEET_CI_REPO_DIR" ]] \
    || die "FLEET_CI_REPO_DIR must be an existing non-symlink directory: $FLEET_CI_REPO_DIR"
  REPO_DIR="$(realpath -e -- "$FLEET_CI_REPO_DIR")"
else
  REPO_DIR="$(realpath -e -- "$SCRIPT_DIR/..")"
fi

cd -- "$REPO_DIR"
[[ -f AGENT_SOP.md && ! -L AGENT_SOP.md ]] || die "AGENT_SOP.md missing or symlink in $REPO_DIR"

for tool in bash git python3 gitleaks; do
  command -v "$tool" >/dev/null 2>&1 || die "Required tool not found on PATH: $tool"
done

# Disk-backed private CI_WORK inside canonical $HOME; NEVER delete caller's TMPDIR.
[[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME must be an existing directory"
REAL_HOME="$(realpath -e -- "$HOME")"

BASE_TMP=""
if [[ -n "${TMPDIR:-}" && -d "$TMPDIR" && ! -L "$TMPDIR" && -w "$TMPDIR" ]]; then
  canon_tmp="$(realpath -e -- "$TMPDIR")"
  fs_type="$(stat -f -c '%T' -- "$canon_tmp" 2>/dev/null || echo unknown)"
  if [[ "$canon_tmp" == "$REAL_HOME/"* && "$fs_type" != "tmpfs" ]]; then
    BASE_TMP="$canon_tmp"
  fi
fi
if [[ -z "$BASE_TMP" ]]; then
  CACHE_ROOT="${XDG_CACHE_HOME:-$REAL_HOME/.cache}"
  [[ ! -L "$CACHE_ROOT" ]] || die "Refusing symlink cache directory: $CACHE_ROOT"
  mkdir -p -- "$CACHE_ROOT"
  [[ -d "$CACHE_ROOT" && ! -L "$CACHE_ROOT" && -w "$CACHE_ROOT" ]] \
    || die "Cache directory is not a writable non-symlink directory: $CACHE_ROOT"
  BASE_TMP="$(realpath -e -- "$CACHE_ROOT")"
fi

CI_WORK=""
CLEANUP_DONE=0
cleanup() {
  local rc=$?
  if (( CLEANUP_DONE == 1 )); then
    return "$rc"
  fi
  CLEANUP_DONE=1
  set +e
  if [[ -n "${CI_WORK:-}" && -d "$CI_WORK" ]]; then
    rm -rf -- "$CI_WORK"
  fi
  return "$rc"
}
on_signal() {
  local sig_rc="$1"
  trap - INT TERM HUP
  cleanup
  exit "$sig_rc"
}
trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP

old_umask="$(umask)"
umask 077
CI_WORK="$(mktemp -d "$BASE_TMP/hurleyus-sop-ci.XXXXXX")"
mkdir -p -m 700 -- "$CI_WORK/tmp" "$CI_WORK/wt-scan"
EMPTY_IGNORE="$CI_WORK/empty.gitleaksignore"
: > "$EMPTY_IGNORE"
umask "$old_umask"

export TMPDIR="$CI_WORK/tmp"
export TMP="$CI_WORK/tmp"
export TEMP="$CI_WORK/tmp"

stages_run=0
run_stage() {
  local label="$1"
  shift
  local start_s="$SECONDS"
  printf '\n=== [ci-local] %s ===\n' "$label"
  "$@"
  local elapsed=$((SECONDS - start_s))
  stages_run=$((stages_run + 1))
  printf -- '--- [ci-local] %s OK (%ds) ---\n' "$label" "$elapsed"
}

printf '[ci-local] repo=%s strict=%d tmpdir=%s\n' "$REPO_DIR" "$STRICT" "$TMPDIR"

# Stage 1: Shell syntax checks
check_shell_syntax() {
  local -a raw_sh=()
  local -a valid_sh=()
  local f

  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    mapfile -d '' raw_sh < <(git ls-files -z --cached --others --exclude-standard -- '*.sh')
  else
    mapfile -d '' raw_sh < <(find . -path './.git' -prune -o -type f -name '*.sh' -print0)
  fi

  local -A seen=()
  for f in "${raw_sh[@]}"; do
    f="${f#./}"
    [[ -n "$f" && -z "${seen[$f]:-}" ]] || continue
    seen["$f"]=1
    if [[ -f "$f" && ! -L "$f" ]]; then
      valid_sh+=("$f")
    fi
  done

  (( ${#valid_sh[@]} > 0 )) || die "No shell scripts found to validate"
  for f in "${valid_sh[@]}"; do
    printf 'bash -n -- %s\n' "$f"
    bash -n -- "$f"
  done
}
run_stage "shell syntax checks" check_shell_syntax

# Stage 2: Markdown structural, GFM anchor, relative-link, and sensitive-file checks
check_markdown_and_files() {
  python3 -B - "$REPO_DIR" <<'PYMD'
import re
import subprocess
import sys
from pathlib import Path

repo_root = Path(sys.argv[1]).resolve()

res = subprocess.run(
    ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
    cwd=repo_root,
    capture_output=True,
    check=True,
)
raw_files = sorted(set(p for p in res.stdout.decode("utf-8").split("\0") if p))

forbidden_patterns = (
    re.compile(r"(^|/)\.env(\.|$)"),
    re.compile(r"\.(pem|key|p12|pfx)$", re.IGNORECASE),
    re.compile(r"(^|/)(id_rsa|id_ed25519)(\.|$)"),
    re.compile(r"(^|/)(\.netrc|\.npmrc|\.git-credentials|credentials\.json)$"),
)

errors = []
md_files = []
for rel in raw_files:
    p = repo_root / rel
    if not p.exists():
        continue
    if p.is_symlink():
        errors.append(f"Refusing symlink in repository: {rel}")
        continue
    for pat in forbidden_patterns:
        if pat.search(rel):
            errors.append(f"Forbidden sensitive filename present: {rel}")
    if rel.lower().endswith(".md"):
        md_files.append(rel)

if not md_files:
    errors.append("No Markdown files found in repository")

def gfm_slug(heading: str) -> str:
    # Strip inline markdown formatting characters conservatively, preserve hyphens/spaces
    text = heading.strip().lower()
    # Strip markdown links [label](url) -> label
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
    # Remove punctuation except word chars, hyphens, and spaces; map each space to '-'
    # (GFM keeps consecutive hyphens when '&' etc. are removed between spaces)
    cleaned = re.sub(r"[^\w \-]", "", text, flags=re.UNICODE)
    return cleaned.replace(" ", "-")

def collect_anchors(lines: list[str]) -> set[str]:
    anchors: set[str] = set()
    counts: dict[str, int] = {}
    in_fence = False
    fence_char = ""
    for line in lines:
        m_fence = re.match(r"^\s*(`{3,}|~{3,})", line)
        if m_fence:
            ch = m_fence.group(1)[0]
            if not in_fence:
                in_fence = True
                fence_char = ch
            elif ch == fence_char:
                in_fence = False
            continue
        if in_fence:
            continue
        m_head = re.match(r"^#{1,6}\s+(.+?)\s*#*\s*$", line)
        if m_head:
            base = gfm_slug(m_head.group(1))
            if base in counts:
                counts[base] += 1
                anchors.add(f"{base}-{counts[base]}")
            else:
                counts[base] = 0
                anchors.add(base)
    return anchors

link_re = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")

for rel in md_files:
    p = repo_root / rel
    try:
        content = p.read_text(encoding="utf-8")
    except UnicodeDecodeError as exc:
        errors.append(f"{rel}: invalid UTF-8 ({exc})")
        continue
    if not content.strip():
        errors.append(f"{rel}: Markdown file is empty")
        continue

    lines = content.splitlines()
    anchors = collect_anchors(lines)
    in_fence = False
    fence_char = ""
    link_count = 0
    for lineno, line in enumerate(lines, start=1):
        m_fence = re.match(r"^\s*(`{3,}|~{3,})", line)
        if m_fence:
            ch = m_fence.group(1)[0]
            if not in_fence:
                in_fence = True
                fence_char = ch
            elif ch == fence_char:
                in_fence = False
            continue
        if in_fence:
            continue
        # Strip inline code spans before link extraction
        scrubbed = re.sub(r"`[^`]*`", "", line)
        for m in link_re.finditer(scrubbed):
            target = m.group(1).strip()
            link_count += 1
            if target.startswith(("http://", "https://", "mailto:", "tel:")):
                continue
            if target.startswith("#"):
                frag = target[1:]
                if frag not in anchors:
                    errors.append(f"{rel}:{lineno}: broken anchor link '{target}'")
                continue
            path_part, _, frag_part = target.partition("#")
            resolved = (p.parent / path_part).resolve()
            try:
                resolved.relative_to(repo_root)
            except ValueError:
                errors.append(f"{rel}:{lineno}: relative link escapes repo root '{target}'")
                continue
            if not resolved.exists():
                errors.append(f"{rel}:{lineno}: broken relative link '{target}'")
                continue
            if frag_part and resolved.is_file() and resolved.suffix.lower() == ".md":
                target_anchors = collect_anchors(resolved.read_text(encoding="utf-8").splitlines())
                if frag_part not in target_anchors:
                    errors.append(f"{rel}:{lineno}: broken cross-file anchor '{target}'")
    print(f"md-ok: {rel} ({len(lines)} lines, {len(anchors)} headings, {link_count} links)")

if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    sys.exit(1)
PYMD
}
run_stage "markdown & file hygiene checks" check_markdown_and_files

# Stage 3: Standing-rules hygiene (no GitHub Actions workflows or gitleaks overrides)
check_standing_rules() {
  if [[ -e .github/workflows || -L .github/workflows ]]; then
    die "Refusing .github/workflows in repository (local CI only)"
  fi

  local p
  for p in .gitleaks.toml .gitleaksignore; do
    if [[ -e "$p" || -L "$p" ]]; then
      die "Refusing gitleaks override file in repository root: $p"
    fi
  done

  local nested
  nested="$(find . -path './.git' -prune \
    -o \( -name '.gitleaks.toml' -o -name '.gitleaksignore' \) -print)"
  if [[ -n "$nested" ]]; then
    printf 'Unexpected gitleaks override file in repository:\n%s\n' "$nested" >&2
    return 1
  fi
  printf 'No .github/workflows or gitleaks override files found.\n'
}
run_stage "standing-rules hygiene check" check_standing_rules

# Stage 4: Fail-closed gitleaks secret scan
copy_for_scan() {
  local rel="$1"
  [[ -n "$rel" ]] || return 1
  if [[ "$rel" == /* || "$rel" == ".." || "$rel" == "../"* || "$rel" == *"/../"* || "$rel" == *"/.." ]]; then
    die "Refusing unsafe relative path during secret scan: $rel"
  fi
  [[ -f "$rel" && ! -L "$rel" ]] || return 1
  local canon
  canon="$(realpath -e -- "$rel")"
  [[ "$canon" == "$REPO_DIR/"* ]] || die "Refusing file resolving outside repo during secret scan: $rel -> $canon"
  local parent
  parent="$(dirname -- "$rel")"
  mkdir -p -- "$CI_WORK/wt-scan/$parent"
  cp -P -- "./$rel" "$CI_WORK/wt-scan/$rel"
  return 0
}

run_gitleaks_scan() {
  local in_git=0 git_top canon_top
  git_top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  if [[ -n "$git_top" && -d "$git_top" ]]; then
    canon_top="$(realpath -e -- "$git_top")"
    if [[ "$canon_top" == "$REPO_DIR" ]]; then
      in_git=1
    fi
  fi

  local wt_list="$CI_WORK/wt-files.nul"
  : > "$wt_list"

  if (( in_git == 1 )); then
    if git rev-parse --verify HEAD >/dev/null 2>&1; then
      printf 'Scanning full git history with gitleaks...\n'
      env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
        gitleaks git --no-banner --redact --ignore-gitleaks-allow \
        --gitleaks-ignore-path "$EMPTY_IGNORE" --log-opts="--all"
    fi

    local staged_rc=0
    git diff --cached --quiet -- || staged_rc=$?
    if (( staged_rc == 1 )); then
      printf 'Scanning staged changes with gitleaks...\n'
      env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
        gitleaks git --staged --no-banner --redact --ignore-gitleaks-allow \
        --gitleaks-ignore-path "$EMPTY_IGNORE"
    elif (( staged_rc > 1 )); then
      die "git diff --cached --quiet failed with exit code $staged_rc"
    fi

    git ls-files -z --cached --others --exclude-standard > "$wt_list"
  else
    find . -path './.git' -prune -o -type f -print0 > "$wt_list"
  fi

  local -A seen=()
  local copied=0 rel
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    [[ -n "$rel" && -z "${seen[$rel]:-}" ]] || continue
    seen["$rel"]=1
    if copy_for_scan "$rel"; then
      copied=$((copied + 1))
    fi
  done < "$wt_list"

  (( copied > 0 )) || die "No files found to scan in $REPO_DIR"
  printf 'Scanning %d working-tree file(s) with gitleaks dir...\n' "$copied"
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
    gitleaks dir --max-archive-depth 2 --no-banner --redact --ignore-gitleaks-allow \
    --gitleaks-ignore-path "$EMPTY_IGNORE" -- "$CI_WORK/wt-scan"
}
run_stage "gitleaks secret scan" run_gitleaks_scan

printf '\n[ci-local] ALL STAGES PASSED (%d stages)\n' "$stages_run"
