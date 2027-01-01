#!/usr/bin/env bash
# Release DocumentServer and DesktopEditors with one version, tagged across all submodules.
#
#   release.sh prepare <version> [--products both|ds|de] [--since <tag>] [--no-bump] [--dry-run]
#   release.sh tag     <version> [--products both|ds|de] [--dry-run]
#   release.sh forward-port <version> [--products both|ds|de] [--dry-run]
#   release.sh check
#   release.sh notes
#
# Needs git and an authenticated gh (GH_TOKEN) with write access to every repo involved.
set -euo pipefail

OWNER=Euro-Office

die() { echo "error: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }

usage() {
  sed -n '4,8p' "$0" | sed 's/^# *//' >&2
  exit 2
}

product() {
  case $1 in
    ds) echo "DocumentServer VERSION" ;;
    de) echo "DesktopEditors VERSION.txt" ;;
    *) die "unknown product: $1" ;;
  esac
}

# 9.3.7, a prerelease 9.3.7-rc.1 or a patch build 9.3.7-1 (build number 1, 0 is the plain release).
valid_version() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z]+\.[0-9]+|-[1-9][0-9]*)?$ ]]; }
# A numeric suffix (v9.3.7-1) is a patch build of a stable release.
is_stable() { [[ $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ ]]; }
is_patch() { [[ $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]]; }
# Only X.Y.0 and its rounds may start from main, later patch versions and patch builds need stable-X.Y.
needs_branch() { [[ $1 =~ ^v[0-9]+\.[0-9]+\.([0-9]+) ]] && { [ "${BASH_REMATCH[1]}" != 0 ] || is_patch "$1"; }; }

# stdin: tags. Prints the highest release below <tag>, so a 9.3.10 after 9.4.0 compares against 9.3.9.
# A stable release compares against the previous stable one.
previous_tag() {
  local re='v[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?' key t
  is_stable "$1" || re='v[0-9]+\.[0-9]+\.[0-9]+(-[0-9a-z.]+)?'
  key=$(version_key "$1")
  { grep -Ex "$re" || true; } | while read -r t; do echo "$(version_key "$t") $t"; done |
    awk -v k="$key" '($1 "") < (k "") { print }' | sort | tail -n 1 | cut -d ' ' -f 2
}

# One long-lived branch per minor version: 9.3.6-rc.1, 9.3.7 and 9.3.7-1 all release from stable-9.3.
release_branch() { local v=${1%%-*}; echo "stable-${v%.*}"; }

# Sortable key of 9.3.7, v9.3.7-rc.1 or 9.3.7-1: prereleases sort before the release, patch builds after it.
version_key() {
  awk -v v="${1#v}" 'BEGIN {
    if (!match(v, /^[0-9]+\.[0-9]+\.[0-9]+/)) exit 1
    split(substr(v, 1, RLENGTH), n, "."); s = substr(v, RLENGTH + 1); b = s; sub(/^-[a-z]*\.?/, "", b)
    printf "%06d%06d%06d%d%06d\n", n[1], n[2], n[3], s !~ /^-[a-z]/, b
  }'
}

