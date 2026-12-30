#!/usr/bin/env bash
#
# run-tests.sh
#
# Description:
#   Test suite for bcachemgmt. It builds a fake sysfs tree with
#   make-fixture.sh and checks the tool against it, so the whole suite runs
#   on a machine without bcache hardware, without the bcache module and
#   without root privileges.
#
#   Two kinds of test are run. The black box tests invoke the script as a
#   command and check its output and exit status. The white box tests source
#   the script, which defines its functions without running a command, and
#   call individual functions directly. That is what makes the write path
#   testable: writing to a captured sysfs tree is refused for real
#   invocations, on purpose, so the write is exercised one level below.
#
# Program flow:
#   1. Parse arguments and resolve configuration (CLI > env > default).
#   2. Build a fresh fixture in a temporary directory.
#   3. Run the black box tests against the fixture.
#   4. Source the script and run the white box tests.
#   5. Report the totals and exit non-zero if anything failed.
#
# Usage:
#   run-tests.sh [-v|--verbose] [-k|--keep]
#
# Version: 2.1.5  (2026-12-30)

set -uo pipefail

SCRIPT_NAME="$(basename -- "${0}")"
TESTS_DIR="$(cd -- "$(dirname -- "${0}")" && pwd)"
REPO_DIR="$(dirname -- "${TESTS_DIR}")"
BCACHEMGMT="${REPO_DIR}/bin/bcachemgmt"

# --- Defaults seeded from environment variables ---------------------------
# Precedence: command-line argument > environment variable > built-in default.
# Named apart from the script's own VERBOSE/vmsg: the white box tests source
# bcachemgmt, and identical names would let it take over the runner's
# reporting halfway through the suite.
TEST_VERBOSE="${BCACHEMGMT_TEST_VERBOSE:-0}"
KEEP="${BCACHEMGMT_TEST_KEEP:-0}"
WORKDIR="${BCACHEMGMT_TEST_WORKDIR:-}"

TESTS_RUN=0
TESTS_FAILED=0

# Print usage information to STDOUT.
usage() {
    cat <<'EOF'
Usage: run-tests.sh [OPTIONS]

Runs the bcachemgmt test suite against a generated fake sysfs tree.

Options:
  -v, --verbose      Print the output of every test, not only of failures.
                     Env: BCACHEMGMT_TEST_VERBOSE  Default: 0
  -k, --keep         Keep the working directory instead of removing it.
                     Env: BCACHEMGMT_TEST_KEEP     Default: 0
  -w, --workdir DIR  Use DIR instead of a temporary directory.
                     Env: BCACHEMGMT_TEST_WORKDIR  Default: (mktemp)
  -h, --help         Show this help and exit.

Precedence for every option: command-line argument > environment variable
> built-in default.

Example:
  run-tests.sh --verbose
EOF
}

# Report a diagnostic detail, but only in verbose mode.
tmsg() {
    if [ "${TEST_VERBOSE}" = "1" ]; then
        printf '%s\n' "$*"
    fi
}

# --- Argument parsing (highest precedence) --------------------------------
while [ "$#" -gt 0 ]; do
    case "${1}" in
        -v|--verbose) TEST_VERBOSE=1; shift ;;
        -k|--keep)    KEEP=1; shift ;;
        -w|--workdir)
            if [ "$#" -lt 2 ]; then
                printf '%s: option %s requires an argument\n' "${SCRIPT_NAME}" "${1}" >&2
                exit 2
            fi
            WORKDIR="${2}"
            shift 2
            ;;
        --workdir=*) WORKDIR="${1#*=}"; shift ;;
        -h|--help)   usage; exit 0 ;;
        --)          shift; break ;;
        -*)
            printf '%s: unknown option: %s\n' "${SCRIPT_NAME}" "${1}" >&2
            usage >&2
            exit 2
            ;;
        *) break ;;
    esac
done

# ==========================================================================
# Assertions
# ==========================================================================

# Record the result of one test and report a failure with its details.
report() {
    local ok="${1}"
    local name="${2}"
    local detail="${3}"

    TESTS_RUN=$((TESTS_RUN + 1))
    if [ "${ok}" -eq 1 ]; then
        tmsg "ok   ${name}"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf 'FAIL %s\n' "${name}" >&2
        printf '     %s\n' "${detail}" >&2
    fi
}

# Assert that two strings are equal.
assert_equal() {
    local name="${1}"
    local expected="${2}"
    local actual="${3}"

    if [ "${expected}" = "${actual}" ]; then
        report 1 "${name}" ""
    else
        report 0 "${name}" "expected '${expected}', got '${actual}'"
    fi
}

# Assert that a command exits with a given status. The command's output is
# kept in LAST_OUTPUT so a following assertion can inspect it.
LAST_OUTPUT=""
assert_status() {
    local name="${1}"
    local expected="${2}"
    shift 2
    local actual

    LAST_OUTPUT="$("$@" 2>&1)"
    actual="$?"
    if [ "${actual}" = "${expected}" ]; then
        report 1 "${name}" ""
    else
        report 0 "${name}" "expected exit ${expected}, got ${actual}; output: ${LAST_OUTPUT}"
    fi
}

# Assert that the output of the last command contains a substring.
assert_output_contains() {
    local name="${1}"
    local needle="${2}"

    if [[ "${LAST_OUTPUT}" == *"${needle}"* ]]; then
        report 1 "${name}" ""
    else
        report 0 "${name}" "output does not contain '${needle}'; output: ${LAST_OUTPUT}"
    fi
}

# Assert that the output of the last command does not contain a substring.
assert_output_lacks() {
    local name="${1}"
    local needle="${2}"

    if [[ "${LAST_OUTPUT}" != *"${needle}"* ]]; then
        report 1 "${name}" ""
    else
        report 0 "${name}" "output unexpectedly contains '${needle}'; output: ${LAST_OUTPUT}"
    fi
}

# Fingerprint every file of the fixture by path, size and modification time.
# Used to prove that a dry run wrote nothing at all.
tree_state() {
    find "${WORKDIR}/sysfs" -type f -printf '%p %s %T@\n' | sort
}

# ==========================================================================
# Black box tests: the script as a command
# ==========================================================================

