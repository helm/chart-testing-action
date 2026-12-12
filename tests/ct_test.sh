#!/usr/bin/env bash

# Failure-path tests for ct.sh.
#
# curl, cosign and uv are stubbed so the script's control flow can be exercised
# without network access. The happy path against the real tools is already
# covered end to end by the jobs in .github/workflows/test-action.yml; what is
# tested here is everything that fails, because those paths fail silently --
# a regression that stops invoking cosign would otherwise leave CI green.

set -o errexit
set -o nounset
set -o pipefail

CT_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ct.sh"

passes=0
failures=0

pass() {
    printf 'ok   - %s\n' "$1"
    passes=$((passes + 1))
}

fail() {
    printf 'FAIL - %s\n       %s\n' "$1" "$2" >&2
    failures=$((failures + 1))
}

# Fresh sandbox per test: stub PATH entry, tool cache, and the runner files
# that ct.sh appends to.
setup() {
    workdir="$(mktemp -d)"
    stubdir="${workdir}/bin"
    mkdir -p "${stubdir}" "${workdir}/cache" "${workdir}/tmp"

    export RUNNER_TOOL_CACHE="${workdir}/cache"
    export GITHUB_PATH="${workdir}/github_path"
    export GITHUB_ENV="${workdir}/github_env"
    : > "${GITHUB_PATH}"
    : > "${GITHUB_ENV}"

    # A real tarball, so tar and the post-extract steps behave normally.
    mkdir -p "${workdir}/payload/etc"
    printf '#!/bin/sh\necho "Version: v3.15.0"\n' > "${workdir}/payload/ct"
    chmod +x "${workdir}/payload/ct"
    echo 'schema' > "${workdir}/payload/etc/chart_schema.yaml"
    tar -czf "${workdir}/release.tar.gz" -C "${workdir}/payload" .

    stub_curl_ok
    stub_cosign 0
    stub_uv_ok
}

# Default uv stub: succeeds at everything, logs invocations, and answers
# `uv python find` with the interpreter named in ${workdir}/current-python
# (or a default fake path), so tests can simulate the active Python changing
# between runs by rewriting that file.
stub_uv_ok() {
    cat > "${stubdir}/uv" <<EOF
#!/bin/sh
echo invoked "\$@" >> "${workdir}/uv.log"
if [ "\$1" = python ] && [ "\$2" = find ]; then
    for arg in "\$@"; do
        case "\$arg" in
            -*|python|find) ;;
            *) echo "\$arg"; exit 0 ;;
        esac
    done
    if [ -f "${workdir}/current-python" ]; then
        cat "${workdir}/current-python"
    else
        echo "${workdir}/python-3.15.2/bin/python"
    fi
fi
exit 0
EOF
    chmod +x "${stubdir}/uv"
}

teardown() {
    rm -rf "${workdir}"
}

stub_curl_ok() {
    cat > "${stubdir}/curl" <<EOF
#!/bin/sh
out=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -sSLo|-o) out="\$2"; shift ;;
    esac
    shift
done
cp "${workdir}/release.tar.gz" "\${out}"
EOF
    chmod +x "${stubdir}/curl"
}

stub_curl_http_error() {
    # curl --fail exits 22 on an HTTP error and writes no output file.
    printf '#!/bin/sh\nexit 22\n' > "${stubdir}/curl"
    chmod +x "${stubdir}/curl"
}

stub_cosign() {
    cat > "${stubdir}/cosign" <<EOF
#!/bin/sh
echo invoked "\$@" >> "${workdir}/cosign.log"
exit $1
EOF
    chmod +x "${stubdir}/cosign"
}

cosign_invoked() {
    [[ -f "${workdir}/cosign.log" ]]
}

# Runs ct.sh with the stubs first on PATH. Never aborts the suite: the exit
# status is what most of these tests assert on.
#
# TMPDIR is set for this invocation only, so ct.sh's staging directory lands
# somewhere observable without leaking into the harness's own mktemp calls.
# Note GNU mktemp honours TMPDIR but BSD mktemp does not, so the staging-dir
# assertion is only meaningful on Linux, which is where CI runs it.
run_ct() {
    set +o errexit
    TMPDIR="${workdir}/tmp" PATH="${stubdir}:${PATH}" \
        bash "${CT_SH}" "$@" > "${workdir}/output" 2>&1
    rc=$?
    set -o errexit
}

output() {
    cat "${workdir}/output"
}

#-----------------------------------------------------------------------------
# A version string that is not a plain version number must be rejected before
# it can reach a filesystem path or the $GITHUB_PATH / $GITHUB_ENV files.
#-----------------------------------------------------------------------------

