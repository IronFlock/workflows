#!/usr/bin/env bash
# Tests for pr.sh against a local bare remote, with stubs for gh and just
# (they record their calls; nothing reaches GitHub). Run: bash scripts/test_pr.sh
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/pr.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export PR_WAIT_SECONDS=0

# gh: `pr list` prints the number in $STUB/pr (if any; with --state merged the
# line in $STUB/merged), `pr create` writes it, `pr view` reports MERGED and the
# merge commit $STUB/sha (after failing as often as $STUB/viewfail says, a
# dropped connection), `run list` run 42, `run watch` exits with $STUB/watch
# (default 0; on success it sets the tag "<repo> <tag>" in $STUB/watchtag, as
# CI would), `run view` reports $STUB/runstate (default: what the watch said),
# `api user` fails while $STUB/noauth exists. Every call goes to $STUB/log.
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >>"$STUB/log"
case "$1 $2" in
  "pr list")
    case "$*" in
      *"--state merged"*) cat "$STUB/merged" 2>/dev/null || true ;;
      *) cat "$STUB/pr" 2>/dev/null || true ;;
    esac ;;
  "pr create") echo 7 >"$STUB/pr" ;;
  "pr view")
    fails=$(cat "$STUB/viewfail" 2>/dev/null || echo 0)
    if [ "$fails" -gt 0 ]; then
      echo $((fails - 1)) >"$STUB/viewfail"
      echo 'Post "https://api.github.com/graphql": dial tcp: connect: connection refused' >&2
      exit 1
    fi
    case "$*" in
      *mergeCommit*) cat "$STUB/sha" ;;
      *) echo MERGED ;;
    esac ;;
  "run list") echo 42 ;;
  "api repos/{owner}/{repo}/rules/branches/main") cat "$STUB/checks" 2>/dev/null || echo 2 ;;
  "api user")
    if [ -f "$STUB/noauth" ]; then echo "HTTP 401: Bad credentials (https://api.github.com/user)" >&2; exit 1; fi
    echo tester ;;
  "run watch")
    status=$(cat "$STUB/watch" 2>/dev/null || echo 0)
    if [ "$status" = 0 ] && [ -f "$STUB/watchtag" ]; then
      read -r repo tag <"$STUB/watchtag"
      git -C "$repo" push -q origin "HEAD:refs/tags/$tag"
    fi
    exit "$status" ;;
  "run view")
    if [ -f "$STUB/runstate" ]; then cat "$STUB/runstate"
    elif [ "$(cat "$STUB/watch" 2>/dev/null || echo 0)" = 0 ]; then echo "completed success"
    else echo "completed failure"; fi ;;
esac
EOF
# just: `_write-version <v>` writes the version file named in $STUB/vf (a
# package.json through jq) and, if $STUB/extra exists, touches that file too.
cat >"$work/bin/just" <<'EOF'
#!/usr/bin/env bash
echo "just $*" >>"$STUB/log"
case "$1" in _write-*) ;; *) exit 1 ;; esac
vf=$(cat "$STUB/vf")
if [ "$(basename "$vf")" = package.json ]; then
  jq --arg v "$2" '.version = $v' "$vf" >"$vf.tmp" && mv "$vf.tmp" "$vf"
elif [ "$(basename "$vf")" = pyproject.toml ]; then
  sed -i.bak "/^\[project\]/,/^\[/ s/^version = .*/version = \"$2\"/" "$vf" && rm -f "$vf.bak"
else
  echo "$2" >"$vf"
fi
if [ -f "$STUB/extra" ]; then echo x >>"$(cat "$STUB/extra")"; fi
EOF
chmod +x "$work/bin/gh" "$work/bin/just"
export PATH="$work/bin:$PATH"