# The reporting command must keep working exactly as before, including its
# exit code, because monitoring uses it.
test_reporting() {
    assert_status "version exits 0" 0 "${BCACHEMGMT}" version
    assert_output_contains "version prints the version" "bcachemgmt 2."

    assert_status "help exits 0" 0 "${BCACHEMGMT}" help
    assert_output_contains "help lists the set-cache-mode command" "set-cache-mode"
    assert_output_contains "help lists the attach command" "attach"
    assert_output_contains "help lists the detach command" "detach"
    assert_output_lacks "help no longer lists doctor" "doctor"

    assert_status "unknown command exits 2" 2 "${BCACHEMGMT}" nonsense "${COMMON[@]}"
    assert_status "a removed command exits 2" 2 "${BCACHEMGMT}" doctor "${COMMON[@]}"
    assert_status "unknown option exits 2" 2 "${BCACHEMGMT}" status --nonsense

    assert_status "status exits 0" 0 "${BCACHEMGMT}" status "${COMMON[@]}"
    assert_output_contains "status shows the cached device" "bcache0"
    assert_output_contains "status shows the uncached device" "bcache1"

    assert_status "status filter selects one device" 0 "${BCACHEMGMT}" status "${COMMON[@]}" bcache0
    assert_output_lacks "status filter excludes the other device" "bcache1"

    # A backing device can also be addressed by its stable identifiers.
    assert_status "status filter by backing uuid" 0 \
        "${BCACHEMGMT}" status "${COMMON[@]}" ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee
    assert_output_contains "uuid filter finds bcache1" "bcache1"
    assert_output_lacks "uuid filter excludes bcache0" "/dev/sdb1"

    assert_status "status --long exits 0" 0 "${BCACHEMGMT}" status "${COMMON[@]}" --long
    assert_output_contains "long mode prints the details" "DETAILS"

    assert_status "status --json exits 0" 0 "${BCACHEMGMT}" status "${COMMON[@]}" --json
    assert_output_contains "json contains the cache mode" '"cache_mode": "writeback"'

    # The kernel has no dirty_data for a cache set; the summary must show
    # the sum over the attached backing devices instead of "?". Only bcache0
    # is attached, so the sum equals its own value.
    assert_status "status for the dirty sum exits 0" 0 "${BCACHEMGMT}" status "${COMMON[@]}"
    assert_output_contains "the cache set dirty data is summed" "dirty: 1.2G"
    assert_output_lacks "the cache set dirty data is not unknown" "dirty: ?"
    assert_status "status --json for the dirty sum exits 0" 0 "${BCACHEMGMT}" status "${COMMON[@]}" --json
    assert_output_contains "json carries the dirty sum" '"dirty_data": "1.2G"'
    assert_output_contains "json carries the dirty bytes" '"dirty_bytes": 1288699904'

    # The kernel prints these with a unit ("0.5k", "4.0k"); the JSON output
    # has to carry them as numbers, not as null. The neighbouring field tells
    # the cache set and the cache device apart.
    assert_output_contains "json carries the cache set block size in bytes" \
        '"dirty_bytes": 1288699904, "block_size": 512'
    assert_output_contains "json carries the cache device block size in bytes" \
        '"bucket_size": "512.0k", "block_size": 512'
    assert_output_contains "json carries the writeback rate in bytes" '"writeback_rate": 4096'
    # bcache1 has no writeback_rate in the fixture: still null, not zero.
    assert_output_contains "json keeps a missing writeback rate null" '"writeback_rate": null'
}

# Nothing may be written while the tool is pointed at a captured tree, and a
# dry run must describe every write it would have made.
test_write_refusals() {
    local before after

    assert_status "attach refuses a captured sysfs tree" 1 \
        "${BCACHEMGMT}" attach "${COMMON[@]}" bcache1
    assert_output_contains "attach explains the refusal" "refusing to modify devices"
    assert_status "detach refuses a captured sysfs tree" 1 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" bcache0
    assert_output_contains "detach explains the refusal" "refusing to modify devices"

    # A dry run must leave the tree untouched, and not only in content:
    # comparing modification times catches a write path that forgot
    # --dry-run even when it happens to write the value that was already
    # there, which a content check would not notice. The suite runs as root
    # often enough that making the tree read-only would prove nothing, so the
    # timestamps are the evidence.
    before="$(tree_state)"
    "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run --stop --force bcache0 >/dev/null 2>&1
    "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run --stop bcache1 >/dev/null 2>&1
    "${BCACHEMGMT}" attach "${COMMON[@]}" --dry-run --cache-mode writeback bcache1 >/dev/null 2>&1
    "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode none all >/dev/null 2>&1
    after="$(tree_state)"
    assert_equal "no dry run touched a single file" "${before}" "${after}"

    # The commands that need a device must say so instead of doing nothing.
    assert_status "attach without a device exits 2" 2 "${BCACHEMGMT}" attach "${COMMON[@]}"
    assert_status "detach without a device exits 2" 2 "${BCACHEMGMT}" detach "${COMMON[@]}"

    assert_status "an unknown device is reported" 1 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run nosuchdevice
    assert_output_contains "the unknown device is named" "no bcache backing device matches 'nosuchdevice'"

    # -B formats a disk, so it must not be accepted where it would be ignored.
    assert_status "-B outside attach exits 2" 2 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run -B /dev/sdz bcache0
    assert_output_contains "the misplaced -B is named" "belongs to 'attach'"
}

# The non-destructive cache mode change. It must refuse a captured tree like
# every other changing command, and its dry run must describe the switch
# precisely enough to be reviewed before the same call is made for real.
test_set_cache_mode() {
    local before after

    assert_status "set-cache-mode refuses a captured sysfs tree" 1 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --cache-mode writethrough bcache0
    assert_output_contains "set-cache-mode explains the refusal" "refusing to modify devices"

    assert_status "set-cache-mode without --cache-mode exits 2" 2 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run bcache0
    assert_output_contains "the missing mode is named" "needs --cache-mode MODE"

    assert_status "set-cache-mode without a device exits 2" 2 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode none
    assert_output_contains "the missing device is named" "needs at least one device"

    assert_status "an invalid mode exits 2" 2 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode turbo bcache0
    assert_output_contains "the allowed modes are listed" \
        "expected writethrough, writeback, writearound or none"

    # The dry run has to name the device, the old value and the new one:
    # that triple is what makes it reviewable.
    assert_status "set-cache-mode --dry-run exits 0" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode writethrough bcache0
    assert_output_contains "the dry run announces itself" "Dry run: nothing will be changed"
    assert_output_contains "the dry run describes the switch" \
        "would have set cache_mode of bcache0 (/dev/sdb1) from 'writeback' to 'writethrough'"
    assert_output_contains "the dry run counts the devices" "1 device(s) would be changed"

    # Leaving writeback must point at the dirty data that stays behind.
    assert_output_contains "the dirty data is called out" "of dirty data stays in the cache"

    # Entering writeback must state what a failing cache device now costs.
    assert_status "switching to writeback exits 0" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode writeback bcache1
    assert_output_contains "the writeback risk is stated" "losing that device"
    assert_output_contains "the missing cache is stated" "no cache attached"

    # A device that already has the mode is a no-op, not an error.
    assert_status "an unchanged mode exits 0" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode writeback bcache0
    assert_output_contains "the no-op is named" "cache mode is already writeback"
    assert_output_contains "the no-op counts as no change" "0 device(s) would be changed"

    # "all" addresses every backing device in one call.
    assert_status "set-cache-mode all exits 0" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode writearound all
    assert_output_contains "all reaches bcache0" "cache_mode of bcache0"
    assert_output_contains "all reaches bcache1" "cache_mode of bcache1"
    assert_output_contains "all counts both devices" "2 device(s) would be changed"

    # The mode is settable by environment variable like every other option,
    # and the short option works as well.
    assert_status "the mode can come from the environment" 0 \
        env BCACHEMGMT_CACHE_MODE=none "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run bcache0
    assert_output_contains "the environment value is used" "to 'none'"
    assert_status "the short option -m works" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" -n -m writearound bcache0
    assert_output_contains "the short option value is used" "to 'writearound'"

    # The mode is persistent, so the old advice to re-apply it at boot must
    # be gone.
    assert_output_lacks "no reboot advice any more" "runtime setting"

    # And none of it may have touched a single byte of the fixture.
    before="$(tree_state)"
    "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --verbose --cache-mode none all \
        >/dev/null 2>&1
    after="$(tree_state)"
    assert_equal "set-cache-mode --dry-run wrote nothing" "${before}" "${after}"
}

