#!/usr/bin/env bash
set -euo pipefail

cd "$(realpath "$(dirname "$0")")/../.."

GITHUB_EVENT_NAME="${1:-}"
TARGET_ARCH="${2:-}"
WORKFLOW_PATH="${3:-}"

[[ "${GITHUB_EVENT_NAME}" == "push" ]] || exit 1
[[ -n "${OLD_COMMIT:-}" && -n "${HEAD_COMMIT:-}" && -n "${GITHUB_TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" && -n "${TARGET_ARCH}" && -n "${WORKFLOW_PATH}" ]] || exit 1
[[ "$(git branch --show-current)" == "main" ]] || exit 1

commit_count="$(git rev-list --count --no-merges "${OLD_COMMIT}..${HEAD_COMMIT}" 2>/dev/null || echo 0)"
[[ "${commit_count}" -eq 1 ]] || exit 1

pkg_dir="$(
	git diff-tree --no-commit-id --name-only -r "${OLD_COMMIT}" "${HEAD_COMMIT}" \
		| awk -F/ '{print (NF >= 2 ? $1"/"$2 : $0)}' \
		| sort -u
)"
case "${pkg_dir}" in
	tur-chromium/chromium-stable-host-tools)
		expected_asset_glob="chromium-stable-host-tools-*-${TARGET_ARCH}.tar.zst"
		;;
	tur-chromium/chromium-stable)
		expected_asset_glob="chromium-v*-linux-${TARGET_ARCH}.zip"
		;;
	*)
		exit 1
		;;
esac

if ! run_id="$(GH_TOKEN="${GITHUB_TOKEN}" .github/scripts/verify_autoupdate_run.sh "${HEAD_COMMIT}" "${WORKFLOW_PATH}")"; then
	exit 1
fi

artifact_url="$(
	curl -fsSL \
		-H "Authorization: token ${GITHUB_TOKEN}" \
		-H "Accept: application/vnd.github+json" \
		"https://api.github.com/repos/${GITHUB_REPOSITORY}/actions/runs/${run_id}/artifacts" \
		| jq -r --arg prefix "debs-${TARGET_ARCH}-" \
			'[.artifacts[]? | select(.expired == false and (.name | startswith($prefix)))] | sort_by(.created_at) | last | .archive_download_url // empty'
)"
if [[ -z "${artifact_url}" ]]; then
	echo "No matching artifact debs-${TARGET_ARCH}* found in run ${run_id}." >&2
	exit 1
fi

echo "Reusing autoupdate build artifacts from https://github.com/${GITHUB_REPOSITORY}/actions/runs/${run_id}"
artifact_zip="${HOME}/.termux-build/_cache/artifact-${run_id}.zip"
mkdir -p "$(dirname "${artifact_zip}")" output artifacts
rm -f "${artifact_zip}"

curl \
	--fail \
	--show-error \
	--location \
	-H "Authorization: token ${GITHUB_TOKEN}" \
	"${artifact_url}" \
	--output "${artifact_zip}"

unzip -p "${artifact_zip}" '*.tar' \
	| tar xvf - --wildcards --strip-components=1 -C output 'debs/*' --exclude='*.txt' --exclude='.placeholder'
unzip -o "${artifact_zip}" "${expected_asset_glob}" -d artifacts
if ! compgen -G "artifacts/${expected_asset_glob}" >/dev/null; then
	echo "Expected release asset '${expected_asset_glob}' not found in artifact from run ${run_id}." >&2
	exit 1
fi

echo "skip-building=true" >> "${GITHUB_OUTPUT:-/dev/null}"
echo "::notice::Reusing autoupdate branch build artifacts from workflow run ${run_id}; building is skipped."