slug() { sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##; s#/$##' <<<"$1"; }

# The resolved SHA is cached per repo so shared submodules get the same commit in every product.
# <ref> is HEAD, or refs/heads/$BRANCH once the first tag of the version created the release branch.
pin() {
  local slug=$1 ref=$2 sha
  sha=$(awk -v s="$slug" '$1 == s { print $2 }' "$WORK/pins")
  if [ -z "$sha" ]; then
    sha=$(git ls-remote "https://github.com/$slug.git" "$ref" | awk -v r="$ref" '$2 == r { print $1 }')
    [ -n "$sha" ] || die "cannot resolve $ref of $slug"
    echo "$slug $sha" >>"$WORK/pins"
  fi
  echo "$sha"
}

# One retry, so a single empty API response does not abort a release.
gh_retry() { gh "$@" || { sleep 5; gh "$@"; }; }

# Appends "<name><TAB><PR line>" to <out>.prs and a compare link to <out>.compare.
collect_notes() {
  local out=$1 name=$2 slug=$3 old=$4 new=$5 prev=$6
  [ "$old" != "$new" ] || return 0
  if [ -z "$old" ]; then
    echo "* $name: added at <https://github.com/$slug/commit/${new:0:12}>" >>"$out.compare"
    return
  fi
  echo "* $name: <https://github.com/$slug/compare/${old:0:12}...${new:0:12}>" >>"$out.compare"
  if gh api "repos/$slug/git/ref/tags/$prev" >/dev/null 2>&1; then
    gh api -X POST "repos/$slug/releases/generate-notes" \
      -f tag_name="$TAG" -f target_commitish="$new" -f previous_tag_name="$prev" --jq .body
  else
    # The submodule lacks the product's previous tag (DesktopEditors tagged them v9.3.5-2-desktop):
    # list the merged PRs of the pinned range instead.
    gh_retry api "repos/$slug/compare/$old...$new" --paginate --jq '.commits[].sha' | while read -r sha; do
      gh_retry api "repos/$slug/commits/$sha/pulls" --jq '.[] | select(.merged_at) | "* \(.title) by @\(.user.login) in \(.html_url)"'
    done | awk '!seen[$0]++'
  fi | awk -v n="$name" '/^\* .+ by @[^ ]+ in https:\/\/github\.com\/[^ ]+\/pull\/[0-9]+$/ { print n "\t" substr($0, 3) }' |
    credit_backports "$slug" >>"$out.prs"
}

# stdin: head branch, title and body of a PR. Prints the number of the PR it backports, if any.
original_pr() { { grep -oE '^backport/[0-9]+/|[Bb]ackport of (PR )?#[0-9]+' || true; } | sed -n 1p | tr -cd '0-9'; }

# stdin: "<name><TAB><title> by @user in <url>". Credits a backport, opened by the bot or by hand,
# to the author of the original PR: from its backport/<N>/ branch or "Backport of #N".
credit_backports() {
  local slug=$1 line orig author
  while IFS= read -r line; do
    if [[ ${line#*$'\t'} =~ \[stable-|[Bb]ackport ]] &&
      orig=$(gh_retry api "repos/$slug/pulls/${line##*/pull/}" --jq '.head.ref, .title, .body // ""' </dev/null | original_pr) &&
      [ -n "$orig" ] && author=$(gh_retry api "repos/$slug/pulls/$orig" --jq .user.login </dev/null) && [ -n "$author" ]; then
      line=$(sed -E "s# by @[^ ]+ in (https://[^ ]+)\$# by @$author in \1#" <<<"$line")
    fi
    printf '%s\n' "$line"
  done
}

# [repo#N](url) links and plain author names, so neither cross-references nor mentions notify anyone.
pr_links() { sed -E 's#by @([^ ]+) in (https://github\.com/[^/ ]+/([^/ ]+)/pull/([0-9]+))$#by \1 in [\3\#\4](\2)#'; }

# stdin: "<repo><TAB><PR title> by @user in <url>". Groups by the conventional commit type of the title.
# A <tag> in a title goes in backticks, so Markdown does not take it for HTML.
group_notes() {
  awk -F '\t' '
    function code_tags(s,   n, part, i, r) {
      n = split(s, part, "`"); r = ""
      for (i = 1; i <= n; i++) {
        # Odd parts are outside code spans.
        if (i % 2) gsub(/<[^<>]*>/, "`&`", part[i])
        r = r (i > 1 ? "`" : "") part[i]
      }
      return r
    }
    {
      # Backport PRs carry the target branch in the title.
      sub(/^\[stable-[0-9.]+\] /, "", $2); sub(/ \[stable-[0-9.]+\] by @/, " by @", $2)
      group = "other"; line = $2
      if (match($2, /^[a-z]+(\([^)]*\))?!?: /)) {
        head = substr($2, 1, RLENGTH - 2); rest = substr($2, RLENGTH + 1); scope = ""
        if (head ~ /!$/) { group = "breaking"; sub(/!$/, "", head) }
        if (match(head, /\(.*\)/)) { scope = substr(head, RSTART + 1, RLENGTH - 2) ": "; head = substr(head, 1, RSTART - 1) }
        # Renovate titles runtime dependency bumps fix(deps), those are not bug fixes.
        if (group != "breaking" && scope != "deps: " && (head == "feat" || head == "fix" || head == "perf")) group = head
        if (group != "other") line = scope rest
      }
      out[group] = out[group] "* " $1 ": " code_tags(line) "\n"
    }
    END {
      n = split("breaking feat fix perf other", order, " ")
      title["breaking"] = "Breaking changes"; title["feat"] = "Features"; title["fix"] = "Bug fixes"
      title["perf"] = "Performance"; title["other"] = "Other changes"
      for (i = 1; i <= n; i++) if (order[i] in out) printf "### %s\n\n%s\n", title[order[i]], out[order[i]]
    }'
}

# <file>: "<slug> <sha>" lines, sorted and unique.
check_shared() {
  if awk '{ print $1 }' "$1" | uniq -d | grep -q .; then
    awk 'NR == FNR { n[$1]++; next } n[$1] > 1' "$1" "$1" >&2
    die "shared submodules point at different commits"
  fi
}

status() { gh api -i "$@" 2>/dev/null | head -n 1 | awk '{ print $2 }' || true; }

# Probes write access without changing anything. stdin: "<slug> [product]" lines.
# A product also needs pull requests: a PR from a missing branch fails validation (422) only if allowed.
check_access() {
  local slug kind contents pulls bad=false
  while read -r slug kind; do
    contents=$(status -X POST "repos/$slug/releases/generate-notes" -f tag_name=v0.0.0-access-check.1)
    pulls=-
    [ "$kind" != product ] || pulls=$(status -X POST "repos/$slug/pulls" -f head=release-access-check -f base=main -f title="access check")
    if [ "$contents" = 200 ] && [[ $pulls == - || $pulls == 422 ]]; then
      log "$slug: ok"
    else
      echo "$slug: contents write -> HTTP $contents, pull requests write -> HTTP $pulls" >&2
      bad=true
    fi
  done
  ! $bad || die "token is missing write access, see above"
}

cmd_check() {
  local repo gitmodules="$WORK/gitmodules"
  for repo in DocumentServer DesktopEditors; do
    echo "$OWNER/$repo product"
    gh api "repos/$OWNER/$repo/contents/.gitmodules" -H 'Accept: application/vnd.github.raw' >"$gitmodules"
    git config -f "$gitmodules" --get-regexp '^submodule\..*\.url$' | while read -r _ url; do slug "$url"; done
  done | sort -u -k1,1 | check_access
}

# Inserts the section of <tag> above the first older release, or appends it.
insert_changelog() {
  local file=$1 section=$2 key k n h line=""
  key=$(version_key "$3")
  while IFS=: read -r n h; do
    k=$(version_key "${h#\#\# }") || continue
    if [[ $k < $key ]]; then line=$n; break; fi
  done < <(grep -n '^## ' "$file")
  if [ -n "$line" ]; then
    { head -n $((line - 1)) "$file"; cat "$section"; tail -n +"$line" "$file"; } >"$file.new"
  else
    { cat "$file"; echo; cat "$section"; } >"$file.new"
  fi
  mv "$file.new" "$file"
}

# stdin: a changelog. Prints the section of <tag>.
changelog_section() { awk -v h="## $1" '/^## / { on = $0 == h } on'; }

# Keeps the existing trailing-newline style of the version file.
write_version() { if [ -n "$(tail -c 1 "$1")" ]; then printf '%s' "$2" >"$1"; else echo "$2" >"$1"; fi; }

# Inserts the section below the file's top-level heading, keeping an existing one.
prepend_changelog() {
  local file=$1 section=$2 header="# Changelog" rest=""
  if [ -f "$file" ]; then
    if head -n 1 "$file" | grep -q '^# '; then
      header=$(head -n 1 "$file")
      rest=$(sed 1d "$file" | sed '/./,$!d')
    else
      rest=$(cat "$file")
    fi
  fi
  { echo "$header"; echo; cat "$section"; [ -z "$rest" ] || echo "$rest"; } >"$file.new"
  mv "$file.new" "$file"
}

# Clones the product, pins its submodules in the index and writes the changelog section.
# Writes the branch the release PR targets to <repo>.base.
notes_product() {
  local repo=$1 dir="$WORK/$1" out="$WORK/$1" prev path url sub old new ref=HEAD base=main section="$WORK/$1.section.md" rc=0
  # Exit code 2 means no such branch; anything else must not silently fall back to main.
  git ls-remote --exit-code "https://github.com/$OWNER/$repo.git" "refs/heads/$BRANCH" >/dev/null || rc=$?
  case $rc in
    0) ref=refs/heads/$BRANCH base=$BRANCH ;;
    2) ! needs_branch "$TAG" || die "$repo: $TAG needs $BRANCH, the first tag of ${BRANCH#stable-}.0 creates it (or by hand, see README.md)" ;;
    *) die "$repo: cannot look up $BRANCH" ;;
  esac
  echo "$base" >"$out.base"
  log "$repo: cloning $base"
  gh repo clone "$OWNER/$repo" "$dir" -- -q --depth 1 --no-tags --branch "$base"
  git -C "$dir" fetch -q --depth 1 origin 'refs/tags/v*:refs/tags/v*'

  prev=${SINCE:-$(git -C "$dir" for-each-ref --sort=-creatordate --format='%(refname:short)' refs/tags | previous_tag "$TAG")}
  log "$repo: changes since ${prev:-<none>}"
  [ -n "$prev" ] || die "$repo: no previous release tag, pass --since"

  : >"$out.prs"
  : >"$out.compare"
  collect_notes "$out" "$repo" "$OWNER/$repo" "$(git -C "$dir" rev-parse "$prev^{commit}")" "$(git -C "$dir" rev-parse HEAD)" "$prev"

  while read -r _ path; do
    url=$(git -C "$dir" config -f .gitmodules "submodule.$path.url")
    sub=$(slug "$url")
    old=$(git -C "$dir" ls-tree "$prev" -- "$path" | awk '{ print $3 }')
    if $BUMP; then
      new=$(pin "$sub" "$ref")
    else
      new=$(git -C "$dir" ls-tree HEAD -- "$path" | awk '{ print $3 }')
      echo "$sub $new" >>"$WORK/pins"
    fi
    log "$repo: $path -> $new"
    git -C "$dir" update-index --cacheinfo "160000,$new,$path"
    collect_notes "$out" "$path" "$sub" "$old" "$new" "$prev"
  done < <(git -C "$dir" config -f .gitmodules --get-regexp '^submodule\..*\.path$')

  {
    echo "## $TAG"
    echo
    group_notes <"$out.prs" | pr_links
    if [ -s "$out.compare" ]; then
      echo "### Compare to $prev"
      echo
      cat "$out.compare"
    else
      echo "No changes since $prev."
    fi
    echo
  } >"$section"
}