# Addressing a whole cache set in one call. The fixture has bcache0 attached
# to the cache set and bcache1 attached to nothing, so a --cache-set run that
# reaches only bcache0 proves the selection really follows the set instead of
# behaving like "all".
test_set_cache_mode_cache_set() {
    local uuid="5a3c1f2e-8b7d-4c11-9a2f-000000000001"
    local before after

    assert_status "set-cache-mode --cache-set exits 0" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run \
        --cache-mode writethrough --cache-set "${uuid}"
    assert_output_contains "the cache set is named" "Cache set ${uuid}"
    assert_output_contains "the number of members is named" "1 attached backing device(s)"
    assert_output_contains "the member is changed" \
        "would have set cache_mode of bcache0 (/dev/sdb1) from 'writeback' to 'writethrough'"
    assert_output_lacks "the unattached device is left alone" "cache_mode of bcache1"

    # A cache device stands in for its set, so the SSD path an operator has
    # in front of them is enough to address everything it caches.
    assert_status "a cache device names the set" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run \
        --cache-mode writearound -c /dev/nvme0n1p1
    assert_output_contains "the resolved set is named" "Cache set ${uuid}"

    # Like every other option it is settable from the environment.
    assert_status "the cache set can come from the environment" 0 \
        env "BCACHEMGMT_CACHE_SET=${uuid}" "${BCACHEMGMT}" set-cache-mode \
        "${COMMON[@]}" --dry-run --cache-mode none
    assert_output_contains "the environment value is used" "Cache set ${uuid}"

    assert_status "an unknown cache set exits 1" 1 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run \
        --cache-mode none --cache-set nosuchset
    assert_output_contains "the unknown cache set is named" "no cache set matches 'nosuchset'"

    # Mixing the two ways of naming targets is a usage error, not a silent
    # decision in favour of one of them.
    assert_status "--cache-set with a device exits 2" 2 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run \
        --cache-mode none --cache-set "${uuid}" bcache0
    assert_output_contains "the conflict is explained" \
        "either --cache-set or device arguments, not both"

    # The missing-device message has to offer the cache set as a way out.
    assert_status "set-cache-mode without a target exits 2" 2 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode none
    assert_output_contains "the cache set is offered" "--cache-set UUID"

    before="$(tree_state)"
    "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --verbose \
        --cache-mode none --cache-set "${uuid}" >/dev/null 2>&1
    after="$(tree_state)"
    assert_equal "the cache set dry run wrote nothing" "${before}" "${after}"
}

# Adding a registered backing device to a cache set, reviewed as a dry run.
test_attach() {
    local uuid="5a3c1f2e-8b7d-4c11-9a2f-000000000001"

    assert_status "attach --dry-run exits 0" 0 \
        "${BCACHEMGMT}" attach "${COMMON[@]}" --dry-run bcache1
    assert_output_contains "the attach is described" \
        "would have attached /dev/sdc1 (bcache1) to cache set ${uuid}"

    # With exactly one cache set it is found automatically; naming it by its
    # cache device must lead to the same set.
    assert_status "attach to a named cache set exits 0" 0 \
        "${BCACHEMGMT}" attach "${COMMON[@]}" --dry-run --cache-set /dev/nvme0n1p1 bcache1
    assert_output_contains "the named set is used" "to cache set ${uuid}"

    # --cache-mode sets the mode of the attached device in the same run.
    assert_status "attach with a cache mode exits 0" 0 \
        "${BCACHEMGMT}" attach "${COMMON[@]}" --dry-run --cache-mode writeback bcache1
    assert_output_contains "the mode is set after attaching" \
        "would have set cache_mode of bcache1 (/dev/sdc1) from 'writethrough' to 'writeback'"
    assert_output_lacks "the device is not reported as uncached" "no cache attached"

    assert_status "an attached device is a no-op" 0 \
        "${BCACHEMGMT}" attach "${COMMON[@]}" --dry-run bcache0
    assert_output_contains "the no-op is named" "bcache0: already attached"

    # A fresh disk must pass the guards; one that does not exist cannot.
    assert_status "a missing fresh disk is refused" 1 \
        "${BCACHEMGMT}" attach "${COMMON[@]}" --dry-run -B /dev/nosuchdisk
    assert_output_contains "the missing disk is named" "device does not exist: /dev/nosuchdisk"

    # The fresh disks can come from the environment as a comma separated
    # list, and the guard still sees each of them.
    assert_status "fresh disks can come from the environment" 1 \
        env BCACHEMGMT_BACKING="/dev/nosuchdisk1, /dev/nosuchdisk2" \
        "${BCACHEMGMT}" attach "${COMMON[@]}" --dry-run
    assert_output_contains "the first listed disk is checked" "/dev/nosuchdisk1"

    # The variable belongs to "attach" only; exported in a shell it must not
    # break the other commands.
    assert_status "the variable does not affect status" 0 \
        env BCACHEMGMT_BACKING=/dev/nosuchdisk1 "${BCACHEMGMT}" status "${COMMON[@]}"
}

# Removing a backing device from its cache set, with and without --stop.
test_detach() {
    local uuid="5a3c1f2e-8b7d-4c11-9a2f-000000000001"

    assert_status "detach --dry-run exits 0" 0 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run bcache0
    assert_output_contains "the detach is described" \
        "would have detached /dev/sdb1 (bcache0) from cache set ${uuid}"
    assert_output_lacks "without --stop nothing is stopped" "stopped"

    assert_status "detach --stop --dry-run exits 0" 0 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run --stop bcache0
    assert_output_contains "the detach comes first" "would have detached /dev/sdb1"
    assert_output_contains "the stop follows" "would have stopped bcache device bcache0 on /dev/sdb1"

    # An uncached device has nothing to detach; --stop still stops it.
    assert_status "detach of an uncached device exits 0" 0 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run bcache1
    assert_output_contains "the no-op is named" "bcache1: no cache attached, nothing to detach"
    assert_status "stop of an uncached device exits 0" 0 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run --stop bcache1
    assert_output_contains "the uncached device is stopped" "would have stopped bcache device bcache1"

    assert_status "--stop can come from the environment" 0 \
        env BCACHEMGMT_STOP=1 "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run bcache1
    assert_output_contains "the environment value is used" "would have stopped"
}

# ==========================================================================
# White box tests: functions in isolation
# ==========================================================================

# Source the script. It defines everything without running a command, so its
# functions can be called directly. This is the only way to exercise the
# write path, which real invocations refuse against a captured tree.
load_script() {
    # shellcheck source=/dev/null
    . "${BCACHEMGMT}"
    # The sourced script turns errexit on for its own benefit; the test suite
    # deliberately runs commands that fail, so it is turned back off here.
    set +e
    SYSFS_ROOT="${WORKDIR}/sysfs"
    DRY_RUN=0
    VERBOSE=0   # the script's own verbosity, not the suite's
    LIVE_SYSTEM=0
    JSON_OUTPUT=0
    DEVICE_FILTER=()
}

# Forget the collected state and read the fixture again.
recollect() {
    BDEV=(); BDEV_ORDER=(); CDEV=(); CDEV_ORDER=(); CSET=(); CSET_ORDER=()
    FLASH_VOLUMES=(); REGISTERED=()
    collect_state
}

