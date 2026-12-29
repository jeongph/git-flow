#!/usr/bin/env bash
# Git Flow 위반을 차단한다 (PreToolUse, matcher: Bash).
#
# 판정은 결정론적으로 확인 가능한 것만 한다. exit 2로 도구 호출을 차단하고
# stderr로 이유와 우회 방법을 전달한다.
#
# 명령을 &&, ;, | 등으로 나눠 앞에서부터 본다. 앞의 checkout, switch, cd를 반영한
# 브랜치로 뒤의 명령을 판정하고, 따옴표 안의 글은 명령으로 보지 않는다.
#
# 한계: Bash 명령 문자열을 읽을 뿐 실행 결과를 모른다. 실수를 막는 도구이지 권한
# 통제가 아니다. 진짜 강제가 필요하면 호스팅 서비스의 브랜치 보호 규칙을 쓴다.
set -uo pipefail

# Claude Code를 GIT_FLOW_GUARD=off로 시작하면 전체를 끈다
[ "${GIT_FLOW_GUARD:-on}" = "off" ] && exit 0

INPUT=$(cat)

# stdin JSON에서 필드 추출: jq가 있으면 jq, 없으면 awk로 문자열을 찾아 이스케이프를 푼다
json_get() {
  local path="$1" key="${1##*.}"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$INPUT" | jq -r "$path // empty" 2>/dev/null
  else
    printf '%s' "$INPUT" | LC_ALL=C awk -v key="$key" '
      { text = text (NR > 1 ? "\n" : "") $0 }
      END {
        if (!match(text, "\"" key "\"[ \t\r\n]*:[ \t\r\n]*\"")) exit
        n = length(text)
        for (i = RSTART + RLENGTH; i <= n; i++) {
          c = substr(text, i, 1)
          if (c == "\"") break
          if (c == "\\") {
            c = substr(text, ++i, 1)
            if (c == "n") c = "\n"
            else if (c == "t") c = "\t"
            else if (c == "r") c = "\r"
            else if (c == "u") { c = "_"; i += 4 }
          }
          out = out c
        }
        printf "%s", out
      }'
  fi
}

COMMAND=$(json_get '.tool_input.command')
CWD=$(json_get '.cwd')

[ -z "$COMMAND" ] && exit 0

# git repo가 아니면 대상이 아니다
[ -n "$CWD" ] && cd "$CWD" 2>/dev/null
git rev-parse --git-dir >/dev/null 2>&1 || exit 0

# 명령을 앞에서부터 읽으며 바꾸는 상태
REPO=$(git rev-parse --show-toplevel 2>/dev/null)     # 지금 폴더의 저장소. 저장소 밖이면 빈 값
BRANCH=$(git branch --show-current 2>/dev/null)       # detached HEAD면 빈 값이고, 판정하지 않는다
PREVIOUS=""                                           # 이 명령 안에서 직전에 있던 브랜치 (checkout -)
DIR_KNOWN=1                                           # cd한 곳을 알 수 없으면 빈 값이고, 판정하지 않는다
LEFT_REPO="" LEFT_BRANCH=""                           # 떠난 저장소와 그때의 브랜치
STATES=()                                             # 괄호 밖으로 나올 때 되돌릴 폴더

deny() {
  printf '%s\n' "$1" >&2
  printf '\n우회가 필요하면 사용자에게 확인받는다. 훅을 끄려면 Claude Code를 GIT_FLOW_GUARD=off claude로 다시 시작한다.\n' >&2
  exit 2
}

