#!/usr/bin/env bash

_record_call() {
    printf '%s\n' "$*" >> "$CALL_LOG"
}

imds_stream_start() {
    _record_call "imds_stream_start"
}

register_networkd_reloader() {
    _record_call "register_networkd_reloader"
}

debug() {
    _record_call "debug $*"
}

error() {
    _record_call "error $*"
}

setup_interface() {
    _record_call "setup_interface $*"
    printf '%s\n' "${MOCK_SETUP_INTERFACE_CHANGES:-1}"
}

sleep() {
    :
}