# Sizes are what the kernel reformats behind the tool's back, so their
# normalization is the single most failure prone comparison in the script.
test_size_normalization() {
    assert_equal "plain bytes"        "4096"       "$(size_to_bytes 4096)"
    assert_equal "kilobytes"          "1024"       "$(size_to_bytes 1k)"
    assert_equal "kernel style zero"  "0"          "$(size_to_bytes 0.0k)"
    assert_equal "megabytes"          "4194304"    "$(size_to_bytes 4M)"
    assert_equal "kernel style float" "4194304"    "$(size_to_bytes 4.0M)"
    assert_equal "fractional size"    "1610612736" "$(size_to_bytes 1.5G)"
    assert_equal "terabytes"          "1099511627776" "$(size_to_bytes 1T)"
    assert_equal "leading zero digit" "8"          "$(size_to_bytes 08)"
    assert_equal "garbage is unknown" ""           "$(size_to_bytes lots)"
    assert_equal "empty is unknown"   ""           "$(size_to_bytes '')"

    if size_is_zero "0.0k"; then report 1 "0.0k counts as zero" ""; else report 0 "0.0k counts as zero" "not detected"; fi
    if size_is_zero "1.2G"; then report 0 "1.2G is not zero" "wrongly detected"; else report 1 "1.2G is not zero" ""; fi

    # The kernel's own formatting (bch_hprint): at least one division, a
    # truncated decimal in 1024ths, and a switch of unit at 1000.
    assert_equal "hprint of zero"           "0.0k"   "$(bytes_to_hprint 0)"
    assert_equal "hprint below one k"       "0.9k"   "$(bytes_to_hprint 1023)"
    assert_equal "hprint of one M"          "1.0M"   "$(bytes_to_hprint 1048576)"
    assert_equal "hprint switches at 1000"  "0.9M"   "$(bytes_to_hprint 1024000)"
    assert_equal "hprint keeps 999k"        "999.0k" "$(bytes_to_hprint 1022976)"
    assert_equal "hprint truncates"         "1.1G"   "$(bytes_to_hprint 1288490188)"
    assert_equal "hprint rejects garbage"   ""       "$(bytes_to_hprint lots)"

    # Reading a kernel size back must give the smallest value that prints
    # the same way, so a single device survives the round trip unchanged.
    assert_equal "min bytes of 1.2G"        "1288699904" "$(hprint_to_min_bytes 1.2G)"
    assert_equal "min bytes of 0.0k"        "0"          "$(hprint_to_min_bytes 0.0k)"
    assert_equal "min bytes of 512.0k"      "524288"     "$(hprint_to_min_bytes 512.0k)"
    assert_equal "min bytes of 0.9k"        "922"        "$(hprint_to_min_bytes 0.9k)"
    assert_equal "min bytes of plain bytes" "4096"       "$(hprint_to_min_bytes 4096)"
    assert_equal "min bytes of garbage"     ""           "$(hprint_to_min_bytes lots)"
    # The kernel changes the unit at 1000, so "0.9M" starts at 1000k and not
    # at 922k, which it prints as "922.0k".
    assert_equal "min bytes of 0.9M"        "1024000"    "$(hprint_to_min_bytes 0.9M)"
    assert_equal "min bytes of 0.9G"        "1048576000" "$(hprint_to_min_bytes 0.9G)"

    # The same values as JSON members.
    assert_equal "json bytes of 0.5k"       '"x": 512'  "$(json_kv_bytes x 0.5k)"
    assert_equal "json bytes of 4.0k"       '"x": 4096' "$(json_kv_bytes x 4.0k)"
    assert_equal "json bytes of 0.0k"       '"x": 0'    "$(json_kv_bytes x 0.0k)"
    assert_equal "json bytes of plain 512"  '"x": 512'  "$(json_kv_bytes x 512)"
    assert_equal "json bytes of nothing"    '"x": null' "$(json_kv_bytes x '')"

    local s
    for s in 0.0k 0.9k 1.2G 9.9M 999.9k 512.0k 3.7T 0.9M 0.9G 0.9T 0.9P; do
        assert_equal "round trip of ${s}" "${s}" "$(bytes_to_hprint "$(hprint_to_min_bytes "${s}")")"
    done
}

# A device usually has several /dev/disk/by-id links. The readable one with
# model and serial number has to win over the worldwide identifiers, which for
# NVMe share the "nvme-" prefix with it. Lower ranks win.
test_byid_rank() {
    assert_equal "rank of an NVMe model name"  "10" "$(byid_rank nvme-Samsung_SSD_980_PRO_1TB_S5GXNX0R123456)"
    assert_equal "rank of an NVMe partition"   "10" "$(byid_rank nvme-Samsung_SSD_980_PRO_1TB_S5GXNX0R123456-part1)"
    assert_equal "rank of an ATA model name"   "10" "$(byid_rank ata-Samsung_SSD_870_S5Y2NJ0R123456)"
    assert_equal "rank of an NVMe EUI"         "50" "$(byid_rank nvme-eui.002538b111b2c3d4)"
    assert_equal "rank of an NVMe UUID"        "50" "$(byid_rank nvme-uuid.aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee)"
    assert_equal "rank of a composed NVMe id"  "50" "$(byid_rank nvme-nvme.144d-53354758-53616d73756e67-00000001)"
    assert_equal "rank of a WWN"               "50" "$(byid_rank wwn-0x5002538f12345678)"
    assert_equal "rank of a device mapper name" "90" "$(byid_rank dm-name-vg0-root)"
}

# On current udev, a legacy NVMe model/serial link coexists with the
# namespace-qualified name. Exercise the actual map builder with symlinks
# outside /dev; no real disks or privileged operations are needed.
test_byid_map() {
    local root dir
    local legacy="nvme-Example_SSD_SERIAL_123"
    root="$(mktemp -d "${WORKDIR}/by-id.XXXXXX")"
    dir="${root}/by-id"
    mkdir -p "${dir}" "${root}/devices"
    touch "${root}/devices/nvme0n1" "${root}/devices/nvme0n1p1" \
        "${root}/devices/nvme0n2"
    ln -s ../devices/nvme0n1 "${dir}/${legacy}"
    ln -s ../devices/nvme0n1 "${dir}/${legacy}_1"
    ln -s ../devices/nvme0n1 "${dir}/nvme-eui.001"
    ln -s ../devices/nvme0n1p1 "${dir}/${legacy}-part1"
    ln -s ../devices/nvme0n1p1 "${dir}/${legacy}_1-part1"
    ln -s ../devices/nvme0n2 "${dir}/${legacy}_2"
    ln -s ../devices/nvme0n2 "${dir}/nvme-eui.002"
    ln -s ../devices/missing "${dir}/nvme-missing"
    build_byid_map "${dir}"
    assert_equal "namespace-qualified NVMe name is preferred" "${legacy}_1" "$(byid_for nvme0n1)"
    assert_equal "namespace-qualified partition is preferred" "${legacy}_1-part1" "$(byid_for nvme0n1p1)"
    assert_equal "other namespace keeps its model name" "${legacy}_2" "$(byid_for nvme0n2)"
    assert_status "legacy NVMe name still resolves" 0 byid_is_link_of "${legacy}" nvme0n1
    assert_status "worldwide NVMe name still resolves" 0 byid_is_link_of nvme-eui.001 nvme0n1
    assert_status "a broken link is ignored" 1 byid_is_link_of nvme-missing missing
    rm -- "${dir}/${legacy}_1"
    build_byid_map "${dir}"
    assert_equal "legacy model name remains the fallback" "${legacy}" "$(byid_for nvme0n1)"
    assert_status "a removed link no longer resolves after rebuilding" 1 byid_is_link_of "${legacy}_1" nvme0n1
    mkdir "${root}/empty"
    build_byid_map "${root}/empty"
    assert_equal "an empty map has no preferred names" "" "$(byid_for nvme0n1)"
    assert_status "an empty map has no aliases" 1 byid_is_link_of "${legacy}" nvme0n1
}