# 셸처럼 읽어 명령을 한 줄에 하나씩, 낱말은 공백으로 나눠 낸다. 따옴표 안의 공백은 \001로 바꾼다.
# 주석, heredoc 본문, 리다이렉션과 그 대상은 버린다
split_commands() {
  printf '%s' "$COMMAND" | LC_ALL=C awk '
    function at(k) { return substr(text, k, 1) }
    function end_word() {
      if (started && !skip) out = out (word == "" ? "\001" : word) " "
      if (started) skip = 0
      word = ""; started = 0
    }
    function end_command() { end_word(); skip = 0; out = out "\n" }
    # i가 "<<" 다음을 가리킬 때 heredoc의 끝 표시를 읽는다
    function read_delimiter(   d, c) {
      strip[pending + 1] = 0
      if (at(i) == "-") { strip[pending + 1] = 1; i++ }
      while (at(i) == " " || at(i) == "\t") i++
      for (; i <= n; i++) {
        c = at(i)
        if (c ~ /[ \t\n;&|()<>]/) break
        if (c != "\047" && c != "\"" && c != "\\") d = d c
      }
      delimiter[++pending] = d
    }
    # i가 줄바꿈을 가리킬 때 기다리던 heredoc 본문을 건너뛴다. i는 마지막 끝 표시 줄의 끝에 둔다
    function skip_heredocs(   k, stop, line) {
      for (k = 1; k <= pending; k++) {
        while (i < n) {
          stop = index(substr(text, i + 1), "\n")
          line = stop ? substr(text, i + 1, stop - 1) : substr(text, i + 1)
          i = stop ? i + stop : n + 1
          if (strip[k]) sub(/^\t+/, "", line)
          if (line == delimiter[k]) break
        }
      }
      pending = 0
    }
    { text = text (NR > 1 ? "\n" : "") $0 }
    END {
      n = length(text)
      for (i = 1; i <= n; i++) {
        c = at(i)
        if (quote == "\047") {
          if (c == quote) quote = ""
          else word = word (c ~ /[ \t\n]/ ? "\001" : c)
        } else if (quote == "\"") {
          if (c == "\\") { c = at(++i); if (c != "\n") word = word (c ~ /[ \t]/ ? "\001" : c) }
          else if (depth && c == "<" && at(i + 1) == "<" && at(i + 2) != "<") { i += 2; read_delimiter(); i-- }
          else if (depth && c == "\n" && pending) { skip_heredocs(); i-- ; if (i < n && at(i + 1) == "\n") i++ }
          else if (c == "$" && at(i + 1) == "(") { depth++; i++; word = word "_" }
          else if (depth && c == "(") depth++
          else if (depth && c == ")") depth--
          else if (c == quote && !depth) quote = ""
          else word = word (c ~ /[ \t\n]/ ? "\001" : c)
        } else if (c == "\\") {
          c = at(++i); if (c != "\n") { word = word (c ~ /[ \t]/ ? "\001" : c); started = 1 }
        } else if (c == "\"" || c == "\047") { quote = c; started = 1 }
        else if (c == "#" && !started) { while (i < n && at(i + 1) != "\n") i++ }
        else if (c == "<" && at(i + 1) == "<" && at(i + 2) != "<") {
          if (word ~ /^[0-9]+$/) { word = ""; started = 0 }
          end_word(); i += 2; read_delimiter(); i--
        } else if (c == "<" || c == ">" || (c == "&" && at(i + 1) == ">")) {
          if (word ~ /^[0-9]+$/) { word = ""; started = 0 }
          end_word()
          while (at(i + 1) ~ /[<>&|]/) i++
          if (at(i + 1) != "(") skip = 1
        } else if (c == "(" && at(i + 1) == "(" && (stop = index(substr(text, i), "))"))) {
          i += stop; word = word "_"; started = 1        # 산술식 $((1 << 2))
        } else if (c == "(" || c == ")") { end_command(); out = out c "\n" }
        else if (c == "\n") { end_command(); if (pending) { skip_heredocs(); if (i <= n && at(i) != "\n") i-- } }
        else if (c ~ /[;&|]/) end_command()
        else if (c == " " || c == "\t") end_word()
        else { word = word c; started = 1 }
      }
      end_command()
      printf "%s", out
    }'
}

# ── 1. main·develop 직접 커밋 ────────────────────────────────
check_commit() {
  local w skip=""
  for w in "$@"; do
    if [ -n "$skip" ]; then skip=""; continue; fi
    case "$w" in
      -m|-F|--message|--file|-[a-z]*m) skip=1 ;;
      --dry-run|--help|-h|--abort|--quit) return 0 ;;   # 커밋을 만들지 않는다
    esac
  done
  if [ "$BRANCH" = "main" ] || [ "$BRANCH" = "develop" ]; then
    deny "[git-flow] ${BRANCH} 브랜치에 직접 커밋할 수 없다.

Git Flow에서 모든 변경은 feature, release, hotfix 브랜치를 거쳐 PR로 들어온다.
  /git-flow:feature   기능 개발 (develop에서 분기)
  /git-flow:hotfix    운영 긴급 수정 (main에서 분기)"
  fi
}

# ── 2. squash 머지 ───────────────────────────────────────────
deny_squash() {
  deny "[git-flow] squash 머지는 브랜치 단위 작업 묶음을 없앤다.

릴리스와 hotfix의 경계가 히스토리에서 사라져 '어느 릴리스에 무엇이 들어갔는지'를
추적할 수 없게 된다. --merge를 쓴다 (머지 커밋 보존).
  gh pr merge <번호> --merge --delete-branch"
}

