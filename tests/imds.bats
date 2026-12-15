#!/usr/bin/env bats
# shellcheck disable=SC2154  # Globals are provided by test_helper/lib.sh.

load test_helper

# A fake systemd-imds. Called with --stream it answers like the real one, a header
# "STATUS LENGTH WHAT[ ERROR]" and LENGTH bytes per request line; called with a key it
# prints the value or fails. Every call and request is recorded in $FAKE_IMDS_LOG.
#   /meta-data/local-ipv4s  -> two lines
#   /meta-data/gone         -> not found
#   /meta-data/timeout      -> io.systemd.InstanceMetadata.Timeout
#   anything else           -> "value-of:<key>"
make_fake_imds() {
    fake_imds="$EC2_NET_UTILS_SYSTEMD_IMDS_OVERRIDE"
    FAKE_IMDS_LOG="${BATS_TEST_TMPDIR}/fake-imds.log"
    export FAKE_IMDS_LOG
    cat >| "$fake_imds" <<'EOF_FAKE'
#!/usr/bin/env bash
answer() {
    case $1 in
        /meta-data/local-ipv4s) printf '10.0.0.5\n10.0.0.6' ;;
        /meta-data/gone) return 3 ;;
        /meta-data/timeout) return 4 ;;
        *) printf 'value-of:%s' "$1" ;;
    esac
}
if [ "$1" = --stream ]; then
    echo "stream" >> "$FAKE_IMDS_LOG"
    while IFS= read -r line; do
        echo "request $line" >> "$FAKE_IMDS_LOG"
        key=${line##* }
        value=$(answer "$key") && rc=0 || rc=$?
        case $rc in
            0) printf 'ok %d %s\n%s' "${#value}" "$key" "$value" ;;
            3) printf 'not-found 0 %s\n' "$key" ;;
            *) printf 'error 0 %s io.systemd.InstanceMetadata.Timeout\n' "$key" ;;
        esac
    done
    exit 0
fi
echo "cli $*" >> "$FAKE_IMDS_LOG"
key=${!#}
value=$(answer "$key") || { echo "Key not available." >&2; exit 1; }
printf '%s\n' "$value"
EOF_FAKE
    chmod +x "$fake_imds"
}

# lib.sh reads the systemd-imds path when it is sourced, which test_helper's setup() does
# before every test, so point it at the fake one for the whole file.
setup_file() {
    export EC2_NET_UTILS_SYSTEMD_IMDS_OVERRIDE="${BATS_FILE_TMPDIR}/systemd-imds"
}

use_fake_imds() {
    make_fake_imds
}

# get_meta sends the lookup to the stream, with the freshness the caller asked for,
# and returns the value, including values that span several lines.
@test "get_meta looks up keys over the systemd-imds stream" {
    use_fake_imds
    imds_stream_start

    meta=$(get_meta "local-ipv4s" 1 30s)
    [ "$meta" = $'10.0.0.5\n10.0.0.6' ]
    meta=$(get_meta "mac" 1)
    [ "$meta" = "value-of:/meta-data/mac" ]

    [ "$(grep -c '^stream$' "$FAKE_IMDS_LOG")" -eq 1 ]
    grep -Fx -- "request --refresh=30s /meta-data/local-ipv4s" "$FAKE_IMDS_LOG"
    grep -Fx -- "request --refresh=${DEFAULT_REFRESH} /meta-data/mac" "$FAKE_IMDS_LOG"
    run grep '^cli ' "$FAKE_IMDS_LOG"
    [ "$status" -eq 1 ]
}

# A missing key is an expected answer for optional keys: get_meta fails without
# retrying past the caller's attempt count, and logs it at debug level only.
@test "get_meta reports a missing key at debug level" {
    local logger_log="${BATS_TEST_TMPDIR}/logger.log"
    use_fake_imds
    logger() {
        printf '%s\n' "$*" >> "$logger_log"
    }
    imds_stream_start

    run get_meta "gone" 1

    [ "$status" -eq 1 ]
    [ -z "$output" ]
    grep -F -- "user.debug" "$logger_log" | grep -F "[get_meta] gone: not found"
    # Only the stream's own stderr pipe is set up at err priority; no lookup is logged there.
    run grep -F -- "[get_meta]" <(grep -F -- "user.err" "$logger_log")
    [ "$status" -eq 1 ]
}