test_rejects_hostile_versions() {
    local name value
    while IFS='|' read -r name value; do
        [[ -n "${name}" ]] || continue
        setup
        # Precondition for the traversal case: a previous run leaves ct/ behind.
        mkdir -p "${RUNNER_TOOL_CACHE}/ct"
        run_ct --version "${value}"

        if [[ ${rc} -eq 0 ]]; then
            fail "rejects ${name}" "expected non-zero exit, got 0"
        elif ! output | grep -q 'must be a version number'; then
            fail "rejects ${name}" "expected a validation error, got: $(output | tail -1)"
        elif cosign_invoked; then
            fail "rejects ${name}" "cosign should not have been reached"
        elif [[ -s "${GITHUB_PATH}" || -s "${GITHUB_ENV}" ]]; then
            fail "rejects ${name}" "runner files were written to"
        else
            pass "rejects ${name}"
        fi
        teardown
    done <<'CASES'
path traversal|../../../../tmp/evil
absolute path|/tmp/evil
command substitution|3.15.0$(id)
semicolon|3.15.0; id
CASES

    # Newline kept out of the heredoc above, which is line-oriented.
    setup
    run_ct --version "$(printf '3.15.0\nLD_PRELOAD=/tmp/evil.so')"
    if [[ ${rc} -eq 0 ]]; then
        fail "rejects embedded newline" "expected non-zero exit, got 0"
    elif grep -q 'LD_PRELOAD' "${GITHUB_ENV}"; then
        fail "rejects embedded newline" "injected a variable into \$GITHUB_ENV"
    else
        pass "rejects embedded newline"
    fi
    teardown
}

# The action passes v-prefixed versions (test-action.yml uses 'v3.8.0'), so the
# leading v must still be stripped and accepted.
test_accepts_v_prefixed_version() {
    setup
    run_ct --version v3.15.0
    if [[ ${rc} -ne 0 ]]; then
        fail "accepts v-prefixed version" "exit ${rc}: $(output | tail -1)"
    else
        pass "accepts v-prefixed version"
    fi
    teardown
}

test_accepts_prerelease_version() {
    setup
    run_ct --version 3.15.0-rc.1
    if [[ ${rc} -ne 0 ]] && output | grep -q 'must be a version number'; then
        fail "accepts prerelease version" "rejected 3.15.0-rc.1"
    else
        pass "accepts prerelease version"
    fi
    teardown
}

#-----------------------------------------------------------------------------
# A directory left behind by an earlier failed run must not be mistaken for a
# verified install.
#-----------------------------------------------------------------------------

test_stale_cache_dir_does_not_skip_verification() {
    setup
    # Exactly what a run that died after mkdir but before extraction leaves.
    mkdir -p "${RUNNER_TOOL_CACHE}/ct/3.15.0/amd64"
    run_ct --version 3.15.0

    if ! cosign_invoked; then
        fail "stale cache dir does not skip verification" \
            "cosign was never invoked (verification silently skipped)"
    elif [[ ${rc} -ne 0 ]]; then
        fail "stale cache dir does not skip verification" "exit ${rc}: $(output | tail -1)"
    else
        pass "stale cache dir does not skip verification"
    fi
    teardown
}

test_failed_verification_leaves_nothing_reusable() {
    setup
    stub_cosign 1
    run_ct --version 3.15.0

    local leftovers
    leftovers="$(find "${RUNNER_TOOL_CACHE}" -mindepth 1 | wc -l | tr -d ' ')"

    if [[ ${rc} -eq 0 ]]; then
        fail "failed verification leaves nothing reusable" "expected non-zero exit, got 0"
    elif ! output | grep -q 'Unable to validate chart-testing version'; then
        fail "failed verification leaves nothing reusable" \
            "expected the validation error, got: $(output | tail -1)"
    elif [[ "${leftovers}" != "0" ]]; then
        fail "failed verification leaves nothing reusable" \
            "${leftovers} entries left under the tool cache"
    elif [[ -s "${GITHUB_PATH}" ]]; then
        fail "failed verification leaves nothing reusable" "\$GITHUB_PATH was written to"
    else
        pass "failed verification leaves nothing reusable"
    fi
    teardown
}

test_staging_dir_is_always_cleaned_up() {
    setup
    stub_cosign 1
    run_ct --version 3.15.0

    local leaked
    leaked="$(find "${workdir}/tmp" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
    if [[ "${leaked}" != "0" ]]; then
        fail "staging dir is always cleaned up" "${leaked} staging dir(s) left in TMPDIR"
    else
        pass "staging dir is always cleaned up"
    fi
    teardown
}