# ── 3. develop에서 hotfix 분기 ───────────────────────────────
# $1 새 브랜치, $2 분기점(없으면 현재 브랜치)
check_new_branch() {
  local base="${2:-HEAD}"
  case "$1" in hotfix/*) ;; *) return 0 ;; esac
  case "$base" in HEAD|@) base="$BRANCH" ;; esac
  case "$base" in
    develop|origin/develop)
      deny "[git-flow] hotfix를 develop에서 분기할 수 없다.

develop에는 아직 출시하지 않은 변경이 쌓여 있다. 여기서 분기해 main으로 머지하면
긴급 수정과 함께 미출시 기능이 통째로 운영에 실려 나간다.

  git checkout main && git pull && git checkout -b hotfix/<name>
  또는 /git-flow:hotfix" ;;
  esac
}

# ── 4. main이 아닌 커밋에 릴리스 태그 ────────────────────────
# $1 태그, $2 대상 커밋(없으면 현재 HEAD)
check_tag() {
  [[ "$1" =~ ^v?[0-9]+\.[0-9]+ ]] || return 0
  if [ -n "${2:-}" ] && [ "$2" != "HEAD" ] && [ "$2" != "@" ]; then
    git rev-parse --verify --quiet "$2^{commit}" >/dev/null || return 0   # 변수처럼 어느 커밋인지 알 수 없는 대상
    git merge-base --is-ancestor "$2" main 2>/dev/null && return 0
    git merge-base --is-ancestor "$2" origin/main 2>/dev/null && return 0
  elif [ "$BRANCH" = "main" ] || [ -z "$BRANCH" ]; then
    return 0
  fi
  deny "[git-flow] ${2:-$BRANCH}에서 릴리스 태그를 만들 수 없다.

릴리스 태그는 머지된 main 커밋에만 붙는다. main은 '지금 운영에 무엇이 떠 있는가'를
알려 주는 유일한 기준이다. 여기가 어긋나면 롤백 기준점과 hotfix 분기점이 함께 무너진다.

  git checkout main && git pull          # 머지 커밋을 받아온 뒤
  git tag -a <버전> -m \"<버전>\"          # 그 커밋에 붙인다"
}

move_to() {
  PREVIOUS="$BRANCH"
  BRANCH="$1"
}

# checkout, switch: 새 브랜치를 검사하고, 이후 명령을 판정할 BRANCH를 바꾼다
handle_checkout() {
  local create="" name="" detach="" rest=() w
  for w in "$@"; do
    case "$w" in
      -b|-B|-c|-C|--create|--force-create|--orphan) create=1 ;;
      --create=*|--force-create=*|--orphan=*) name="${w#*=}" ;;
      -[bBcC]?*) name="${w:2}" ;;
      -d|--detach) detach=1 ;;
      --) return 0 ;;                       # 파일 되돌리기
      -) rest+=("$w") ;;
      -*) ;;
      *) if [ -n "$create" ] && [ -z "$name" ]; then name="$w"; else rest+=("$w"); fi ;;
    esac
  done
  if [ -n "$name" ]; then
    check_new_branch "$name" "${rest[0]:-}"
    move_to "$name"
  elif [ -n "$detach" ]; then
    move_to ""
  elif [ "${#rest[@]}" -eq 1 ]; then
    w="${rest[0]}"
    if [ "$w" = "-" ]; then
      move_to "${PREVIOUS:-$(git rev-parse --abbrev-ref '@{-1}' 2>/dev/null)}"
    elif git show-ref --verify --quiet "refs/heads/$w" || git show-ref --verify --quiet "refs/remotes/origin/$w"; then
      move_to "$w"
    elif git rev-parse --verify --quiet "$w^{commit}" >/dev/null; then
      move_to ""                            # 태그나 커밋이면 detached HEAD
    fi
  fi
}

handle_branch() {
  local rest=() w
  for w in "$@"; do
    case "$w" in
      -f|--force|-t|--track|--no-track|-q|--quiet) ;;
      -*) return 0 ;;                       # 목록, 삭제, 이름 변경
      *) rest+=("$w") ;;
    esac
  done
  [ "${#rest[@]}" -gt 0 ] && check_new_branch "${rest[0]}" "${rest[1]:-}"
  return 0
}

# 이 명령은 현재 브랜치를 바꾸지 않는다. 경로 다음 낱말이 분기점이다
handle_worktree_add() {
  local create="" name="" rest=() w
  for w in "$@"; do
    case "$w" in
      -b|-B) create=1 ;;
      -*) ;;
      *) if [ -n "$create" ] && [ -z "$name" ]; then name="$w"; else rest+=("$w"); fi ;;
    esac
  done
  [ -n "$name" ] && check_new_branch "$name" "${rest[1]:-}"
  return 0
}

handle_tag() {
  local rest=() skip="" w
  for w in "$@"; do
    if [ -n "$skip" ]; then skip=""; continue; fi
    case "$w" in
      -d|--delete|-l|--list|-n*|-v|--verify|--contains*|--no-contains*|--points-at*|--merged*|--no-merged*) return 0 ;;
      -m|-F|-u|--message|--file|--local-user|-[asf]*m) skip=1 ;;
      -*) ;;
      *) rest+=("$w") ;;
    esac
  done
  [ "${#rest[@]}" -gt 0 ] && check_tag "${rest[0]}" "${rest[1]:-}"
  return 0
}

handle_git() {
  local sub w
  while [ $# -gt 0 ]; do                    # git 전역 옵션
    case "$1" in
      -C|--git-dir*|--work-tree*) return 0 ;;   # 다른 repo가 대상이면 현재 브랜치로 판단할 수 없다
      -c) shift; [ $# -gt 0 ] && shift ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  [ $# -eq 0 ] && return 0
  sub="$1"; shift
  case "$sub" in
    commit|cherry-pick|revert) check_commit "$@" ;;
    merge) for w in "$@"; do [ "$w" = "--squash" ] && deny_squash; done ;;
    checkout|switch) handle_checkout "$@" ;;
    branch) handle_branch "$@" ;;
    tag) handle_tag "$@" ;;
    worktree) [ "${1:-}" = "add" ] && handle_worktree_add "${@:2}" ;;
  esac
  return 0
}

handle_cd() {
  local target="${1:-$HOME}" repo
  target="${target//$'\001'/ }"
  target="${target/#\~/$HOME}"
  case "$target" in
    *'$'*|*'`'*|*'*'*) DIR_KNOWN=""; return 0 ;;
    /*) ;;
    *) [ -z "$DIR_KNOWN" ] && return 0 ;;
  esac
  if ! cd "$target" >/dev/null 2>&1; then DIR_KNOWN=""; return 0; fi
  DIR_KNOWN=1
  repo=$(git rev-parse --show-toplevel 2>/dev/null)
  [ "$repo" = "$REPO" ] && return 0
  if [ -n "$REPO" ]; then LEFT_REPO="$REPO"; LEFT_BRANCH="$BRANCH"; fi
  REPO="$repo"
  PREVIOUS=""
  if [ -n "$repo" ] && [ "$repo" = "$LEFT_REPO" ]; then BRANCH="$LEFT_BRANCH"
  else BRANCH=$(git branch --show-current 2>/dev/null); fi
  return 0
}

handle_pr_merge() {
  local w skip=""
  for w in "$@"; do
    if [ -n "$skip" ]; then skip=""; continue; fi
    case "$w" in
      -t|--subject|-b|--body|-F|--body-file|-R|--repo|-A|--author-email|--match-head-commit) skip=1 ;;
      --squash|--squash=true|-s|-sd|-ds) deny_squash ;;
    esac
  done
}

while IFS= read -r line; do
  # 괄호 안에서 옮긴 폴더는 괄호 밖에 영향을 주지 않는다. 브랜치는 저장소에 남으므로 되돌리지 않는다
  if [ "$line" = "(" ]; then STATES+=("$DIR_KNOWN$PWD"); continue; fi
  if [ "$line" = ")" ]; then
    count=${#STATES[@]}
    if [ "$count" -gt 0 ]; then
      state="${STATES[$((count - 1))]}"
      unset "STATES[$((count - 1))]"
      handle_cd "/${state#*/}"
      case "$state" in /*) DIR_KNOWN="" ;; esac
    fi
    continue
  fi
  read -r -a words <<< "$line"
  # 앞에 붙은 환경 변수와 셸 예약어를 건너뛴다
  while [ "${#words[@]}" -gt 0 ]; do
    case "${words[0]}" in
      [A-Za-z_]*=*|if|then|else|do|while|until|time|command|exec|env|sudo|!|{) words=("${words[@]:1}") ;;
      *) break ;;
    esac
  done
  [ "${#words[@]}" -eq 0 ] && continue
  case "${words[0]##*/}" in
    git) [ "${#words[@]}" -gt 1 ] && [ -n "$DIR_KNOWN" ] && [ -n "$REPO" ] && handle_git "${words[@]:1}" ;;
    gh) [ "${words[1]:-}" = "pr" ] && [ "${words[2]:-}" = "merge" ] && handle_pr_merge "${words[@]:3}" ;;
    cd) handle_cd "${words[1]:-}" ;;
  esac
done <<< "$(split_commands)"

exit 0
