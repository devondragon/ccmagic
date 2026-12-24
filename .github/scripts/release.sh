#!/usr/bin/env bash
# Tag and publish the version in .claude-plugin/plugin.json as a GitHub release.
#
#   .github/scripts/release.sh            tag, push the tag, create the release
#   .github/scripts/release.sh --dry-run  print the tag, commit, title, and notes
#
# The notes are the version's CHANGELOG.md section. Safe to run again: it does
# nothing when the release exists, and reuses a tag that is already on origin.
# Needs full history and tags (fetch-depth: 0).
set -euo pipefail

MANIFEST=.claude-plugin/plugin.json
PREFIX=ccmagic--v # docs/extensions.md: version ranges resolve against these tags
DRY=${1:-}

fail() { echo "release: $*" >&2; exit 1; }

cd "$(git rev-parse --show-toplevel)"
version=$(jq -r '.version // empty' "$MANIFEST")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "no x.y.z version in $MANIFEST: '$version'"
tag=$PREFIX$version

if [ "$DRY" != --dry-run ] && gh release view "$tag" >/dev/null 2>&1; then
  echo "$tag is already released"
  exit 0
fi

notes=$(awk -v h="## [$version]" 'index($0, h) == 1 {f = 1; next} /^## \[/ {f = 0} f' CHANGELOG.md | sed '/./,$!d')
[ -n "$notes" ] || fail "CHANGELOG.md has no section for $version"

# The commit that set this version, which is older than HEAD when a failed run
# is repeated after later merges.
commit=""
while read -r c; do
  [ "$(git show "$c:$MANIFEST" 2>/dev/null | jq -r .version)" = "$version" ] || break
  commit=$c
done < <(git log --first-parent --format=%H -- "$MANIFEST")
[ -n "$commit" ] || fail "no commit sets $version in $MANIFEST"

# The title takes the PR title without its type, scope, and number. A merge
# commit has the PR title as the first line of its body.
subject=$(git log -1 --format=%s "$commit")
case $subject in "Merge pull request "*) subject=$(git log -1 --format=%b "$commit" | sed -n 1p) ;; esac
subject=$(sed -E 's/^[a-z]+(\([^)]*\))?!?: *//; s/ *\(#[0-9]+\)$//' <<<"$subject")
title="v$version${subject:+: $subject}"

# Every release tag and this one, in version order.
tags=$({ git tag -l "$PREFIX*"; echo "$tag"; } | sort -Vu)
previous=$(awk -v t="$tag" '$0 == t {print p; exit} {p = $0}' <<<"$tags")
latest=false
[ "$(tail -n 1 <<<"$tags")" = "$tag" ] && latest=true

if [ -n "$previous" ]; then
  repo=$(gh repo view --json nameWithOwner -q .nameWithOwner)
  notes+=$'\n\n'"**Full diff:** https://github.com/$repo/compare/$previous...$tag"
fi

if [ "$DRY" = --dry-run ]; then
  printf 'tag: %s\ncommit: %s\ntitle: %s\nlatest: %s\n\n%s\n' "$tag" "$commit" "$title" "$latest" "$notes"
  exit 0
fi

if [ -z "$(git ls-remote --tags origin "refs/tags/$tag")" ]; then
  git rev-parse -q --verify "refs/tags/$tag" >/dev/null ||
    git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
      tag -a "$tag" "$commit" -m "ccmagic $version"
  git push origin "refs/tags/$tag"
fi
gh release create "$tag" --verify-tag --latest="$latest" --title "$title" --notes-file - <<<"$notes"