n=0
# setup <version-file> <version>: a fresh remote with main at <version> and a
# clone in $repo with a feature branch `feat` holding one work commit.
setup() {
  n=$((n + 1))
  export STUB="$work/stub-$n"
  mkdir -p "$STUB"
  : >"$STUB/log"
  echo "$1" >"$STUB/vf"
  origin="$work/origin-$n.git"
  repo="$work/repo-$n"
  git init -q --bare -b main "$origin"
  git init -q -b main "$repo"
  if [ "$(basename "$1")" = package.json ]; then
    mkdir -p "$repo/$(dirname "$1")"
    printf '{\n  "name": "x",\n  "version": "%s"\n}\n' "$2" >"$repo/$1"
  elif [ "$(basename "$1")" = pyproject.toml ]; then
    printf '[project]\nname = "x"\nversion = "%s"\n\n[tool.later]\nversion = "9.9.9"\n' "$2" >"$repo/$1"
  else
    mkdir -p "$repo/$(dirname "$1")"
    echo "$2" >"$repo/$1"
  fi
  echo a >"$repo/work.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "initial"
  git -C "$repo" remote add origin "$origin"
  git -C "$repo" push -q -u origin main
  git -C "$repo" switch -q -c feat
  echo b >>"$repo/work.txt"
  git -C "$repo" commit -q -am "fix the widget"
  # The merge commit the stub reports, and the tag CI would have set on it.
  git -C "$repo" rev-parse HEAD >"$STUB/sha"
}

# The tag that a successful release run leaves on origin.
ci_tag() { git -C "$repo" push -q origin "HEAD:refs/tags/$1"; }