# Every by-id link of a device addresses it, not only the displayed one.
# The map is filled by hand, because the fixture has no /dev/disk/by-id.
test_byid_addressing() {
    recollect
    BYID_KERNEL=(
        ["wwn-0x5002538f12345678-part1"]="sdb1"
        ["wwn-0x5002538f12345678"]="sdb"
        ["nvme-eui.002538b111b2c3d4-part1"]="nvme0n1p1"
    )
    assert_equal "a by-id name addresses its backing device" "0" \
        "$(resolve_backing_indices wwn-0x5002538f12345678-part1)"
    assert_equal "a by-id path addresses its backing device" "0" \
        "$(resolve_backing_indices /dev/disk/by-id/wwn-0x5002538f12345678-part1)"
    assert_equal "the by-id name of the whole disk does not match" "" \
        "$(resolve_backing_indices wwn-0x5002538f12345678)"
    assert_equal "an unknown by-id name does not match" "" \
        "$(resolve_backing_indices wwn-0x0000000000000000)"
    assert_equal "a by-id name addresses its cache device" "0" \
        "$(resolve_cache_device_index nvme-eui.002538b111b2c3d4-part1)"
    assert_equal "a backing by-id name is no cache device" "" \
        "$(resolve_cache_device_index wwn-0x5002538f12345678-part1)"
    # An explicit by-id path must refer to the actual link, not an
    # unrelated label or a kernel name with the same spelling.
    BDEV["1|label"]="wwn-0x5002538f12345678-part1"
    assert_equal "explicit backing by-id path ignores a different device label" "0" \
        "$(resolve_backing_indices /dev/disk/by-id/wwn-0x5002538f12345678-part1)"
    assert_status "ambiguous bare by-id name is refused" 1 resolve_one_backing wwn-0x5002538f12345678-part1
    BDEV["1|label"]="nvme-eui.002538b111b2c3d4-part1"
    assert_equal "cache by-id path cannot select a backing label" "" \
        "$(resolve_backing_indices /dev/disk/by-id/nvme-eui.002538b111b2c3d4-part1)"
    assert_equal "nonexistent backing by-id path is not a kernel name" "" \
        "$(resolve_backing_indices /dev/disk/by-id/sdb1)"
    assert_equal "nonexistent cache by-id path is not a kernel name" "" \
        "$(resolve_cache_device_index /dev/disk/by-id/nvme0n1p1)"
    assert_equal "explicit cache by-id path resolves" "0" \
        "$(resolve_cache_device_index /dev/disk/by-id/nvme-eui.002538b111b2c3d4-part1)"
    assert_equal "explicit cache by-id path resolves its cache set" "${CDEV[0|cache_set]}" \
        "$(resolve_cache_set_uuid /dev/disk/by-id/nvme-eui.002538b111b2c3d4-part1)"
    BYID_KERNEL=()
    recollect
}

# Naming a device twice must not run a command on it twice, and a name that
# does not resolve must stop the command before the first change.
test_duplicate_devices() {
    assert_status "detach of a device named three times exits 0" 0 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run --stop bcache0 sdb1 /dev/sdb1
    assert_equal "it is detached once" "1" "$(grep -c 'would have detached' <<<"${LAST_OUTPUT}")"
    assert_equal "it is stopped once"  "1" "$(grep -c 'would have stopped' <<<"${LAST_OUTPUT}")"

    assert_status "set-cache-mode of a device named twice exits 0" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode none bcache0 sdb1
    assert_output_contains "it is counted once" "1 device(s) would be changed"
    assert_status "a device next to 'all' exits 0" 0 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode none bcache1 all
    assert_output_contains "both devices are counted once" "2 device(s) would be changed"

    assert_status "attach of a device named twice exits 0" 0 \
        "${BCACHEMGMT}" attach "${COMMON[@]}" --dry-run --cache-mode writeback bcache1 sdc1
    assert_equal "it is attached once" "1" "$(grep -c 'would have attached' <<<"${LAST_OUTPUT}")"
    assert_equal "its mode is set once" "1" "$(grep -c 'would have set cache_mode' <<<"${LAST_OUTPUT}")"

    assert_status "detach with an unknown last name exits 1" 1 \
        "${BCACHEMGMT}" detach "${COMMON[@]}" --dry-run bcache0 nonsense
    assert_output_contains "the unknown name is reported" "matches 'nonsense'"
    assert_output_lacks "nothing is detached before that" "would have detached"
    assert_status "set-cache-mode with an unknown last name exits 1" 1 \
        "${BCACHEMGMT}" set-cache-mode "${COMMON[@]}" --dry-run --cache-mode none bcache0 nonsense
    assert_output_lacks "no mode is changed before that" "would have set"
}

# The resolved list keeps the order of the arguments, and a fresh disk that
# is given twice for "attach -B" is formatted once.
test_target_lists() {
    recollect
    DEVICE_FILTER=(bcache1 sdb1 all sdc1)
    resolve_targets
    assert_equal "targets are unique and keep their order" "1 0" "${TARGETS[*]}"
    BYID_KERNEL=(["ata-test-part1"]="sdb1" ["wwn-test-part1"]="sdb1")
    DEVICE_FILTER=(bcache0 /dev/disk/by-id/ata-test-part1 wwn-test-part1 sdb1)
    resolve_targets
    assert_equal "registered aliases resolve to one target" "0" "${TARGETS[*]}"
    BYID_KERNEL=()
    DEVICE_FILTER=()
    TARGETS=()

    mkdir -p "${SYSFS_ROOT}/block/sdz/sdz1" "${SYSFS_ROOT}/block/sdy"
    : >"${SYSFS_ROOT}/block/sdz/sdz1/partition"
    ln -s /dev/sdz1 "${WORKDIR}/by-id-sdz1"
    NEW_BACKING=(/dev/sdz1 /dev/sdy "${WORKDIR}/by-id-sdz1" /dev/sdy)
    dedupe_new_backing >/dev/null
    assert_equal "fresh disks are unique and keep their order" "/dev/sdz1 /dev/sdy" "${NEW_BACKING[*]}"
    NEW_BACKING=(/dev/sdy)
    LAST_OUTPUT="$(dedupe_new_backing)"
    assert_equal "a single fresh disk is not commented on" "" "${LAST_OUTPUT}"
    NEW_BACKING=()
    rm -f -- "${WORKDIR}/by-id-sdz1"
    rm -rf -- "${SYSFS_ROOT}/block/sdz" "${SYSFS_ROOT}/block/sdy"
}

# Real block-device identity is the device number, not the basename of a
# node or symlink. Mock stat, but use the actual sysfs lookup and actual
# partition directories; no block device or root permission is needed.
test_fresh_target_identity() {
    local old_sysfs="${SYSFS_ROOT}" old_live="${LIVE_SYSTEM}"
    local fake
    fake="$(mktemp -d "${WORKDIR}/fresh-id.XXXXXX")"
    SYSFS_ROOT="${fake}"
    LIVE_SYSTEM=1
    mkdir -p "${fake}/dev/block" "${fake}/block/nvme9n1/nvme9n1p1" \
        "${fake}/block/nvme9n1/nvme9n1p2"
    : >"${fake}/block/nvme9n1/nvme9n1p1/partition"
    : >"${fake}/block/nvme9n1/nvme9n1p2/partition"
    ln -s ../../block/nvme9n1 "${fake}/dev/block/259:0"
    ln -s ../../block/nvme9n1/nvme9n1p1 "${fake}/dev/block/259:1"
    ln -s ../../block/nvme9n1/nvme9n1p2 "${fake}/dev/block/259:2"

    # stat's hexadecimal major/minor also tests the decimal sysfs lookup.
    stat() {
        local arg node=""
        for arg in "$@"; do node="${arg}"; done
        case "${node}" in
            /dev/nvme9n1) printf '103:0\n' ;;
            /dev/nvme9n1p1|/alias/custom-node) printf '103:1\n' ;;
            /other/nvme9n1p1) printf '103:2\n' ;;
            /dev/unknown) printf '103:9\n' ;;
            *) return 1 ;;
        esac
    }

    assert_equal "a differently named block node resolves by device number" "nvme9n1p1" \
        "$(kernel_name_of_path /alias/custom-node)"
    assert_equal "an identical basename can refer to a different device" "nvme9n1p2" \
        "$(kernel_name_of_path /other/nvme9n1p1)"
    assert_status "a block node without a matching sysfs device is rejected" 1 \
        kernel_name_of_path /dev/unknown
    NEW_BACKING=(/dev/nvme9n1p1 /alias/custom-node /other/nvme9n1p1)
    dedupe_new_backing >/dev/null
    assert_equal "fresh nodes deduplicate by identity, not basename" \
        "/dev/nvme9n1p1 /other/nvme9n1p1" "${NEW_BACKING[*]}"

    FORCE=1
    NEW_BACKING=(/dev/nvme9n1 /alias/custom-node)
    assert_status "whole disk and its partition cannot both be formatted even with force" 1 \
        dedupe_new_backing
    NEW_BACKING=(/alias/custom-node /dev/nvme9n1)
    assert_status "overlap is refused in either argument order" 1 dedupe_new_backing
    NEW_BACKING=()
    FORCE=0
    unset -f stat
    SYSFS_ROOT="${old_sysfs}"
    LIVE_SYSTEM="${old_live}"
    rm -rf -- "${fake}"
}

