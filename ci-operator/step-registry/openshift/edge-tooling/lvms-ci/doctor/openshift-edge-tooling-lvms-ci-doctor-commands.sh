#!/bin/bash
set -euo pipefail
set -x

# LVMS CI Doctor: analyzes lvm-operator periodic jobs and pull requests.
#
# CI_DOCTOR_HARNESS and CI_DOCTOR_MODEL select the analyzer runtime.
# CI_DOCTOR_PARALLELISM limits concurrent analyzer sessions.

# Set global variables
WORKDIR="/tmp/lvm-operator-ci-doctor-workdir.$(date +%y%m%d)"
mkdir -p "${WORKDIR}"

CLAUDE_HOME="/home/claude/.claude"

github_app_token() {
    local -r jwt="$1"
    local -r repo="$2"

    local install_id
    install_id="$(curl -s \
        -H "Authorization: Bearer ${jwt}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${repo}/installation" \
        | jq -r '.id')"
    if [ -z "${install_id}" ] || [ "${install_id}" = "null" ]; then
        echo "ERROR: Failed to get installation ID for ${repo}" >&2
        return 1
    fi

    curl -s -X POST \
        -H "Authorization: Bearer ${jwt}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/app/installations/${install_id}/access_tokens" \
        | jq -r '.token'
}

load_secrets() {
    # Disable command tracing to prevent leaking credentials in logs
    # and restore it after the secrets are loaded
    trap 'set -x' RETURN
    set +x

    echo "Loading secrets..."
    if [ -f "${GITHUB_APP_ID_PATH}" ] && [ -f "${GITHUB_KEY_PATH}" ]; then
        GITHUB_APP_JWT="$(gh-token generate \
            --app-id "$(< "${GITHUB_APP_ID_PATH}")" \
            --key "${GITHUB_KEY_PATH}" \
            --jwt \
            --token-only)"
        if [ -z "${GITHUB_APP_JWT}" ]; then
            echo "ERROR: Failed to generate GitHub App JWT"
            return 1
        fi

        GITHUB_TOKEN="$(github_app_token "${GITHUB_APP_JWT}" openshift/lvm-operator)"
        if [ -z "${GITHUB_TOKEN}" ] || [ "${GITHUB_TOKEN}" = "null" ]; then
            echo "ERROR: Failed to generate installation access token for openshift/lvm-operator"
            return 1
        fi
        export GITHUB_TOKEN

        echo "GitHub token generated."
    else
        echo "WARNING: GitHub App credentials not found at ${GITHUB_APP_ID_PATH} and ${GITHUB_KEY_PATH}. GitHub operations will not be available."
    fi

    if [ -f "${JIRA_API_TOKEN_PATH}" ]; then
        JIRA_API_TOKEN=$(cat "${JIRA_API_TOKEN_PATH}")
        export JIRA_API_TOKEN
        echo "Jira API token loaded."
    else
        echo "WARNING: Jira API token not found at ${JIRA_API_TOKEN_PATH}. Jira operations will not be available."
    fi

    if [ -f "${JIRA_USERNAME_PATH}" ]; then
        JIRA_USERNAME=$(cat "${JIRA_USERNAME_PATH}")
        export JIRA_USERNAME
        echo "Jira username loaded."
    else
        echo "WARNING: Jira username not found at ${JIRA_USERNAME_PATH}. Jira operations will not be available."
    fi
}

# Narrow RELEASE_VERSIONS to the versions a release PR actually touches.
#
# Release PRs edit files under releases/, named after the release they ship,
# using either separator style:
#   releases/lvm-operator-catalog-4.22.1.yaml              -> 4.22
#   releases/lvm-operator-rhba-v4.22.1.yaml                -> 4.22
#   releases/lvm-operator-catalog-4-14-5.yaml              -> 4.14
#   releases/lvm-operator-catalog-4-21-20260209-175628.yaml-> 4.21
#
# Only presubmits are narrowed; the periodic run keeps its full sweep across
# every configured release. Any failure to derive versions is non-fatal and
# leaves the configured RELEASE_VERSIONS untouched.
detect_pr_release_versions() {
    # Disable command tracing so the token in the API call is not logged,
    # and restore it when the function returns
    trap 'set -x' RETURN
    set +x

    if [ "${JOB_TYPE:-}" != "presubmit" ]; then
        echo "Not a presubmit; analyzing configured releases: ${RELEASE_VERSIONS}"
        return 0
    fi

    if [ -z "${PULL_NUMBER:-}" ] || [ -z "${GITHUB_TOKEN:-}" ]; then
        echo "WARNING: PULL_NUMBER or GitHub token unavailable; analyzing configured releases: ${RELEASE_VERSIONS}"
        return 0
    fi

    local changed_files
    if ! changed_files=$(curl -sSf --retry 3 --max-time 60 \
            -H "Authorization: Bearer ${GITHUB_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/pulls/${PULL_NUMBER}/files?per_page=100" \
            | jq -r '.[].filename'); then
        echo "WARNING: could not list files changed by PR #${PULL_NUMBER}; analyzing configured releases: ${RELEASE_VERSIONS}"
        return 0
    fi

    local detected
    detected=$(echo "${changed_files}" \
        | grep -oE 'releases/lvm-operator-(catalog|rhba)-v?[0-9]+[.-][0-9]+' \
        | grep -oE '[0-9]+[.-][0-9]+$' \
        | tr '-' '.' \
        | sort -u \
        | paste -sd, - || true)

    if [ -z "${detected}" ]; then
        echo "WARNING: PR #${PULL_NUMBER} changed no recognizable releases/ files; analyzing configured releases: ${RELEASE_VERSIONS}"
        return 0
    fi

    echo "PR #${PULL_NUMBER} targets release(s) ${detected}; narrowing analysis from: ${RELEASE_VERSIONS}"
    RELEASE_VERSIONS="${detected}"
}

