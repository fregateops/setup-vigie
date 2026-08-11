#!/usr/bin/env bash
# Install the vigie CLI on a GitHub Actions runner and, optionally, register it
# as a Helm plugin so `helm vigie ...` works alongside `vigie ...`.
#
# Driven by env vars (set by action.yml):
#   INPUT_VERSION      vigie version: 'latest', 'v0.4.0' or '0.4.0'
#   INPUT_HELM_PLUGIN  'auto' (install if helm present), 'true' (require), 'false'
#   GH_TOKEN           token for the GitHub API when resolving 'latest'
# Runner-provided: RUNNER_OS, RUNNER_ARCH, RUNNER_TEMP, GITHUB_PATH, GITHUB_OUTPUT
set -euo pipefail
# errexit/pipefail don't reach into $(...) subshells by default, so a failure
# inside a function called in a command substitution (e.g. extraction in
# download_binary) is swallowed and wrongly reported as success. Opt in where
# available (bash >= 4.4); a no-op on macOS's bash 3.2, which only unpacks tarballs.
shopt -s inherit_errexit 2>/dev/null || true

readonly REPO="fregateops/vigie"

# --- Pure helpers (unit-tested by setup-vigie.test.sh) --------------------

# map_os RUNNER_OS -> goreleaser os
map_os() {
  case "${1}" in
    Linux)   echo "linux" ;;
    macOS)   echo "darwin" ;;
    Windows) echo "windows" ;;
    *) echo "Unsupported runner OS: ${1}" >&2; return 1 ;;
  esac
}

# map_arch RUNNER_ARCH -> goreleaser arch
map_arch() {
  case "${1}" in
    X64)   echo "amd64" ;;
    ARM64) echo "arm64" ;;
    *) echo "Unsupported runner arch: ${1}" >&2; return 1 ;;
  esac
}

# archive_name os arch -> release asset filename
archive_name() {
  local os="${1}" arch="${2}" ext="tar.gz"
  [[ "${os}" == "windows" ]] && ext="zip"
  echo "vigie_${os}_${arch}.${ext}"
}

# binary_name os -> executable name (inside archive and on disk)
binary_name() {
  [[ "${1}" == "windows" ]] && echo "vigie.exe" || echo "vigie"
}

# normalize_version raw -> tag with leading 'v'
normalize_version() {
  [[ "${1}" == v* ]] && echo "${1}" || echo "v${1}"
}

# --- Impure steps ---------------------------------------------------------

# resolve_version raw -> tag; queries the API when raw is 'latest'
resolve_version() {
  local raw="${1}"
  if [[ "${raw}" != "latest" ]]; then
    normalize_version "${raw}"
    return
  fi
  echo "Resolving latest vigie release..." >&2
  local auth=()
  [[ -n "${GH_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer ${GH_TOKEN}")
  local tag
  tag="$(curl --fail --silent --location "${auth[@]}" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${REPO}/releases/latest" \
    | grep '"tag_name"' | head -n1 | cut -d '"' -f4)"
  [[ -n "${tag}" ]] || { echo "Could not resolve the latest vigie release" >&2; return 1; }
  echo "${tag}"
}

# verify_checksum archive_path archive_name checksums_path
verify_checksum() {
  local archive_path="${1}" name="${2}" checksums="${3}"
  local expected actual
  expected="$(grep " ${name}\$" "${checksums}" | awk '{print $1}')"
  [[ -n "${expected}" ]] || { echo "Checksum entry for ${name} not found" >&2; return 1; }
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "${archive_path}" | awk '{print $1}')"
  else
    actual="$(shasum -a 256 "${archive_path}" | awk '{print $1}')"
  fi
  [[ "${actual}" == "${expected}" ]] || {
    echo "Checksum mismatch for ${name} (expected ${expected}, got ${actual})" >&2
    return 1
  }
}

# extract_binary archive bin dest_dir -> extracts just the binary into dest_dir.
# Windows releases ship a .zip, which the runner's GNU tar (git bash) cannot
# read, so use a real zip tool there; tarballs still go through tar.
extract_binary() {
  local archive="${1}" bin="${2}" dest="${3}"
  case "${archive}" in
    *.zip)
      if command -v unzip >/dev/null 2>&1; then
        unzip -q -o "${archive}" "${bin}" -d "${dest}"
      elif command -v 7z >/dev/null 2>&1; then
        # 7z is a native exe; feed it Windows-form paths.
        local a="${archive}" d="${dest}"
        command -v cygpath >/dev/null 2>&1 && { a="$(cygpath -w "${archive}")"; d="$(cygpath -w "${dest}")"; }
        7z e -y "-o${d}" "${a}" "${bin}" >/dev/null
      else
        echo "Cannot unpack ${archive}: need 'unzip' or '7z' on PATH" >&2
        return 1
      fi
      ;;
    *)
      tar -xf "${archive}" -C "${dest}" "${bin}"
      ;;
  esac
}