#-----------------------------------------------------------------------------
# The ct binary marks the cache as installed, so a run that fails while
# setting up the virtual environment must not leave it behind: the next run
# would skip the install and point VIRTUAL_ENV at a missing environment.
#-----------------------------------------------------------------------------

stub_uv() {
    cat > "${stubdir}/uv" <<EOF
#!/bin/sh
echo invoked "\$@" >> "${workdir}/uv.log"
if [ "\$1" = python ] && [ "\$2" = find ]; then
    for arg in "\$@"; do
        case "\$arg" in
            -*|python|find) ;;
            *) echo "\$arg"; exit 0 ;;
        esac
    done
    if [ -f "${workdir}/current-python" ]; then
        cat "${workdir}/current-python"
    else
        echo "${workdir}/python-3.15.2/bin/python"
    fi
    exit 0
fi
[ "\$1" = pip ] && exit $1
exit 0
EOF
    chmod +x "${stubdir}/uv"
}

test_failed_venv_setup_leaves_nothing_reusable() {
    setup
    stub_uv 1
    run_ct --version 3.15.0

    if [[ ${rc} -eq 0 ]]; then
        fail "failed venv setup leaves nothing reusable" "expected non-zero exit, got 0"
    elif [[ -n "$(find "${RUNNER_TOOL_CACHE}" -name ct -type f)" ]]; then
        fail "failed venv setup leaves nothing reusable" "ct binary left in the tool cache"
    else
        pass "failed venv setup leaves nothing reusable"
    fi

    # The retry must set up the virtual environment again.
    stub_uv 0
    : > "${workdir}/uv.log"
    run_ct --version 3.15.0

    if [[ ${rc} -ne 0 ]]; then
        fail "retry after failed venv setup reinstalls" "exit ${rc}: $(output | tail -1)"
    elif ! grep -q '^invoked venv ' "${workdir}/uv.log"; then
        fail "retry after failed venv setup reinstalls" "virtual environment was not created"
    else
        pass "retry after failed venv setup reinstalls"
    fi
    teardown
}

#-----------------------------------------------------------------------------
# On a persistent tool cache the venv is reused across runs, but it was built
# with whichever Python was active on the first run. When the active Python
# changes (e.g. setup-python '3.x' with check-latest moving 3.15.2 -> 3.15.3)
# the cached venv no longer matches the interpreter and yamale dies with
# "incompatible internal ABI" (#246). ct.sh records the interpreter the venv
# was created with and recreates the venv -- keeping the verified ct binary --
# when it no longer matches.
#-----------------------------------------------------------------------------

test_cached_venv_rebuilt_when_python_changes() {
    setup
    local cache_dir="${RUNNER_TOOL_CACHE}/ct/3.15.0/amd64"
    local marker="${cache_dir}/.venv-python"

    echo "${workdir}/python-3.15.2/bin/python" > "${workdir}/current-python"
    run_ct --version 3.15.0
    local rc_first=${rc}
    local first_marker=""
    [[ -f "${marker}" ]] && first_marker="$(cat "${marker}")"

    # The active Python changes; the ct binary must be reused as-is (no
    # re-download/re-verification), only the venv is recreated.
    echo "${workdir}/python-3.15.3/bin/python" > "${workdir}/current-python"
    : > "${workdir}/uv.log"
    rm -f "${workdir}/cosign.log"
    run_ct --version 3.15.0
    local rc_second=${rc}
    local recreated=0
    grep -q '^invoked venv ' "${workdir}/uv.log" && recreated=1
    local second_marker=""
    [[ -f "${marker}" ]] && second_marker="$(cat "${marker}")"

    # A further run under the new Python reuses the recreated venv.
    : > "${workdir}/uv.log"
    run_ct --version 3.15.0
    local rc_third=${rc}
    local recreated_third=0
    grep -q '^invoked venv ' "${workdir}/uv.log" && recreated_third=1

    if [[ ${rc_first} -ne 0 ]]; then
        fail "cached venv rebuilt when Python changes" "first run exit ${rc_first}: $(output | tail -1)"
    elif [[ "${first_marker}" != *"python-3.15.2"* ]]; then
        fail "cached venv rebuilt when Python changes" "expected marker recording 3.15.2, got: '${first_marker}'"
    elif [[ ${rc_second} -ne 0 ]]; then
        fail "cached venv rebuilt when Python changes" "second run exit ${rc_second}: $(output | tail -1)"
    elif [[ ${recreated} -ne 1 ]]; then
        fail "cached venv rebuilt when Python changes" "venv was not recreated under the new Python"
    elif cosign_invoked; then
        fail "cached venv rebuilt when Python changes" "ct binary was re-verified instead of reusing the cached binary"
    elif [[ "${second_marker}" != *"python-3.15.3"* ]]; then
        fail "cached venv rebuilt when Python changes" "expected marker updated to 3.15.3, got: '${second_marker}'"
    elif [[ ${rc_third} -ne 0 ]]; then
        fail "cached venv rebuilt when Python changes" "third run exit ${rc_third}: $(output | tail -1)"
    elif [[ ${recreated_third} -ne 0 ]]; then
        fail "cached venv rebuilt when Python changes" "venv was recreated again under the unchanged Python"
    else
        pass "cached venv rebuilt when Python changes"
    fi
    teardown
}

