#!/usr/bin/env bash
# Mirror every branch and tag of the checked-out GitHub repository to GitLab.
#
# Environment:
#   GITLAB_TOKEN  access token with write_repository scope (required unless
#                 GITLAB_URL is given)
#   GITLAB_REPO   "namespace/project" on gitlab.com
#   GITLAB_URL    full remote URL; overrides the two above (used by tests)
#   FORCE         "true" to force-push (overwrite diverged GitLab refs)
#
# Refs are pushed without force by default, so a ref that GitLab has and we do
# not is reported instead of being overwritten. One rejected ref does not stop
# the others: each class (branches, tags) is pushed on its own and the script
# exits non-zero at the end if anything was refused.

set -uo pipefail
export GIT_TERMINAL_PROMPT=0

url="${GITLAB_URL:-}"
if [[ -z $url ]]; then
	if [[ -z ${GITLAB_TOKEN:-} ]]; then
		echo "::error::The GITLAB_TOKEN secret is not set (Settings > Secrets and variables > Actions)."
		exit 1
	fi
	if [[ -z ${GITLAB_REPO:-} ]]; then
		echo "::error::GITLAB_REPO is not set."
		exit 1
	fi
	url="https://oauth2:${GITLAB_TOKEN}@gitlab.com/${GITLAB_REPO}.git"
fi

# Never echo the token, even if git quotes the URL in an error message.
scrub() {
	if [[ -n ${GITLAB_TOKEN:-} ]]; then
		sed "s/${GITLAB_TOKEN//\//\\/}/***/g"
	else
		cat
	fi
}

force=()
if [[ ${FORCE:-} == "true" ]]; then
	force=(--force)
	echo "FORCE is on: diverged GitLab refs will be overwritten."
fi

git remote remove gitlab 2>/dev/null || true
git remote add gitlab "$url"

# actions/checkout leaves only the triggering ref as a local branch; the rest
# are origin/* remote-tracking refs. Map each of those to a branch on GitLab
# (skipping the symbolic origin/HEAD).
mapfile -t branch_specs < <(
	git for-each-ref --format='%(refname)' refs/remotes/origin |
		grep -v '^refs/remotes/origin/HEAD$' |
		sed -E 's#^refs/remotes/origin/(.*)$#\0:refs/heads/\1#'
)
if [[ ${#branch_specs[@]} -eq 0 ]]; then
	echo "::error::No branches found to mirror (was the repository checked out with fetch-depth: 0?)"
	exit 1
fi

status=0
out=$(mktemp)
trap 'rm -f "$out"' EXIT

echo "Pushing ${#branch_specs[@]} branch(es)..."
if ! git push "${force[@]}" gitlab "${branch_specs[@]}" >"$out" 2>&1; then
	status=1
fi
scrub <"$out"

echo "Pushing tags..."
tags_out=$(mktemp)
if ! git push "${force[@]}" gitlab 'refs/tags/*:refs/tags/*' >"$tags_out" 2>&1; then
	status=1
fi
scrub <"$tags_out"
cat "$tags_out" >>"$out"
rm -f "$tags_out"

if [[ $status -ne 0 ]]; then
	echo
	if grep -qi 'force push.*protected\|protected branch\|protected tag' "$out"; then
		cat <<'MSG'
::error::GitLab refused the push: the target ref is protected.
  GitLab protects the default branch by default and rejects non-fast-forward
  (force) pushes to it. If GitLab's branch has history that is not on GitHub,
  mirroring it needs a one-time overwrite:
    1. GitLab: Settings > Repository > Protected branches > master >
       enable "Allow force push" (or unprotect the branch).
    2. GitHub: Actions > "Mirror to GitLab" > Run workflow > force = true.
    3. Turn the protection back on in GitLab. Normal runs never force.
MSG
	elif grep -qi 'non-fast-forward\|fetch first\|\[rejected\]' "$out"; then
		cat <<'MSG'
::error::GitLab has commits that GitHub does not (diverged history).
  Run the workflow manually with force = true to overwrite GitLab with GitHub
  (GitLab must allow force push on the branch; see the protected-branch
  settings under Settings > Repository).
MSG
	elif grep -qi '401\|403\|authentication\|denied\|not found' "$out"; then
		echo "::error::GitLab rejected the credentials or the project was not found. Check that GITLAB_TOKEN has write_repository scope and that GITLAB_REPO ($GITLAB_REPO) is correct."
	else
		echo "::error::Mirroring to GitLab failed; see the output above."
	fi
fi

exit "$status"