# A disk that shares its space with a registered bcache device has to be
# recognized without holder links, which the kernel does not create for an
# idle device. The fixture has none either.
test_registered_overlap() {
    local nvme="${SYSFS_ROOT}/block/nvme0n1"
    local disk="${SYSFS_ROOT}/block/sdz"

    : >"${nvme}/nvme0n1p1/partition"
    assert_equal "a registered partition is found from the whole disk" "nvme0n1p1" \
        "$(registered_overlap_of "${nvme}")"
    assert_equal "a registered partition does not overlap with itself" "" \
        "$(registered_overlap_of "${nvme}/nvme0n1p1")"
    mkdir -p "${nvme}/nvme0n1p2"
    : >"${nvme}/nvme0n1p2/partition"
    assert_equal "a neighbouring partition is free to use" "" \
        "$(registered_overlap_of "${nvme}/nvme0n1p2")"

    mkdir -p "${disk}/sdz1"
    : >"${disk}/sdz1/partition"
    assert_equal "a disk with a plain partition does not overlap" "" \
        "$(registered_overlap_of "${disk}")"
    mkdir -p "${disk}/bcache"
    assert_equal "a registered whole disk is found from its partition" "sdz" \
        "$(registered_overlap_of "${disk}/sdz1")"

    rm -rf -- "${SYSFS_ROOT:?}/block/sdz" "${SYSFS_ROOT:?}/block/nvme0n1/nvme0n1p2"
    rm -f -- "${SYSFS_ROOT:?}/block/nvme0n1/nvme0n1p1/partition"
}

# Reading a multiple-choice attribute must yield the selected word, and the
# collected state must contain what the fixture declares.
test_collection() {
    collect_state
    assert_equal "two backing devices found" "2" "${#BDEV_ORDER[@]}"
    assert_equal "one cache device found"    "1" "${#CDEV_ORDER[@]}"
    assert_equal "one cache set found"       "1" "${#CSET_ORDER[@]}"
    assert_equal "the selected cache mode is read" "writeback" "${BDEV[0|cache_mode]}"
    assert_equal "the bcache device is resolved"   "bcache0"   "${BDEV[0|bcache_dev]}"
    assert_equal "the cache set link is resolved"  "5a3c1f2e-8b7d-4c11-9a2f-000000000001" "${BDEV[0|cache_set]}"
    assert_equal "the uncached device has no set"  ""          "${BDEV[1|cache_set]}"

    # The block size handed to make-bcache for a fresh disk comes from here.
    assert_equal "the cache set block size is read in bytes" "512" \
        "$(cache_set_block_bytes 5a3c1f2e-8b7d-4c11-9a2f-000000000001)"
}

# The dirty data of a cache set is the sum over its attached backing
# devices. The fixture attaches only bcache0, so the other cases are set up
# by editing the collected state and summing again.
test_cache_set_dirty() {
    recollect
    assert_equal "one attached device sums to its own value" "1.2G" "${CSET[0|dirty_data]}"
    assert_equal "the sum is also kept in bytes" "1288699904" "${CSET[0|dirty_bytes]}"

    # A second attached device is added to the sum.
    BDEV["1|cache_set"]="${CSET[0|uuid]}"
    BDEV["1|dirty_data"]="512.0M"
    sum_cache_set_dirty
    assert_equal "two attached devices are added" "1.7G" "${CSET[0|dirty_data]}"
    assert_equal "two attached devices in bytes" "1825570816" "${CSET[0|dirty_bytes]}"

    # One unreadable value makes the whole sum unknown, not smaller.
    BDEV["1|dirty_data"]=""
    sum_cache_set_dirty
    assert_equal "an unreadable device makes the sum unknown" "" "${CSET[0|dirty_data]}"
    assert_equal "an unreadable device leaves no byte count" "" "${CSET[0|dirty_bytes]}"

    # A detached device does not count. A set without any attached device is
    # unknown, not zero: it can still hold the dirty data of a backing device
    # that was stopped or is missing, and sysfs does not show that.
    recollect
    BDEV["0|cache_set"]=""
    sum_cache_set_dirty
    assert_equal "a set without backing devices is unknown" "" "${CSET[0|dirty_data]}"
    assert_equal "a set without backing devices has no byte count" "" "${CSET[0|dirty_bytes]}"

    # An attached device without dirty data is a real zero.
    recollect
    BDEV["0|dirty_data"]="0.0k"
    sum_cache_set_dirty
    assert_equal "a clean attached device reports zero" "0.0k" "${CSET[0|dirty_data]}"
    assert_equal "a clean attached device has zero bytes" "0" "${CSET[0|dirty_bytes]}"

    recollect
}

# The write half of "set-cache-mode", exercised one level below the guard
# that refuses a captured tree. It must write cache_mode and nothing else,
# and it must recognize a device that is already in the wanted mode.
test_set_cache_mode_write() {
    local before after neighbour

    recollect
    neighbour="$(cat "${WORKDIR}/sysfs/block/sdb/sdb1/bcache/writeback_percent")"

    CACHE_MODE_CHANGED=0
    before="$(tree_state)"
    set_cache_mode_one 0 "${BDEV[0|cache_mode]}" >/dev/null
    after="$(tree_state)"
    assert_equal "an unchanged mode is not counted" "0" "${CACHE_MODE_CHANGED}"
    assert_equal "an unchanged mode writes nothing"  "${before}" "${after}"

    set_cache_mode_one 0 writearound >/dev/null
    assert_equal "the new mode was written" "writearound" \
        "$(cat "${WORKDIR}/sysfs/block/sdb/sdb1/bcache/cache_mode")"
    assert_equal "the change was counted" "1" "${CACHE_MODE_CHANGED}"

    # Only cache_mode may move. writeback_percent is the neighbour a write
    # aimed at the wrong path would most plausibly hit, so an unchanged value
    # proves the write stayed where it belongs.
    assert_equal "the neighbouring attribute is untouched" "${neighbour}" \
        "$(cat "${WORKDIR}/sysfs/block/sdb/sdb1/bcache/writeback_percent")"
}