# `uv venv` honours UV_PYTHON but a bare `uv python find` ignores it, so
# ct.sh passes UV_PYTHON as the find request explicitly; without that, a
# Python change made only via UV_PYTHON would never trigger a rebuild.
test_cached_venv_rebuilt_when_python_request_changes() {
    setup
    local marker="${RUNNER_TOOL_CACHE}/ct/3.15.0/amd64/.venv-python"

    run_ct --version 3.15.0
    local rc_first=${rc}

    export UV_PYTHON="${workdir}/python-3.15.3/bin/python"
    : > "${workdir}/uv.log"
    run_ct --version 3.15.0
    local rc_second=${rc}
    unset UV_PYTHON
    local second_marker=""
    [[ -f "${marker}" ]] && second_marker="$(cat "${marker}")"

    if [[ ${rc_first} -ne 0 ]]; then
        fail "cached venv rebuilt when UV_PYTHON changes" "first run exit ${rc_first}: $(output | tail -1)"
    elif [[ ${rc_second} -ne 0 ]]; then
        fail "cached venv rebuilt when UV_PYTHON changes" "second run exit ${rc_second}: $(output | tail -1)"
    elif ! grep -q '^invoked venv ' "${workdir}/uv.log"; then
        fail "cached venv rebuilt when UV_PYTHON changes" "venv was not recreated under the new UV_PYTHON request"
    elif [[ "${second_marker}" != *"python-3.15.3"* ]]; then
        fail "cached venv rebuilt when UV_PYTHON changes" "expected marker updated to 3.15.3, got: '${second_marker}'"
    else
        pass "cached venv rebuilt when UV_PYTHON changes"
    fi
    teardown
}

# Caches created before the marker existed have no recorded interpreter, so
# their venv may have been built with any Python: recreate it once rather
# than trusting it.
test_cached_venv_without_marker_is_rebuilt() {
    setup
    local marker="${RUNNER_TOOL_CACHE}/ct/3.15.0/amd64/.venv-python"

    run_ct --version 3.15.0
    local rc_first=${rc}
    rm -f "${marker}"
    : > "${workdir}/uv.log"
    run_ct --version 3.15.0

    if [[ ${rc_first} -ne 0 ]]; then
        fail "cached venv without marker is rebuilt" "first run exit ${rc_first}: $(output | tail -1)"
    elif [[ ${rc} -ne 0 ]]; then
        fail "cached venv without marker is rebuilt" "second run exit ${rc}: $(output | tail -1)"
    elif ! grep -q '^invoked venv ' "${workdir}/uv.log"; then
        fail "cached venv without marker is rebuilt" "venv was not recreated"
    elif [[ ! -f "${marker}" ]]; then
        fail "cached venv without marker is rebuilt" "marker was not written on rebuild"
    else
        pass "cached venv without marker is rebuilt"
    fi
    teardown
}

# Recreating the venv is an install like any other: if it fails, the cached
# ct binary must not survive it, or the next run would reuse a broken venv.
test_failed_venv_recreate_leaves_nothing_reusable() {
    setup
    run_ct --version 3.15.0
    local rc_first=${rc}

    echo "${workdir}/python-3.15.3/bin/python" > "${workdir}/current-python"
    stub_uv 1
    run_ct --version 3.15.0

    if [[ ${rc_first} -ne 0 ]]; then
        fail "failed venv recreate leaves nothing reusable" "first run exit ${rc_first}: $(output | tail -1)"
    elif [[ ${rc} -eq 0 ]]; then
        fail "failed venv recreate leaves nothing reusable" "expected non-zero exit, got 0"
    elif [[ -n "$(find "${RUNNER_TOOL_CACHE}" -name ct -type f)" ]]; then
        fail "failed venv recreate leaves nothing reusable" "ct binary left in the tool cache"
    else
        pass "failed venv recreate leaves nothing reusable"
    fi
    teardown
}

