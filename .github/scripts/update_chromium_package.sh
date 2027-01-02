#!/usr/bin/env bash
set -euo pipefail

cd "$(realpath "$(dirname "$0")")/../.."

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
EVENT_NAME="${GITHUB_EVENT_NAME:-workflow_dispatch}"
CHROMIUM_DASH_URL="${CHROMIUM_DASH_URL:-https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Linux&num=10&offset=0}"
TARBALLS_REPO="${CHROMIUM_TARBALLS_REPO:-chromium-linux-tarballs/chromium-tarballs}"

read_pkg_var() {
	local build_sh="$1"
	local var_name="$2"
	(
		set +u
		# shellcheck source=/dev/null
		. "${build_sh}"
		printf '%s\n' "${!var_name:-}"
	)
}

host_build_sh="tur-chromium/chromium-stable-host-tools/build.sh"
chromium_build_sh="tur-chromium/chromium-stable/build.sh"

host_version_raw="$(read_pkg_var "${host_build_sh}" TERMUX_PKG_VERSION)"
host_sha256="$(read_pkg_var "${host_build_sh}" TERMUX_PKG_SHA256)"
chromium_version_raw="$(read_pkg_var "${chromium_build_sh}" TERMUX_PKG_VERSION)"
host_version="${host_version_raw#*:}"
chromium_version="${chromium_version_raw#*:}"

if [[ -z "${host_version}" || -z "${chromium_version}" ]]; then
	echo "::error::Failed to read current versions (host-tools='${host_version}', chromium='${chromium_version}')."
	exit 1
fi

requested="$(xargs <<< "${MANUAL_INPUT_PACKAGES:-@all}")"
requested="${requested:-@all}"

if ! active_branches="$(git ls-remote --heads origin 'refs/heads/autoupdate/tur-chromium/chromium-stable*')"; then
	echo "::error::Failed to query active autoupdate branches from origin."
	exit 1
fi
if [[ -n "${active_branches}" ]]; then
	echo "INFO: A Chromium stable autoupdate branch is already active; skipping."
	exit 0
fi

if dpkg --compare-versions "${host_version}" lt "${chromium_version}"; then
	echo "::error::chromium-stable (${chromium_version}) is newer than its host tools (${host_version})."
	exit 1
fi

case "${requested}" in
	"@all")
		if dpkg --compare-versions "${host_version}" gt "${chromium_version}"; then
			pkg_dir="tur-chromium/chromium-stable"
		else
			pkg_dir="tur-chromium/chromium-stable-host-tools"
		fi
		;;
	chromium-stable|tur-chromium/chromium-stable)
		pkg_dir="tur-chromium/chromium-stable"
		;;
	chromium-stable-host-tools|tur-chromium/chromium-stable-host-tools)
		if dpkg --compare-versions "${host_version}" gt "${chromium_version}"; then
			echo "::error::Update chromium-stable to ${host_version} before advancing host-tools again."
			exit 1
		fi
		pkg_dir="tur-chromium/chromium-stable-host-tools"
		;;
	*)
		echo "::error::Expected exactly one of @all, chromium-stable-host-tools, or chromium-stable."
		exit 1
		;;
esac

pkg_name="${pkg_dir##*/}"
build_sh="${pkg_dir}/build.sh"

echo "INFO: Selected ${pkg_dir}; host-tools=${host_version}, chromium=${chromium_version}."

issue_title="Auto update failing for ${pkg_name}"
existing_issue="$(
	gh issue list --repo "${GITHUB_REPOSITORY}" --state open \
		--label "auto update failing" --label "bot" \
		--search "${issue_title} in:title" \
		--json number,title \
		| jq -r --arg title "${issue_title}" '.[] | select(.title == $title) | .number' \
		| head -n 1
)"
if [[ -n "${existing_issue}" ]]; then
	echo "INFO: Skipping '${pkg_name}', an update issue (#${existing_issue}) for it hasn't been resolved yet."
	exit 0
fi

if [[ "${pkg_dir}" == "tur-chromium/chromium-stable" ]]; then
	current_raw="${chromium_version_raw}"
	current_version="${chromium_version}"
	latest_version="${host_version}"
	latest_sha256="${host_sha256}"

	if dpkg --compare-versions "${host_version}" gt "${chromium_version}"; then
		tag="host-tools-v${host_version}"
		if ! assets="$(gh release view "${tag}" --repo "${GITHUB_REPOSITORY}" --json assets --jq '.assets[].name' 2>/dev/null)"; then
			if [[ "${EVENT_NAME}" == "schedule" || "${requested}" == "@all" ]]; then
				echo "INFO: ${tag} is not published yet; waiting for host-tools release."
				exit 0
			fi
			echo "::error::${tag} must be published before updating chromium-stable."
			exit 1
		fi
		for arch in aarch64 arm x86_64; do
			asset="chromium-stable-host-tools-v${host_version}-${arch}.tar.zst"
			if ! grep -Fxq "${asset}" <<< "${assets}"; then
				if [[ "${EVENT_NAME}" == "schedule" || "${requested}" == "@all" ]]; then
					echo "INFO: Required host-tools asset is not published yet: ${asset}; waiting."
					exit 0
				fi
				echo "::error::Required host-tools asset is missing: ${asset}"
				exit 1
			fi
		done
	fi