# The write half of "attach" and "detach --stop". The kernel reacts to these
# writes by creating or removing links, which a captured tree cannot do, so
# each test puts the tree into the state the kernel would produce before the
# function starts to wait for it. The waits then return at once instead of
# running into their timeout, and what is left to check is the write itself.
test_attach_detach_write() {
    local uuid="5a3c1f2e-8b7d-4c11-9a2f-000000000001"
    local sdc="${WORKDIR}/sysfs/block/sdc/sdc1/bcache"
    local sdb="${WORKDIR}/sysfs/block/sdb/sdb1/bcache"

    recollect
    ASSUME_YES=1

    # attach: bcache1 is uncached in the snapshot, the link already exists.
    ln -s "../../../../fs/bcache/${uuid}" "${sdc}/cache"
    attach_one 1 "${uuid}" >/dev/null
    assert_equal "attach writes the cache set uuid" "${uuid}" "$(cat "${sdc}/attach")"
    assert_equal "attach updates the snapshot" "${uuid}" "${BDEV[1|cache_set]}"

    # detach --stop: bcache0 is attached in the snapshot, the link and the
    # block device are already gone.
    rm -f -- "${sdb}/cache"
    mv "${WORKDIR}/sysfs/block/bcache0" "${WORKDIR}/bcache0.moved"
    DO_STOP=1
    detach_one 0 >/dev/null
    DO_STOP=0
    assert_equal "detach writes 1 to detach" "1" "$(cat "${sdb}/detach")"
    assert_equal "--stop writes 1 to stop"   "1" "$(cat "${sdb}/stop")"

    # Put the fixture back for the tests that follow.
    mv "${WORKDIR}/bcache0.moved" "${WORKDIR}/sysfs/block/bcache0"
    ln -s "../../../../fs/bcache/${uuid}" "${sdb}/cache"
    rm -f -- "${sdc}/cache"
    : >"${sdb}/detach"; : >"${sdb}/stop"; : >"${sdc}/attach"
    ASSUME_YES=0
    recollect
}

# An attach must be verified before the command reports success or logs a
# change. The captured tree does not create the kernel link after a write, so
# replace only the wait to reproduce a link that never appears.
test_attach_verification() {
    local uuid="5a3c1f2e-8b7d-4c11-9a2f-000000000001"
    local sdc="${WORKDIR}/sysfs/block/sdc/sdc1/bcache"
    local wrong="${WORKDIR}/sysfs/fs/bcache/00000000-0000-0000-0000-000000000002"
    local out rc

    recollect
    out="$(
        wait_for_condition() { return 1; }
        audit() { printf 'AUDITED: %s\n' "$*"; }
        attach_one 1 "${uuid}" 2>&1
    )"
    rc="$?"
    assert_equal "an unverified attach exits non-zero" "1" "${rc}"
    if [[ "${out}" == *"AUDITED:"* ]]; then
        report 0 "an unverified attach is not audited" "got: ${out}"
    else
        report 1 "an unverified attach is not audited" ""
    fi

    # An existing link to a different cache set is not proof of success.
    mkdir -p "${wrong}"
    ln -s "${wrong}" "${sdc}/cache"
    if backing_attached_to_set "${sdc}" "${uuid}"; then
        report 0 "a link to the wrong cache set is refused" "wrong link accepted"
    else
        report 1 "a link to the wrong cache set is refused" ""
    fi
    rm -f -- "${sdc}/cache"
    rmdir -- "${wrong}"
    : >"${sdc}/attach"
    recollect
}

# A cache set with 512-byte blocks can accept a fresh 4Kn backing device only
# if make-bcache is given the larger logical block size. --force must clear
# foreign signatures before it asks make-bcache to format the disk.
test_fresh_format_plan() {
    local uuid="5a3c1f2e-8b7d-4c11-9a2f-000000000001"
    local disk="${WORKDIR}/sysfs/block/sdz"
    local out

    mkdir -p "${disk}/queue" "${disk}/sdz1"
    printf '4096' >"${disk}/queue/logical_block_size"
    : >"${disk}/sdz1/partition"
    assert_equal "partition inherits 4Kn logical block size" "4096" \
        "$(logical_block_bytes /dev/sdz1)"

    NEW_BACKING=(/dev/sdz1)
    DRY_RUN=1
    out="$(format_backing_devices "${uuid}")"
    if [[ "${out}" == *"make-bcache --block 4096 -B /dev/sdz1"* ]]; then
        report 1 "fresh 4Kn disk gets a 4096-byte superblock" ""
    else
        report 0 "fresh 4Kn disk gets a 4096-byte superblock" "got: ${out}"
    fi

    FORCE=1
    out="$(format_backing_devices "${uuid}")"
    if [[ "${out}" == *"wipefs --all --force -- /dev/sdz1"*"make-bcache --block 4096 -B /dev/sdz1"* ]]; then
        report 1 "force wipes signatures before formatting" ""
    else
        report 0 "force wipes signatures before formatting" "got: ${out}"
    fi

    FORCE=0
    DRY_RUN=0
    NEW_BACKING=()
    rm -rf -- "${disk}"
}

# A disk carrying bcache alongside another signature must still require the
# explicit --wipe flag before the --force path can clear all signatures.
test_force_wipe_guard() {
    local out rc

    out="$(
        FORCE=1
        DO_WIPE=0
        wipefs() { printf 'ext4\nbcache\n'; }
        guard_force_wipe_signatures /dev/example 2>&1
    )"
    rc="$?"
    assert_equal "force alone cannot erase a bcache superblock" "1" "${rc}"
    if [[ "${out}" == *"pass --wipe explicitly"* ]]; then
        report 1 "the bcache guard explains --wipe" ""
    else
        report 0 "the bcache guard explains --wipe" "got: ${out}"
    fi
}

# The guards are what stand between "stop the device I am done with" and data
# loss, so each one is checked for the refusal and for the --force override.
test_guards() {
    local out rc
    local holders="${WORKDIR}/sysfs/block/bcache0/holders"

    # A holder such as LVM or LUKS on top of the bcache device means it is in
    # use even when nothing is mounted on it directly.
    mkdir -p "${holders}/dm-0"
    out="$( (guard_device_in_use 0 "stop") 2>&1 )"
    rc="$?"
    assert_equal "a used device is refused" "1" "${rc}"
    if [[ "${out}" == *"in use by dm-0"* ]]; then
        report 1 "the refusal names the holder" ""
    else
        report 0 "the refusal names the holder" "got: ${out}"
    fi

    FORCE=1
    out="$( (guard_device_in_use 0 "stop") 2>&1 )"
    rc="$?"
    assert_equal "--force allows a used device" "0" "${rc}"
    if [[ "${out}" == *"warning"* ]]; then
        report 1 "--force still warns" ""
    else
        report 0 "--force still warns" "got: ${out}"
    fi
    FORCE=0
    rm -rf -- "${holders}"

    # A backing device that is not running has no bcache name and therefore
    # no stack above it; the guard must pass instead of tripping over the
    # empty list.
    out="$( (BDEV[1|bcache_dev]=""; guard_device_in_use 1 "stop") 2>&1 )"
    rc="$?"
    assert_equal "a device without a bcache name passes" "0" "${rc}"

    # The unused device must pass without --force.
    out="$( (guard_device_in_use 1 "stop") 2>&1 )"
    rc="$?"
    assert_equal "an unused device passes" "0" "${rc}"

    # Without a terminal, a confirmation must abort rather than assume yes.
    out="$( (confirm "Really?") </dev/null 2>&1 )"
    rc="$?"
    assert_equal "confirm aborts without a terminal" "1" "${rc}"
    if [[ "${out}" == *"--yes"* ]]; then
        report 1 "confirm points at --yes" ""
    else
        report 0 "confirm points at --yes" "got: ${out}"
    fi

    ASSUME_YES=1
    if (confirm "Really?") </dev/null >/dev/null 2>&1; then
        report 1 "--yes confirms non-interactively" ""
    else
        report 0 "--yes confirms non-interactively" "still refused"
    fi
    ASSUME_YES=0
}