check() { # check <name> <expected exit> <pr.sh args...>
  local name=$1 want=$2 got=0
  shift 2
  (cd "$repo" && "$script" "$@") >"$work/out" 2>&1 || got=$?
  if [ "$got" = "$want" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: exit $got, expected $want"
    sed 's/^/     /' "$work/out"
    fail=1
  fi
}

expect() { # expect <name> <command...>: the command succeeds
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok   $name"; else echo "FAIL $name"; fail=1; fi
}

# shellcheck disable=SC2329 # called through expect
logged() { grep -qF -- "$1" "$STUB/log"; }
# shellcheck disable=SC2329 # called through expect
not_logged() { ! grep -qF -- "$1" "$STUB/log"; }
# shellcheck disable=SC2329 # called through expect
said() { grep -qF -- "$1" "$work/out"; }
subject() { git -C "$repo" log -1 --format=%s "$1"; }
# squash_onto_main <subject>: what GitHub's squash merge of feat leaves on
# origin/main; prints the merge commit. feat stays as it was.
squash_onto_main() {
  git -C "$repo" switch -q main
  git -C "$repo" checkout -q feat -- .
  git -C "$repo" commit -q -m "$1"
  git -C "$repo" push -q origin main
  git -C "$repo" rev-parse HEAD
  git -C "$repo" switch -q feat
}
files_of() { git -C "$repo" show --name-only --format= "$1" | tr '\n' ' '; }

# ---- merge
setup VERSION 1.2.3
check "merge: from a feature branch" 0 merge VERSION
expect "merge: the branch is on origin" git -C "$origin" rev-parse --verify feat
expect "merge: title = the first commit's subject" logged "gh pr create --base main --head feat --title fix the widget"
expect "merge: squash auto-merge" logged "gh pr merge feat --squash --auto --delete-branch"
: >"$STUB/log"
check "merge: an existing pull request is reused" 0 merge VERSION "docs: another title"
expect "merge: no second pull request" not_logged "gh pr create"

# More log output than a pipe holds: a reader that stops after the first line
# must not end the merge (git log gets SIGPIPE, 141 under pipefail).
setup VERSION 1.2.3
echo c >>"$repo/work.txt"
# Through stdin: Linux refuses a single argument over 128 KiB.
head -c 200000 /dev/zero | tr '\0' x | git -C "$repo" commit -q -a -F -
check "merge: a long branch log still gives the first commit's subject" 0 merge VERSION
expect "merge: title = the first commit's subject, not the long one" logged "gh pr create --base main --head feat --title fix the widget"

setup VERSION 1.2.3
git -C "$repo" rm -q VERSION
git -C "$repo" commit -q -m "a repository without a version"
# stdin holds a version: read as a file name, '-' would compare it with main's.
check "merge: '-' for a repository without a version file" 0 merge - <<<"9.9.9"
expect "merge: '-' still opens the pull request" logged "gh pr create --base main --head feat"

setup VERSION 1.2.3
echo 0 >"$STUB/checks"
check "merge: refused when main has no required checks" 1 merge VERSION
check "release: refused when main has no required checks" 1 release patch x VERSION release.yml VERSION
expect "no required checks: nothing pushed, no pull request" not_logged "gh pr create"
expect "no required checks: the branch stays local" test -z "$(git -C "$origin" branch --list feat)"

setup VERSION 1.2.3
git -C "$repo" switch -q main
check "merge: refused on main" 1 merge VERSION

setup VERSION 1.2.3
echo dirty >>"$repo/work.txt"
check "merge: refused with uncommitted changes" 1 merge VERSION

setup VERSION 1.2.3
echo 1.2.4 >"$repo/VERSION"
git -C "$repo" commit -q -am "bump by hand"
check "merge: refused when the version changes" 1 merge VERSION

setup VERSION 1.2.3
check "merge: refused for a title starting with 'Release '" 1 merge VERSION "Release notes cleanup"
expect "merge: nothing pushed after a refusal" not_logged "gh pr"

setup VERSION 1.2.3
git -C "$repo" switch -q main
echo c >>"$repo/work.txt"
git -C "$repo" commit -q -am "on main"
git -C "$repo" push -q origin main
git -C "$repo" switch -q feat
check "merge: refused when the branch lacks origin/main" 1 merge VERSION

# ---- release
setup VERSION 1.2.3
ci_tag v1.2.4
check "release: patch from a feature branch" 0 release patch x VERSION release.yml VERSION
expect "release: commit 'release x v1.2.4' on origin/feat" test "$(subject origin/feat 2>/dev/null || git -C "$origin" log -1 --format=%s feat)" = "release x v1.2.4"
expect "release: the release commit holds only VERSION" test "$(files_of "$(git -C "$origin" rev-parse feat)")" = "VERSION "
expect "release: work commit below the release commit" test "$(git -C "$origin" log -1 --format=%s feat~1)" = "fix the widget"
expect "release: pull request titled like the commit" logged "gh pr create --base main --head feat --title release x v1.2.4"
expect "release: waits for the release run" logged "gh run watch 42 --exit-status"
expect "release: run looked up on the merge commit" logged "gh run list --workflow release.yml --commit $(cat "$STUB/sha")"
expect "release: back on main" test "$(git -C "$repo" rev-parse --abbrev-ref HEAD)" = main
expect "release: tag fetched" git -C "$repo" rev-parse --verify refs/tags/v1.2.4

setup VERSION 1.2.3
ci_tag v1.2.4
echo 1.2.4 >"$repo/VERSION"
git -C "$repo" commit -q -am "release x v1.2.4"
echo 7 >"$STUB/pr"
check "release: a second run on the same branch does not bump twice" 0 release patch x VERSION release.yml VERSION
expect "release: still v1.2.4" test "$(git -C "$origin" show feat:VERSION)" = 1.2.4
expect "release: _write-version runs again with the same version" logged "just _write-version 1.2.4"
expect "release: existing pull request retitled" logged "gh pr edit 7 --title release x v1.2.4"
expect "release: no second pull request" not_logged "gh pr create"
expect "release: nothing new to commit, no second release commit" test "$(git -C "$origin" log --format=%s feat | grep -c '^release x v1.2.4$')" = 1

setup VERSION 1.2.3
ci_tag v1.2.4
echo 1.2.4 >"$repo/VERSION"
echo pinned >"$repo/lock.txt"
git -C "$repo" add lock.txt
git -C "$repo" commit -q -am "release x v1.2.4"
echo lock.txt >"$STUB/extra"
echo 7 >"$STUB/pr"
check "release: a second run refreshes a listed file the recipe writes" 0 release patch x VERSION release.yml VERSION lock.txt
expect "release: the refreshed file is pushed" test "$(git -C "$origin" show feat:lock.txt | tail -1)" = x
expect "release: still v1.2.4 after the refresh" test "$(git -C "$origin" show feat:VERSION)" = 1.2.4

setup VERSION 1.2.3
git -C "$repo" switch -q main
git -C "$repo" merge -q --ff-only feat
git -C "$repo" push -q origin main
ci_tag v1.3.0
check "release: minor from an up-to-date main" 0 release minor x VERSION release.yml VERSION
expect "release: branch release/v1.3.0 on origin" test "$(git -C "$origin" log -1 --format=%s release/v1.3.0)" = "release x v1.3.0"

setup VERSION 1.2.3
git -C "$repo" switch -q main
git -C "$repo" commit -q --allow-empty -m "local only"
check "release: refused on a main ahead of origin" 1 release patch x VERSION release.yml VERSION

setup VERSION 1.2.3
ci_tag v1.2.4
git -C "$repo" switch -q main
git -C "$repo" commit -q --allow-empty -m "unpushed work on the local main"
local_main=$(git -C "$repo" rev-parse main)
git -C "$repo" switch -q feat
check "release: a local main with unpushed commits does not stop it" 0 release patch x VERSION release.yml VERSION
expect "release: the local main is left as it was" test "$(git -C "$repo" rev-parse main)" = "$local_main"
expect "release: continues detached on origin/main" test "$(git -C "$repo" rev-parse --abbrev-ref HEAD)" = HEAD

setup VERSION 1.2.3
ci_tag v2.0.0
check "release: major" 0 release major x VERSION release.yml VERSION
expect "release: 2.0.0" test "$(git -C "$origin" show feat:VERSION)" = 2.0.0

setup VERSION 1.2.3
echo work.txt >"$STUB/extra"
check "release: refused when _write-version touches a file outside the list" 1 release patch x VERSION release.yml VERSION
expect "release: nothing pushed" not_logged "gh pr create"

setup VERSION 1.2.3
echo 1 >"$STUB/watch"
check "release: a failed release run fails" 1 release patch x VERSION release.yml VERSION

setup VERSION 1.2.3
check "release: unknown level" 1 release huge x VERSION release.yml VERSION

setup backend/package.json 1.4.22
ci_tag v1.4.23
check "release: package.json in a subdirectory" 0 release patch reauth-login backend/package.json release.yml backend/package.json
expect "release: package.json at 1.4.23" test "$(git -C "$origin" show feat:backend/package.json | jq -r .version)" = 1.4.23

setup pyproject.toml 1.10.0
ci_tag v1.10.1
check "release: pyproject.toml" 0 release patch x pyproject.toml release.yml pyproject.toml
expect "release: [project] version at 1.10.1" grep -qx 'version = "1.10.1"' <(git -C "$origin" show feat:pyproject.toml)
expect "release: other tables untouched" grep -qx 'version = "9.9.9"' <(git -C "$origin" show feat:pyproject.toml)

# Several release projects in one repository.
setup VERSION 1.2.3
mkdir -p "$repo/migrator" && echo 0.3.5 >"$repo/migrator/VERSION"
git -C "$repo" add -A && git -C "$repo" commit -q -m "a second project"
git -C "$repo" push -q origin feat
git -C "$repo" switch -q main && git -C "$repo" merge -q --ff-only feat && git -C "$repo" push -q origin main && git -C "$repo" switch -q feat
echo "change" >>"$repo/work.txt" && git -C "$repo" commit -q -am "more work"
check "merge: several version files, none changed" 0 merge VERSION,migrator/VERSION
echo 0.3.6 >"$repo/migrator/VERSION" && git -C "$repo" commit -q -am "bump the second project by hand"
check "merge: refused when the second version file changes" 1 merge VERSION,migrator/VERSION

setup VERSION 1.2.3
ci_tag db-v1.2.4
export TAG_PREFIX=db-v
check "release: TAG_PREFIX names the tag" 0 release patch platform-db VERSION release-db.yml VERSION
unset TAG_PREFIX
expect "release: title with the prefixed tag" logged "gh pr create --base main --head feat --title release platform-db db-v1.2.4"
expect "release: the prefixed tag fetched" git -C "$repo" rev-parse --verify refs/tags/db-v1.2.4

setup package.json 1.0.9
ci_tag 1.0.10
export TAG_PREFIX=
check "release: an empty TAG_PREFIX tags the bare version" 0 release patch widget-label package.json build-publish.yml package.json
unset TAG_PREFIX
expect "release: title with the bare version" logged "gh pr create --base main --head feat --title release widget-label 1.0.10"
expect "release: the bare tag fetched" git -C "$repo" rev-parse --verify refs/tags/1.0.10

setup VERSION 1.2.3
ci_tag v1.2.4
export WRITE_VERSION=_write-db-version
check "release: WRITE_VERSION names the project's recipe" 0 release patch x VERSION release.yml VERSION
unset WRITE_VERSION
expect "release: the project's recipe was called" logged "just _write-db-version 1.2.4"

# ---- wrong starts, said plainly
setup VERSION 1.2.3
touch "$STUB/noauth"
check "release: refused when gh cannot use GitHub" 1 release patch x VERSION release.yml VERSION
expect "release: says to check the gh login" said "gh auth status"
expect "release: nothing pushed when gh cannot use GitHub" not_logged "gh pr create"
GH_TOKEN=stale check "merge: an exported GH_TOKEN is named" 1 merge VERSION
expect "merge: says to unset it" said "unset GH_TOKEN"

setup VERSION 1.2.3
git -C "$repo" switch -q main
git -C "$repo" commit -q --allow-empty -m "on origin only"
git -C "$repo" push -q origin main
git -C "$repo" reset -q --hard HEAD~1
check "release: refused on a main behind origin" 1 release patch x VERSION release.yml VERSION
expect "release: says to pull" said "1 commit(s) behind origin/main"

setup VERSION 1.2.3
git -C "$repo" switch -q main
git -C "$repo" commit -q --allow-empty -m "local only work"
check "release: a main ahead of origin is explained" 1 release patch x VERSION release.yml VERSION
expect "release: lists the local commits" said "local only work"
expect "release: says how to move them onto a branch" said "git branch -f main origin/main"

setup VERSION 1.2.3
git -C "$repo" switch -q --detach main
check "release: refused on a detached HEAD" 1 release patch x VERSION release.yml VERSION
expect "release: says HEAD is detached" said "HEAD is detached"

setup VERSION 1.2.3
git -C "$repo" switch -q main
echo c >>"$repo/work.txt"
git -C "$repo" commit -q -am "someone else's fix"
git -C "$repo" push -q origin main
git -C "$repo" switch -q feat
check "release: refused when the branch lacks origin/main" 1 release patch x VERSION release.yml VERSION
expect "release: names the missing commits" said "someone else's fix"
expect "release: says to rebase" said "git rebase origin/main"

# ---- a run whose wait broke off, run again
setup VERSION 1.2.3
echo 1.2.4 >"$repo/VERSION"
git -C "$repo" commit -q -am "release x v1.2.4"
head=$(git -C "$repo" rev-parse HEAD)
sha=$(squash_onto_main "release x v1.2.4 (#7)")
echo "7 $head $sha release x v1.2.4" >"$STUB/merged"
ci_tag v1.2.4
check "release again: the merged release is not released twice" 0 release patch x VERSION release.yml VERSION
expect "release again: says it is published already" said "published and tagged already"
expect "release again: no pull request, no bump" not_logged "gh pr create"
expect "release again: no _write-version" not_logged "just _write-version"
expect "release again: back on main" test "$(git -C "$repo" rev-parse --abbrev-ref HEAD)" = main
expect "release again: the merged branch is gone" test -z "$(git -C "$repo" branch --list feat)"

setup VERSION 1.2.3
echo 1.2.4 >"$repo/VERSION"
git -C "$repo" commit -q -am "release x v1.2.4"
head=$(git -C "$repo" rev-parse HEAD)
sha=$(squash_onto_main "release x v1.2.4 (#7)")
echo "7 $head $sha release x v1.2.4" >"$STUB/merged"
echo "$repo v1.2.4" >"$STUB/watchtag"
check "release again: follows the release run still going" 0 release patch x VERSION release.yml VERSION
expect "release again: looks the run up on the merge commit" logged "gh run list --workflow release.yml --commit $sha"
expect "release again: watches it" logged "gh run watch 42 --exit-status"
expect "release again: the tag fetched" git -C "$repo" rev-parse --verify refs/tags/v1.2.4
expect "release again: still no pull request" not_logged "gh pr create"

setup VERSION 1.2.3
head=$(git -C "$repo" rev-parse HEAD)
sha=$(squash_onto_main "fix the widget (#39)")
echo "39 $head $sha fix the widget" >"$STUB/merged"
ci_tag v1.2.4
check "release: a branch merged without a release releases main" 0 release patch x VERSION release.yml VERSION
expect "release: says main is released instead" said "releasing main, which holds it"
expect "release: the release branch comes from main" logged "gh pr create --base main --head release/v1.2.4 --title release x v1.2.4"
expect "release: the merged branch is gone" test -z "$(git -C "$repo" branch --list feat)"

setup VERSION 1.2.3
head=$(git -C "$repo" rev-parse HEAD)
sha=$(squash_onto_main "fix the widget (#39)")
echo "39 $head $sha fix the widget" >"$STUB/merged"
echo d >>"$repo/work.txt"
git -C "$repo" commit -q -am "after the merge"
check "release: a merged branch with commits since is refused" 1 release patch x VERSION release.yml VERSION
expect "release: says to rebase them" said "has commits since"
expect "release: the branch stays" test -n "$(git -C "$repo" branch --list feat)"
expect "release: nothing pushed" not_logged "gh pr create"

setup VERSION 1.2.3
head=$(git -C "$repo" rev-parse HEAD)
sha=$(squash_onto_main "fix the widget (#39)")
echo "39 $head $sha fix the widget" >"$STUB/merged"
check "merge again: a merged branch has nothing to do" 0 merge VERSION
expect "merge again: says so" said "merged already, as #39"
expect "merge again: back on main" test "$(git -C "$repo" rev-parse --abbrev-ref HEAD)" = main

# ---- a dropped connection
setup VERSION 1.2.3
ci_tag v1.2.4
echo 3 >"$STUB/viewfail"
check "release: a few dropped polls do not end the wait" 0 release patch x VERSION release.yml VERSION
expect "release: still published" said "v1.2.4 published and tagged by CI"

setup VERSION 1.2.3
echo 99 >"$STUB/viewfail"
check "release: a lasting outage ends the wait, saying how to go on" 1 release patch x VERSION release.yml VERSION
expect "release: says to run it again" said "run this again to follow it"

setup VERSION 1.2.3
ci_tag v1.2.4
echo 1 >"$STUB/watch"
echo "completed success" >"$STUB/runstate"
check "release: a dropped watch of a run that succeeded is a success" 0 release patch x VERSION release.yml VERSION

[ "$fail" = 0 ] && echo "all pr.sh tests passed"
exit "$fail"
