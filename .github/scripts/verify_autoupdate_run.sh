#!/usr/bin/env bash
set -euo pipefail

COMMIT_SHA="${1:-}"
WORKFLOW_PATH="${2:-}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"

if [[ -z "${COMMIT_SHA}" || -z "${WORKFLOW_PATH}" ]]; then
	echo "Usage: $0 COMMIT_SHA WORKFLOW_PATH" >&2
	exit 1
fi

commit_json="$(gh api "repos/${GITHUB_REPOSITORY}/commits/${COMMIT_SHA}")"
author="$(jq -r '.author.login // empty' <<< "${commit_json}")"
if [[ "${author}" != "tur-ci-release-bot[bot]" ]]; then
	echo "Commit ${COMMIT_SHA} is not authored by the release bot." >&2
	exit 1
fi

prefix="Built-By: https://github.com/${GITHUB_REPOSITORY}/actions/runs/"
built_by="$(jq -r '.commit.message | split("\n")[] | select(startswith("Built-By: "))' <<< "${commit_json}" | tail -n 1)"
if [[ "${built_by}" != "${prefix}"* ]]; then
	echo "Commit ${COMMIT_SHA} has no valid Built-By trailer." >&2
	exit 1
fi
run_id="${built_by#"${prefix}"}"
if [[ ! "${run_id}" =~ ^[0-9]+$ ]]; then
	echo "Invalid autoupdate run ID: ${run_id}" >&2
	exit 1
fi

mapfile -t changed_files < <(jq -r '.files[]?.filename' <<< "${commit_json}")
if [[ "${#changed_files[@]}" -eq 0 ]]; then
	echo "Commit ${COMMIT_SHA} has no modified files." >&2
	exit 1
fi

pkg_dir=""
for file in "${changed_files[@]}"; do
	if [[ ! "${file}" =~ ^(tur-chromium/(chromium-stable|chromium-stable-host-tools))/ ]]; then
		echo "Commit ${COMMIT_SHA} modifies disallowed path: ${file}" >&2
		exit 1
	fi
	if [[ -z "${pkg_dir}" ]]; then
		pkg_dir="${BASH_REMATCH[1]}"
	elif [[ "${pkg_dir}" != "${BASH_REMATCH[1]}" ]]; then
		echo "An autoupdate commit must modify exactly one package directory." >&2
		exit 1
	fi
done

run_json="$(gh api "repos/${GITHUB_REPOSITORY}/actions/runs/${run_id}")"
valid="$(
	jq -r \
		--arg repo "${GITHUB_REPOSITORY}" \
		--arg workflow_path "${WORKFLOW_PATH}" \
		--arg branch "autoupdate/${pkg_dir}" \
		'(.event == "push" and .head_repository.full_name == $repo and .head_branch == $branch and .path == $workflow_path and .status == "completed" and .conclusion == "success")' \
		<<< "${run_json}"
)"
if [[ "${valid}" != "true" ]]; then
	echo "Workflow run ${run_id} is not the expected successful autoupdate build." >&2
	exit 1
fi

run_head_sha="$(jq -r '.head_sha // empty' <<< "${run_json}")"
if [[ -z "${run_head_sha}" ]]; then
	echo "Workflow run ${run_id} has no head_sha." >&2
	exit 1
fi

run_commit_json="$(gh api "repos/${GITHUB_REPOSITORY}/commits/${run_head_sha}")"
run_author="$(jq -r '.author.login // empty' <<< "${run_commit_json}")"
if [[ "${run_author}" != "tur-ci-release-bot[bot]" ]]; then
	echo "Staging commit ${run_head_sha} is not authored by the release bot." >&2
	exit 1
fi

commit_files_sig="$(jq -c '[.files[]? | {filename, status, sha}] | sort_by(.filename)' <<< "${commit_json}")"
run_files_sig="$(jq -c '[.files[]? | {filename, status, sha}] | sort_by(.filename)' <<< "${run_commit_json}")"
if [[ "${commit_files_sig}" != "${run_files_sig}" ]]; then
	echo "Commit ${COMMIT_SHA} file blobs do not match staging build commit ${run_head_sha}." >&2
	exit 1
fi

echo "${run_id}"