# A mount on a partition and a holder of that partition both make the base
# bcache device unsafe to stop. Mock only the mount table lookup; the device
# topology itself is traversed through the captured sysfs tree.
test_stacked_device_guards() {
    local partition="${WORKDIR}/sysfs/block/bcache0/bcache0p1"
    local holder="${WORKDIR}/sysfs/block/dm-7"
    local saved_mount_fn out rc

    mkdir -p "${partition}/holders/dm-7" "${holder}"
    : >"${partition}/partition"
    saved_mount_fn="$(declare -f mount_points_of_names)"
    mount_points_of_names() {
        local name
        for name in "$@"; do
            if [ "${name}" = "bcache0p1" ]; then
                printf '/srv/data'
                return 0
            fi
        done
        printf ''
    }

    out="$( (guard_device_in_use 0 stop) 2>&1 )"
    rc="$?"
    assert_equal "a mounted bcache partition blocks stop" "1" "${rc}"
    if [[ "${out}" == *"mounted on /srv/data"* ]]; then
        report 1 "the partition mount is named" ""
    else
        report 0 "the partition mount is named" "got: ${out}"
    fi

    # The mount may instead be on a device-mapper layer above the partition.
    mount_points_of_names() {
        local name
        for name in "$@"; do
            if [ "${name}" = "dm-7" ]; then
                printf '/srv/crypt'
                return 0
            fi
        done
        printf ''
    }
    out="$( (guard_device_in_use 0 stop) 2>&1 )"
    rc="$?"
    assert_equal "a mounted partition holder blocks stop" "1" "${rc}"
    if [[ "${out}" == *"mounted on /srv/crypt"* ]]; then
        report 1 "the holder mount is named" ""
    else
        report 0 "the holder mount is named" "got: ${out}"
    fi

    eval "${saved_mount_fn}"
    out="$( (guard_device_in_use 0 stop) 2>&1 )"
    rc="$?"
    assert_equal "a partition holder blocks stop" "1" "${rc}"
    if [[ "${out}" == *"in use by dm-7"* ]]; then
        report 1 "the partition holder is named" ""
    else
        report 0 "the partition holder is named" "got: ${out}"
    fi

    rm -rf -- "${partition}" "${holder}"
}

# The guards of "attach -B" decide whether a device gets formatted, so they
# are checked against real block devices rather than against the fixture.
# That needs root and loop device support, so the whole block is skipped when
# either is missing.
test_device_guards() {
    local img="${WORKDIR}/loop.img"
    local loop out rc

    if [ "$(id -u)" -ne 0 ] || ! command -v losetup >/dev/null 2>&1; then
        tmsg "skip device guard tests: not root or no losetup"
        return 0
    fi
    dd if=/dev/zero of="${img}" bs=1M count=16 status=none 2>/dev/null || return 0
    loop="$(losetup -f --show "${img}" 2>/dev/null)" || {
        tmsg "skip device guard tests: no loop device available"
        return 0
    }

    SYSFS_ROOT=/sys
    LIVE_SYSTEM=1
    FORCE=0
    DO_WIPE=0

    # An empty device is the one case that must pass.
    out="$( (guard_fresh_device "${loop}" "backing device") 2>&1 )"
    rc="$?"
    assert_equal "an empty device is accepted" "0" "${rc}"

    # A holder is refused even with --force: make-bcache could not open the
    # disk exclusively, and the --force path would have wiped the label of
    # the live layer before finding out. The holder lookup is replaced here
    # because a real device-mapper layer cannot be built in the suite.
    out="$(
        FORCE=1
        holders_of_stack() { printf 'dm-0'; }
        guard_fresh_device "${loop}" "backing device" 2>&1
    )"
    rc="$?"
    assert_equal "a held device is refused even with --force" "1" "${rc}"
    if [[ "${out}" == *"in use by dm-0"* ]]; then
        report 1 "the refusal names the holding layer" ""
    else
        report 0 "the refusal names the holding layer" "got: ${out}"
    fi

    # The same goes for a disk with an idle bcache device on a partition,
    # which has no holder. The sysfs tree is a copy with such a partition.
    out="$(
        FORCE=1
        LIVE_SYSTEM=0
        SYSFS_ROOT="${WORKDIR}/idle-sysfs"
        mkdir -p "${SYSFS_ROOT}/block/${loop##*/}/${loop##*/}p1/bcache"
        : >"${SYSFS_ROOT}/block/${loop##*/}/${loop##*/}p1/partition"
        guard_fresh_device "${loop}" "backing device" 2>&1
    )"
    rc="$?"
    assert_equal "a disk with an idle bcache partition is refused even with --force" "1" "${rc}"
    if [[ "${out}" == *"${loop##*/}p1, which is registered with bcache"* ]]; then
        report 1 "the refusal names the bcache partition" ""
    else
        report 0 "the refusal names the bcache partition" "got: ${out}"
    fi

    # A device carrying a filesystem must be refused by name.
    if command -v mkfs.ext4 >/dev/null 2>&1; then
        mkfs.ext4 -q "${loop}" >/dev/null 2>&1
        out="$( (guard_fresh_device "${loop}" "backing device") 2>&1 )"
        rc="$?"
        assert_equal "a formatted device is refused" "1" "${rc}"
        if [[ "${out}" == *"ext4 signature"* ]]; then
            report 1 "the refusal names the filesystem" ""
        else
            report 0 "the refusal names the filesystem" "got: ${out}"
        fi

        # lsblk reports nothing without a populated udev database, so this
        # also proves the signature comes from a direct probe.
        FORCE=1
        out="$( (guard_fresh_device "${loop}" "backing device") 2>&1 )"
        rc="$?"
        assert_equal "--force overrides the signature" "0" "${rc}"
        FORCE=0
        wipefs -a "${loop}" >/dev/null 2>&1
    fi

    # A mounted device must be refused whatever else is true of it.
    out="$( (guard_fresh_device "/dev/$(findmnt -no SOURCE / | xargs -r basename)" "backing device") 2>&1 )"
    rc="$?"
    if [ "${rc}" -eq 1 ] && [[ "${out}" == *"mounted on"* ]]; then
        report 1 "a mounted device is refused" ""
    else
        report 0 "a mounted device is refused" "rc=${rc}, got: ${out}"
    fi

    losetup -d "${loop}" >/dev/null 2>&1
    rm -f -- "${img}"
    SYSFS_ROOT="${WORKDIR}/sysfs"
    LIVE_SYSTEM=0
}

# ==========================================================================
# Main
# ==========================================================================

main() {
    local created=0

    if [ ! -x "${BCACHEMGMT}" ]; then
        printf '%s: not executable: %s\n' "${SCRIPT_NAME}" "${BCACHEMGMT}" >&2
        exit 1
    fi

    if [ -z "${WORKDIR}" ]; then
        WORKDIR="$(mktemp -d -t bcachemgmt-tests.XXXXXX)"
        created=1
    else
        mkdir -p "${WORKDIR}"
    fi
    tmsg "working directory: ${WORKDIR}"

    "${TESTS_DIR}/make-fixture.sh" --dir "${WORKDIR}/sysfs" >/dev/null

    # Every invocation reads the fixture, never the real system.
    COMMON=(--sysfs-root "${WORKDIR}/sysfs" --no-color)

    test_reporting
    test_write_refusals
    test_set_cache_mode
    test_set_cache_mode_cache_set
    test_attach
    test_detach
    test_duplicate_devices

    # The white box tests replace this shell's globals, so they run last.
    load_script
    test_size_normalization
    test_byid_rank
    test_byid_map
    test_collection
    test_byid_addressing
    test_target_lists
    test_fresh_target_identity
    test_registered_overlap
    test_cache_set_dirty
    test_set_cache_mode_write
    test_attach_detach_write
    test_attach_verification
    test_fresh_format_plan
    test_force_wipe_guard
    test_guards
    test_stacked_device_guards
    test_device_guards

    printf '\n%d test(s) run, %d failed\n' "${TESTS_RUN}" "${TESTS_FAILED}"

    if [ "${created}" -eq 1 ] && [ "${KEEP}" != "1" ]; then
        rm -rf -- "${WORKDIR}"
    elif [ "${KEEP}" = "1" ]; then
        printf 'working directory kept: %s\n' "${WORKDIR}"
    fi

    [ "${TESTS_FAILED}" -eq 0 ]
}

main