prepare_product() {
  local repo=$1 vfile=$2 dir="$WORK/$1"
  notes_product "$repo"
  git -C "$dir" checkout -q -b "release/$TAG"
  write_version "$dir/$vfile" "$VERSION"
  prepend_changelog "$dir/CHANGELOG.md" "$WORK/$repo.section.md"
  git -C "$dir" add "$vfile" CHANGELOG.md
  git -C "$dir" commit -q -s -m "chore(release): $TAG"
}

cmd_prepare() {
  local p repo vfile url urls=() reran=false
  for p in $PRODUCTS; do
    read -r repo vfile < <(product "$p")
    git ls-remote --exit-code --tags "https://github.com/$OWNER/$repo.git" "refs/tags/$TAG" >/dev/null &&
      die "$repo already has tag $TAG"
  done

  for p in $PRODUCTS; do
    read -r repo vfile < <(product "$p")
    prepare_product "$repo" "$vfile"
  done
  # Only --no-bump can disagree: it keeps what each product points at.
  sort -u "$WORK/pins" -o "$WORK/pins"
  check_shared "$WORK/pins"

  if $DRY_RUN; then
    for p in $PRODUCTS; do
      read -r repo _ < <(product "$p")
      git --no-pager -C "$WORK/$repo" show --stat --format='%h %s' HEAD
      cat "$WORK/$repo.section.md"
    done
    log "dry run, nothing pushed. Work tree kept in $WORK"
    return
  fi

  for p in $PRODUCTS; do
    read -r repo _ < <(product "$p")
    git -C "$WORK/$repo" push -q --force origin "release/$TAG"
    if url=$(gh pr view "release/$TAG" -R "$OWNER/$repo" --json url --jq .url 2>/dev/null); then
      gh pr edit "$url" --body-file "$WORK/$repo.section.md" >/dev/null
      reran=true
    else
      url=$(gh pr create -R "$OWNER/$repo" --base "$(cat "$WORK/$repo.base")" --head "release/$TAG" \
        --title "chore(release): $TAG" --body-file "$WORK/$repo.section.md")
    fi
    log "$repo: $url"
    urls+=("$url")
  done

  if [ ${#urls[@]} -eq 2 ] && ! $reran; then
    gh pr comment "${urls[0]}" --body "Released together with ${urls[1]}" >/dev/null
    gh pr comment "${urls[1]}" --body "Released together with ${urls[0]}" >/dev/null
  fi
}

# Rounds from a stable branch never reach main: copy their changelog section to main.
# main keeps its own version, the next minor or major.
cmd_forward_port() {
  local p repo dir url
  for p in $PRODUCTS; do
    read -r repo _ < <(product "$p")
    dir="$WORK/$repo"
    gh api "repos/$OWNER/$repo/contents/CHANGELOG.md?ref=$TAG" -H 'Accept: application/vnd.github.raw' |
      changelog_section "$TAG" >"$WORK/$repo.section.md"
    [ -s "$WORK/$repo.section.md" ] || die "$repo: CHANGELOG.md of $TAG has no section $TAG"
    gh repo clone "$OWNER/$repo" "$dir" -- -q --depth 1 --branch main
    git -C "$dir" checkout -q -b "forward-port/$TAG"
    [ -f "$dir/CHANGELOG.md" ] || die "$repo: main has no CHANGELOG.md"
    grep -qxF "## $TAG" "$dir/CHANGELOG.md" || insert_changelog "$dir/CHANGELOG.md" "$WORK/$repo.section.md" "$TAG"
    if git -C "$dir" diff --quiet; then
      log "$repo: main already has $TAG"
      continue
    fi
    git -C "$dir" commit -q -a -s -m "chore(release): forward-port $TAG to main"
    if $DRY_RUN; then
      git --no-pager -C "$dir" show --format='%h %s' HEAD
      continue
    fi
    git -C "$dir" push -q --force origin "forward-port/$TAG"
    url=$(gh pr view "forward-port/$TAG" -R "$OWNER/$repo" --json url --jq .url 2>/dev/null) ||
      url=$(gh pr create -R "$OWNER/$repo" --base main --head "forward-port/$TAG" \
        --title "chore(release): forward-port $TAG to main" \
        --body "Changelog of $TAG on \`main\`. Release PRs from \`$BRANCH\` do not reach \`main\`.")
    log "$repo: $url"
  done
}

# Changelog of everything that the next release would contain, per product.
cmd_notes() {
  local p repo
  for p in $PRODUCTS; do
    read -r repo _ < <(product "$p")
    notes_product "$repo"
    echo "## $repo"
    sed 1d "$WORK/$repo.section.md"
  done
}

# Prints the commit a tag points to, or nothing if the tag does not exist.
tag_commit() {
  local ref
  ref=$(gh api "repos/$1/git/ref/tags/$TAG" --jq '.object.type + " " + .object.sha' 2>/dev/null) || return 0
  case $ref in
    tag\ *) gh api "repos/$1/git/tags/${ref#tag }" --jq .object.sha ;;
    *) echo "${ref#* }" ;;
  esac
}