# download_binary version os arch dest_dir -> installs binary into dest_dir, echoes its path
download_binary() {
  local version="${1}" os="${2}" arch="${3}" dest_dir="${4}"
  local name bin base_url tmp
  name="$(archive_name "${os}" "${arch}")"
  bin="$(binary_name "${os}")"
  base_url="https://github.com/${REPO}/releases/download/${version}"

  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '${tmp}'" RETURN

  echo "Downloading ${base_url}/${name}..." >&2
  curl --fail --location --silent --output "${tmp}/${name}" "${base_url}/${name}"
  curl --fail --location --silent --output "${tmp}/checksums.txt" "${base_url}/checksums.txt"

  echo "Verifying checksum..." >&2
  verify_checksum "${tmp}/${name}" "${name}" "${tmp}/checksums.txt"

  extract_binary "${tmp}/${name}" "${bin}" "${tmp}"

  mkdir -p "${dest_dir}"
  mv "${tmp}/${bin}" "${dest_dir}/${bin}"
  chmod +x "${dest_dir}/${bin}"
  echo "${dest_dir}/${bin}"
}

# install_helm_plugin version os binary_path -> registers a Helm plugin; echoes 'true'/'false'
install_helm_plugin() {
  local version="${1}" os="${2}" binary_path="${3}"
  local mode="${INPUT_HELM_PLUGIN:-auto}"

  case "${mode}" in
    false|no|off|0) echo "false"; return 0 ;;
  esac

  if ! command -v helm >/dev/null 2>&1; then
    case "${mode}" in
      true|yes|on|1) echo "helm-plugin=${mode} but helm is not installed" >&2; return 1 ;;
      *) echo "helm not found; skipping Helm plugin registration" >&2; echo "false"; return 0 ;;
    esac
  fi

  local plugins_dir bin
  plugins_dir="$(helm env HELM_PLUGINS | tr -d '"')"
  # On Windows git bash, convert the native path helm reports.
  command -v cygpath >/dev/null 2>&1 && plugins_dir="$(cygpath -u "${plugins_dir}")"
  bin="$(binary_name "${os}")"

  local dir="${plugins_dir}/vigie"
  mkdir -p "${dir}/bin"
  cp "${binary_path}" "${dir}/bin/${bin}"
  chmod +x "${dir}/bin/${bin}"

  cat > "${dir}/plugin.yaml" <<EOF
name: vigie
version: "${version#v}"
usage: "Helm chart testing: lint, validate, and unit-test Helm charts"
description: "vigie CLI installed by fregateops/setup-vigie"
command: "\$HELM_PLUGIN_DIR/bin/${bin}"
EOF

  echo "Registered Helm plugin 'vigie' in ${dir}" >&2
  echo "true"
}

main() {
  local os arch version binary_path plugin
  os="$(map_os "${RUNNER_OS}")"
  arch="$(map_arch "${RUNNER_ARCH}")"
  version="$(resolve_version "${INPUT_VERSION:-latest}")"

  echo "Installing vigie ${version} (${os}/${arch})..."
  local install_dir="${RUNNER_TEMP}/vigie-bin"
  binary_path="$(download_binary "${version}" "${os}" "${arch}" "${install_dir}")"

  # GITHUB_PATH is added to the native %PATH%; a mixed-separator path (Windows
  # RUNNER_TEMP + our '/vigie-bin') doesn't translate into git bash's $PATH.
  local path_entry="${install_dir}"
  command -v cygpath >/dev/null 2>&1 && path_entry="$(cygpath -w "${install_dir}")"
  echo "${path_entry}" >> "${GITHUB_PATH}"

  plugin="$(install_helm_plugin "${version}" "${os}" "${binary_path}")"

  {
    echo "version=${version}"
    echo "path=${install_dir}"
    echo "helm-plugin=${plugin}"
  } >> "${GITHUB_OUTPUT}"
  echo "vigie ${version} installed to ${binary_path} (helm-plugin=${plugin})"
}

# Only run when executed directly, so tests can source the helpers.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