# The procedure to copy reports and session logs to artifacts, executed at exit
atexit_handler() {
    if [[ -d "${WORKDIR:-}" ]]; then
        echo "Copying report files to the artifact directory..."
        # Sync report files: skip project/artifact/sos dirs, enter first-level subdirs only,
        # copy html/json/txt/log files, ignore everything else, prune empty dirs
        rsync -am --no-perms \
            --exclude='lvm-operator/' --exclude='artifacts/' --exclude='sos*/' \
            --include='/*/' --exclude='*/' \
            --include='*.html' --include='*.json' --include='*.txt' --include='*.log' \
            --exclude='*' \
            "${WORKDIR}/" "${ARTIFACT_DIR}/"
    fi

    # Check if the HTML report was produced
    if ls "${WORKDIR}"/*.html &>/dev/null; then
        touch "${SHARED_DIR}/ci-doctor-report-available"
        echo "Analysis complete"
    else
        echo "ERROR: No HTML report was generated"
        return 1
    fi
}

configure_claude() {
    echo "Configuring Claude..."

    mkdir -p "${CLAUDE_HOME}"

    # Create an empty configuration file
    if [ ! -f "${CLAUDE_HOME}/.claude.json" ]; then
        echo "{}" > "${CLAUDE_HOME}/.claude.json"
    fi

    # Configure Claude permission-related settings
    cat > "${CLAUDE_HOME}/settings.json" <<'EOF'
{
  "permissions": {
    "allow": [
      "Read(//tmp/**)",
      "Write(//tmp/**)",
      "Bash(bash plugins/*/scripts/*)",
      "Bash(python3 plugins/*/scripts/*)",
      "Skill(lvms-ci:*)"
    ]
  }
}
EOF
    echo "Claude permissions configured."
    cat "${CLAUDE_HOME}/settings.json"
}

configure_opencode() {
    echo "Configuring OpenCode..."

    export GOOGLE_VERTEX_PROJECT="${ANTHROPIC_VERTEX_PROJECT_ID}"
    export GOOGLE_VERTEX_LOCATION="${CLOUD_ML_REGION}"

    # Prow's runtime user cannot write to the image's /home/claude.
    local runtime_dir
    runtime_dir="$(mktemp -d /tmp/ci-doctor-opencode.XXXXXX)"
    export XDG_CONFIG_HOME="${runtime_dir}/config"
    export XDG_DATA_HOME="${runtime_dir}/data"
    export XDG_CACHE_HOME="${runtime_dir}/cache"
    export XDG_STATE_HOME="${runtime_dir}/state"
    mkdir -p "${XDG_CONFIG_HOME}" "${XDG_DATA_HOME}" \
        "${XDG_CACHE_HOME}" "${XDG_STATE_HOME}"
}

configure_harness() {
    # Disable command tracing to prevent leaking credentials in logs
    # and restore it after the function is executed
    trap 'set -x' RETURN
    set +x

    echo "Configuring the '${CI_DOCTOR_HARNESS}' harness..."

    case "${CI_DOCTOR_HARNESS}" in
        opencode|claude)
            ;;
        *)
            echo "ERROR: Unsupported CI_DOCTOR_HARNESS '${CI_DOCTOR_HARNESS}' (expected 'opencode' or 'claude')" >&2
            return 1
            ;;
    esac

    if ! command -v "${CI_DOCTOR_HARNESS}" &>/dev/null; then
        echo "ERROR: The '${CI_DOCTOR_HARNESS}' executable was not found on PATH" >&2
        return 1
    fi

    # The Google service account mounted at GOOGLE_APPLICATION_CREDENTIALS
    # provides Vertex AI access for both harnesses through Application
    # Default Credentials. Only verify its presence; never print its contents.
    if [[ ! -r "${GOOGLE_APPLICATION_CREDENTIALS}" ]]; then
        echo "ERROR: Google credentials not readable at ${GOOGLE_APPLICATION_CREDENTIALS}" >&2
        return 1
    fi

    case "${CI_DOCTOR_HARNESS}" in
        opencode)
            configure_opencode
            ;;
        claude)
            configure_claude
            ;;
    esac
}

#
# Main
#
if [[ -z "${CI_DOCTOR_HARNESS:-}" || -z "${CI_DOCTOR_MODEL:-}" || -z "${CI_DOCTOR_PARALLELISM:-}" ]]; then
    echo "ERROR: CI_DOCTOR_HARNESS, CI_DOCTOR_MODEL, and CI_DOCTOR_PARALLELISM must be set" >&2
    exit 1
fi

echo "Starting LVMS CI Doctor (harness: ${CI_DOCTOR_HARNESS}, model: ${CI_DOCTOR_MODEL})"

# Ensure reports and session logs are copied to artifacts
trap atexit_handler EXIT TERM INT

load_secrets
configure_harness
detect_pr_release_versions

# Use the edge-tooling source pre-installed in the image
SRC_DIR="${EDGE_TOOLING_DIR}"

PLUGIN_DIR="${SRC_DIR}/plugins/lvms-ci"
cd "${SRC_DIR}"

# Run the deterministic doctor pipeline.
echo "Running CI doctor pipeline..."
python3 "${PLUGIN_DIR}/scripts/run-doctor.py" \
    --releases "${RELEASE_VERSIONS}" \
    --workdir "${WORKDIR}" \
    --harness "${CI_DOCTOR_HARNESS}" \
    --model "${CI_DOCTOR_MODEL}" \
    --parallel "${CI_DOCTOR_PARALLELISM}" \
    --pull-requests
echo "CI doctor pipeline completed"