cmd_tag() {
  local p repo vfile merge got path sha slug existing gitmodules="$WORK/gitmodules"
  : >"$WORK/subs"
  : >"$WORK/products"
  for p in $PRODUCTS; do
    read -r repo vfile < <(product "$p")
    merge=$(gh pr list -R "$OWNER/$repo" --head "release/$TAG" --state merged --json mergeCommit --jq '.[0].mergeCommit.oid')
    # A dry run may preview an unmerged release PR from its head commit.
    if [ -z "$merge" ] && $DRY_RUN; then
      merge=$(gh pr list -R "$OWNER/$repo" --head "release/$TAG" --state open --json headRefOid --jq '.[0].headRefOid')
      [ -z "$merge" ] || log "$repo: release/$TAG is not merged, previewing its head $merge"
    fi
    [ -n "$merge" ] || die "$repo: no merged PR from release/$TAG"
    got=$(gh api "repos/$OWNER/$repo/contents/$vfile?ref=$merge" -H 'Accept: application/vnd.github.raw' | tr -d '[:space:]')
    [ "$got" = "$VERSION" ] || die "$repo: $vfile is $got at $merge, expected $VERSION"
    echo "$OWNER/$repo $merge" >>"$WORK/products"

    gh api "repos/$OWNER/$repo/contents/.gitmodules?ref=$merge" -H 'Accept: application/vnd.github.raw' >"$gitmodules"
    while read -r path sha; do
      echo "$(slug "$(git config -f "$gitmodules" "submodule.$path.url")") $sha" >>"$WORK/subs"
    done < <(gh api "repos/$OWNER/$repo/git/trees/$merge" --jq '.tree[] | select(.type == "commit") | "\(.path) \(.sha)"')
  done

  sort -u "$WORK/subs" -o "$WORK/subs"
  check_shared "$WORK/subs"

  # Check every tag before creating any, so a mismatch never leaves a partial release.
  cat "$WORK/subs" "$WORK/products" >"$WORK/plan"
  : >"$WORK/todo"
  while read -r slug sha; do
    existing=$(tag_commit "$slug")
    if [ -z "$existing" ]; then
      echo "$slug $sha" >>"$WORK/todo"
    elif [ "$existing" = "$sha" ]; then
      log "$slug: $TAG already at $sha"
    else
      die "$slug: $TAG exists at $existing, expected $sha"
    fi
  done <"$WORK/plan"

  check_access <"$WORK/plan"

  # Products last: their tags start the builds.
  while read -r slug sha; do
    if $DRY_RUN; then
      log "would tag $slug $TAG -> $sha"
      continue
    fi
    sha=$(gh api "repos/$slug/git/tags" -f tag="$TAG" -f message="Release $TAG" -f object="$sha" -f type=commit --jq .sha)
    gh api "repos/$slug/git/refs" -f ref="refs/tags/$TAG" -f sha="$sha" >/dev/null
    log "$slug: tagged $TAG"
  done <"$WORK/todo"

  # The first tag of a minor version branches every repo, so later rounds and patch versions only get what is backported.
  while read -r slug sha; do
    if gh api "repos/$slug/git/ref/heads/$BRANCH" >/dev/null 2>&1; then
      log "$slug: $BRANCH exists"
    elif $DRY_RUN; then
      log "would branch $slug $BRANCH -> $sha"
    else
      gh api "repos/$slug/git/refs" -f ref="refs/heads/$BRANCH" -f sha="$sha" >/dev/null
      log "$slug: created $BRANCH"
    fi
  done <"$WORK/plan"
}