else
	current_raw="${host_version_raw}"
	current_version="${host_version}"

	if ! dash_json="$(curl -fsSL --retry 3 "${CHROMIUM_DASH_URL}")"; then
		echo "::error::Failed to query Chromium stable releases from ${CHROMIUM_DASH_URL}."
		exit 1
	fi
	latest_version="$(jq -rc '.[].version' <<< "${dash_json}" | sort -V | tail -n 1 || true)"
	if [[ -z "${latest_version}" ]]; then
		echo "::error::Failed to find a stable Chromium release."
		exit 1
	fi

	if ! dpkg --compare-versions "${latest_version}" gt "${current_version}"; then
		echo "INFO: No update needed for ${pkg_name}. Current version '${current_version}', latest '${latest_version}'."
		exit 0
	fi

	# Wait for the mirrored source tarball to be uploaded before bumping.
	if ! release_json="$(gh api "repos/${TARBALLS_REPO}/releases/tags/${latest_version}" 2>/dev/null)"; then
		echo "INFO: Source tarball release '${latest_version}' is not available yet."
		exit 0
	fi

	asset_name="chromium-${latest_version}-linux.tar.xz"
	if ! jq -e --arg name "${asset_name}" '.assets[]? | select(.name == $name and (.state // "uploaded") == "uploaded")' <<< "${release_json}" >/dev/null; then
		echo "INFO: Source tarball '${asset_name}' is not uploaded yet."
		exit 0
	fi

	# Read the SHA256 from GitHub's release asset digest first, falling back
	# to the small .hashes sidecar file, avoiding a ~1 GB tarball download.
	digest="$(
		jq -r --arg name "${asset_name}" \
			'.assets[]? | select(.name == $name and (.state // "uploaded") == "uploaded") | .digest // empty' \
			<<< "${release_json}" | head -n 1
	)"
	latest_sha256=""
	if [[ "${digest}" == sha256:* ]]; then
		latest_sha256="${digest#sha256:}"
	else
		hashes_name="${asset_name}.hashes"
		hashes_url="$(
			jq -r --arg name "${hashes_name}" \
				'.assets[]? | select(.name == $name and (.state // "uploaded") == "uploaded") | .browser_download_url // empty' \
				<<< "${release_json}" | head -n 1
		)"
		if [[ -z "${hashes_url}" ]]; then
			echo "INFO: Checksum for '${asset_name}' is not available yet; waiting."
			exit 0
		fi
		if ! hashes_content="$(curl -fsSL --retry 3 "${hashes_url}")"; then
			echo "::error::Failed to download checksum file ${hashes_url}."
			exit 1
		fi
		latest_sha256="$(awk -v name="${asset_name}" '$1 == "sha256" && $3 == name {print $2; exit}' <<< "${hashes_content}")"
	fi
fi

if ! dpkg --compare-versions "${latest_version}" gt "${current_version}"; then
	echo "INFO: No update needed for ${pkg_name}. Current version '${current_version}', latest '${latest_version}'."
	exit 0
fi

if [[ ! "${latest_sha256}" =~ ^[0-9a-f]{64}$ ]]; then
	echo "::error::Invalid SHA256 checksum for ${pkg_name} ${latest_version}: '${latest_sha256}'."
	exit 1
fi

if [[ "${current_raw}" == *:* ]]; then
	epoch="${current_raw%%:*}:"
else
	epoch=""
fi

echo "INFO: Updating ${pkg_name}: ${current_version} -> ${latest_version} (sha256=${latest_sha256})."
sed \
	-e "s/^TERMUX_PKG_VERSION=.*/TERMUX_PKG_VERSION=\"${epoch}${latest_version}\"/" \
	-e "s/^TERMUX_PKG_SHA256=.*/TERMUX_PKG_SHA256=${latest_sha256}/" \
	-e "/^TERMUX_PKG_REVISION=/d" \
	-i "${build_sh}"

updated_version="$(read_pkg_var "${build_sh}" TERMUX_PKG_VERSION)"
updated_sha256="$(read_pkg_var "${build_sh}" TERMUX_PKG_SHA256)"
if [[ "${updated_version#*:}" != "${latest_version}" || "${updated_sha256}" != "${latest_sha256}" ]]; then
	echo "::error::Failed to update ${build_sh} (version='${updated_version}', sha256='${updated_sha256}')."
	exit 1
fi

git diff -- "${build_sh}"
git add -- "${build_sh}"
git commit \
	-m "bump(${pkg_dir}): ${latest_version}" \
	-m "This commit has been automatically submitted by Github Actions."