#-----------------------------------------------------------------------------
# action.yml's `inputs.verify_blob != 'false'` check is case-insensitive, so
# a differently-cased opt-out (e.g. 'FALSE') must still be honoured here.
#-----------------------------------------------------------------------------

test_verify_blob_opt_out_is_case_insensitive() {
    setup
    run_ct --version 3.14.0 --verify-blob FALSE

    if [[ ${rc} -ne 0 ]]; then
        fail "verify-blob opt-out is case-insensitive" "exit ${rc}: $(output | tail -1)"
    elif cosign_invoked; then
        fail "verify-blob opt-out is case-insensitive" \
            "cosign was invoked despite --verify-blob FALSE"
    else
        pass "verify-blob opt-out is case-insensitive"
    fi
    teardown
}

#-----------------------------------------------------------------------------
# A download failure must not be reported as a signature problem.
#-----------------------------------------------------------------------------

test_download_failure_is_distinct_from_verification_failure() {
    setup
    stub_curl_http_error
    run_ct --version 3.15.0

    if [[ ${rc} -eq 0 ]]; then
        fail "download failure is reported as such" "expected non-zero exit, got 0"
    elif ! output | grep -q 'Unable to download chart-testing version'; then
        fail "download failure is reported as such" \
            "expected a download error, got: $(output | tail -1)"
    else
        pass "download failure is reported as such"
    fi
    teardown
}

#-----------------------------------------------------------------------------
# The success path must still install and publish the tool.
#-----------------------------------------------------------------------------

test_successful_install() {
    setup
    run_ct --version 3.15.0

    local ct_bin="${RUNNER_TOOL_CACHE}/ct/3.15.0/amd64/ct"
    if [[ ${rc} -ne 0 ]]; then
        fail "successful install" "exit ${rc}: $(output | tail -1)"
    elif ! cosign_invoked; then
        fail "successful install" "cosign was not invoked"
    elif [[ ! -x "${ct_bin}" ]]; then
        fail "successful install" "ct binary missing at ${ct_bin}"
    elif ! grep -qx "${RUNNER_TOOL_CACHE}/ct/3.15.0/amd64" "${GITHUB_PATH}"; then
        fail "successful install" "cache dir was not added to \$GITHUB_PATH"
    elif ! grep -q '^CT_CONFIG_DIR=' "${GITHUB_ENV}"; then
        fail "successful install" "CT_CONFIG_DIR was not exported"
    else
        pass "successful install"
    fi
    teardown
}

test_verification_method_depends_on_version() {
    setup
    run_ct --version 3.15.0
    if ! grep -q -- '--bundle' "${workdir}/cosign.log"; then
        fail "v3.15.0 verifies with a Sigstore bundle" "got: $(cat "${workdir}/cosign.log")"
    else
        pass "v3.15.0 verifies with a Sigstore bundle"
    fi
    teardown

    setup
    run_ct --version 3.14.0
    if ! grep -q -- '--certificate .*\.pem --signature .*\.sig' "${workdir}/cosign.log"; then
        fail "v3.14.0 verifies with certificate and signature" "got: $(cat "${workdir}/cosign.log")"
    else
        pass "v3.14.0 verifies with certificate and signature"
    fi
    teardown
}

test_missing_tool_cache_is_an_error() {
    setup
    export RUNNER_TOOL_CACHE="${workdir}/does-not-exist"
    run_ct --version 3.15.0
    if [[ ${rc} -eq 0 ]]; then
        fail "missing tool cache is an error" "expected non-zero exit, got 0"
    else
        pass "missing tool cache is an error"
    fi
    teardown
}

main() {
    test_rejects_hostile_versions
    test_accepts_v_prefixed_version
    test_accepts_prerelease_version
    test_stale_cache_dir_does_not_skip_verification
    test_failed_verification_leaves_nothing_reusable
    test_staging_dir_is_always_cleaned_up
    test_failed_venv_setup_leaves_nothing_reusable
    test_cached_venv_rebuilt_when_python_changes
    test_cached_venv_rebuilt_when_python_request_changes
    test_cached_venv_without_marker_is_rebuilt
    test_failed_venv_recreate_leaves_nothing_reusable
    test_verify_blob_opt_out_is_case_insensitive
    test_download_failure_is_distinct_from_verification_failure
    test_successful_install
    test_verification_method_depends_on_version
    test_missing_tool_cache_is_an_error

    printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
    [[ ${failures} -eq 0 ]]
}

main "$@"