# Any other error is logged at err priority with the error systemd-imdsd answered,
# on every attempt, followed by the summary after the last one.
@test "get_meta logs systemd-imds errors at err priority when retrying" {
    local error_log="${BATS_TEST_TMPDIR}/error.log"
    use_fake_imds
    error() {
        printf '%s\n' "$*" >> "$error_log"
    }
    imds_stream_start

    run get_meta "timeout" 2

    [ "$status" -eq 1 ]
    [ "$(grep -c -Fx "[get_meta] timeout: io.systemd.InstanceMetadata.Timeout" "$error_log")" -eq 2 ]
    grep -Fx "[get_meta] timeout failed after 2 tries" "$error_log"
}

# Without a stream (for example in set-hostname-imds, or in a subshell that cannot use
# the coprocess), get_meta runs systemd-imds for the lookup.
@test "get_meta runs systemd-imds for a lookup when no stream is running" {
    use_fake_imds
    unset IMDS_STREAM_PID

    run get_meta "local-hostname" 1 5m

    [ "$status" -eq 0 ]
    [ "$output" = "value-of:/meta-data/local-hostname" ]
    grep -Fx -- "cli --refresh 5m /meta-data/local-hostname" "$FAKE_IMDS_LOG"
    run grep '^stream$' "$FAKE_IMDS_LOG"
    [ "$status" -eq 1 ]
}

# A reply the stream cannot frame stops it, so that no later lookup reads a reply meant
# for another one; the lookup then runs systemd-imds instead.
@test "get_meta stops a broken stream and falls back to systemd-imds" {
    local error_log="${BATS_TEST_TMPDIR}/error.log"
    use_fake_imds
    error() {
        printf '%s\n' "$*" >> "$error_log"
    }
    sed -i 's/^            0) printf .ok %d %s\\n%s. "\${#value}" "\$key" "\$value" ;;$/            0) printf "garbled\\n" ;;/' "$fake_imds"
    imds_stream_start

    meta=$(get_meta "mac" 1)

    [ "$meta" = "value-of:/meta-data/mac" ]
    grep -F "no usable reply from systemd-imds --stream, stopping it" "$error_log"
    grep -Fx -- "cli --refresh ${DEFAULT_REFRESH} /meta-data/mac" "$FAKE_IMDS_LOG"
}

@test "get_iface_imds builds the interface metadata path" {
    local request_log="${BATS_TEST_TMPDIR}/request.log"
    get_meta() {
        printf '%s|%s\n' "$1" "$2" > "$request_log"
        printf '10.0.0.0/24\n'
    }

    run get_iface_imds \
        "00:11:22:33:44:55" "subnet-ipv4-cidr-block" 3

    [ "$status" -eq 0 ]
    [ "$output" = "10.0.0.0/24" ]
    [ "$(cat "$request_log")" = \
        "network/interfaces/macs/00:11:22:33:44:55/subnet-ipv4-cidr-block|3" ]
}

@test "info logs with info priority" {
    local logger_log="${BATS_TEST_TMPDIR}/logger.log"
    logger() {
        printf '%s\n' "$@" > "$logger_log"
    }

    run info "interface configured"

    [ "$status" -eq 0 ]
    grep -Fx -- "--priority" "$logger_log"
    grep -Fx -- "user.info" "$logger_log"
    grep -Fx -- "--tag" "$logger_log"
    grep -Fx -- "ec2net" "$logger_log"
    grep -Fx -- "interface configured" "$logger_log"
}

@test "get_and_validate_imds rejects an empty metadata response" {
    local error_log="${BATS_TEST_TMPDIR}/error.log"
    get_iface_imds() {
        return 0
    }
    error() {
        printf '%s\n' "$*" >> "$error_log"
    }

    run get_and_validate_imds "00:11:22:33:44:55" "local-ipv4s"

    [ "$status" -eq 1 ]
    [ -z "$output" ]
    grep -F "local-ipv4s returned empty" "$error_log"
}