main() {
  if [ "${1:-}" = check ]; then
    WORK=$(mktemp -d)
    cmd_check
    return
  fi
  if [ "${1:-}" = notes ]; then
    # A prerelease placeholder above every version makes previous_tag pick the highest tag of any kind,
    # its missing branch pins default branches.
    TAG=v999999.0.0-next.1 BRANCH=$(release_branch 999999.0.0) BUMP=true PRODUCTS="ds de" SINCE="" WORK=$(mktemp -d)
    : >"$WORK/pins"
    cmd_notes
    return
  fi
  [ $# -ge 2 ] || usage
  local cmd=$1 p
  VERSION=$2
  shift 2
  PRODUCTS="ds de"
  SINCE=""
  DRY_RUN=false
  BUMP=true
  while [ $# -gt 0 ]; do
    case $1 in
      --products) [ "$2" = both ] || PRODUCTS=$2; shift 2 ;;
      --since) SINCE=$2; shift 2 ;;
      --no-bump) BUMP=false; shift ;;
      --dry-run) DRY_RUN=true; shift ;;
      *) usage ;;
    esac
  done
  for p in $PRODUCTS; do product "$p" >/dev/null; done
  valid_version "$VERSION" || die "invalid version: $VERSION (expected e.g. 9.3.6, 9.3.6-rc.1 or 9.3.6-1)"
  TAG="v$VERSION"
  BRANCH=$(release_branch "$VERSION")
  WORK=$(mktemp -d)
  : >"$WORK/pins"

  case $cmd in
    prepare) cmd_prepare ;;
    tag) cmd_tag ;;
    forward-port) cmd_forward_port ;;
    *) usage ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
