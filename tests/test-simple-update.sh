#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
FILE="$ROOT/ops/bin/rpi5-update"

bash -n "$FILE"
grep -Fq 'apt-get upgrade -y --with-new-pkgs --no-remove' "$FILE"
grep -Fq 'docker compose pull --ignore-buildable' "$FILE"
# Image version reporting must avoid turning opaque SHA fragments into fake versions.
grep -Fq 'org.opencontainers.image.version' "$FILE"
grep -Fq '"docker", "image", "inspect"' "$FILE"
formatter="$(sed -n '/^format_image_version_change() {/,/^}/p' "$FILE")"
[[ -n "$formatter" ]]
eval "$formatter"
[[ "$(format_image_version_change 3.6.1 3.7.0)" == '3.6.1 → 3.7.0' ]]
[[ "$(format_image_version_change 3.7.0 3.7.0)" == '3.7.0 (image mainīts, versija nemainījās)' ]]
[[ "$(format_image_version_change '-' 3.7.0)" == 'iepriekšējā versija nav norādīta → 3.7.0' ]]
[[ "$(format_image_version_change '-' '-')" == 'image mainīts; ražotājs nav norādījis precīzu versiju' ]]

grep -Fq 'docker compose up -d --no-build --wait --wait-timeout 180' "$FILE"
grep -Fq 'docker image prune -f --filter "until=${retention_hours}h"' "$FILE"
grep -Fq 'docker buildx prune -f --filter "until=${retention_hours}h" --max-used-space "$BUILD_CACHE_MAX"' "$FILE"
grep -Fq 'REBOOT_POLICY="${REBOOT_POLICY:-if-needed}"' "$FILE"
grep -Fq 'if [[ -e /run/reboot-required ]]' "$FILE"

! grep -Fq 'docker system df' "$FILE"
! grep -Fq 'docker system prune' "$FILE"
! grep -Fq 'docker image prune -a' "$FILE"
! grep -Fq 'docker image prune --all' "$FILE"
! grep -Eq 'apt-get[^\n]*(autoremove|dist-upgrade|full-upgrade)' "$FILE"
# The old evidence-retention framework remains retired; the simple
# cleanup setting CLEANUP_RETENTION_DAYS is intentional.
! grep -Fq 'RETENTION_EVIDENCE_FILE' "$FILE"
! grep -Fq 'CV_COMPOSE' "$FILE"
! grep -Fqi 'hermes' "$FILE"
! grep -Fq 'rclone selfupdate' "$FILE"

# Simulate recovery after Docker and its local DNS restart. No live Docker/APT calls.
grep -Fq "phase='docker-ready'" "$FILE"
grep -Fq 'timeout 5 getent ahostsv4 auth.docker.io' "$FILE"
grep -Fq 'wait_for_post_apt_docker_dns' "$FILE"
[[ "$(grep -Fc 'docker compose pull --ignore-buildable' "$FILE")" -eq 1 ]]

readiness_fn="$(sed -n '/^wait_for_post_apt_docker_dns() {/,/^}/p' "$FILE")"
[[ -n "$readiness_fn" && "$readiness_fn" == *'12 checks'* ]]
eval "$readiness_fn"

(
    log() { :; }
    fail() { return 75; }
    docker_checks=0
    dns_checks=0
    sleeps=0
    timeout() {
        [[ "$1" == 5 ]] || return 99
        case "$2" in
            docker)
                [[ "$3" == info ]] || return 99
                docker_checks=$((docker_checks + 1))
                (( docker_checks > 1 ))
                ;;
            getent)
                [[ "$3" == ahostsv4 && "$4" == auth.docker.io ]] || return 99
                dns_checks=$((dns_checks + 1))
                (( dns_checks > 2 ))
                ;;
            *) return 99 ;;
        esac
    }
    sleep() { [[ "$1" == 5 ]] || return 99; sleeps=$((sleeps + 1)); }
    wait_for_post_apt_docker_dns
    [[ "$docker_checks" -eq 5 && "$dns_checks" -eq 4 && "$sleeps" -eq 4 ]]
)

# A persistent DNS failure must stop before the image pull; no pull retry.
(
    log() { :; }
    fail() { return 75; }
    dns_checks=0
    sleeps=0
    timeout() {
        [[ "$1" == 5 ]] || return 99
        case "$2" in
            docker) return 0 ;;
            getent) dns_checks=$((dns_checks + 1)); return 1 ;;
            *) return 99 ;;
        esac
    }
    sleep() { [[ "$1" == 5 ]] || return 99; sleeps=$((sleeps + 1)); }
    if wait_for_post_apt_docker_dns; then
        echo 'DNS gate unexpectedly passed' >&2
        exit 1
    else
        [[ "$?" -eq 75 ]]
    fi
    [[ "$dns_checks" -eq 12 && "$sleeps" -eq 11 ]]
)

# Synthetic ENOSPC-like phase failure. Reuse the real updater ERR handler
# in a separate bash process; never run APT, Docker, systemd or fill /tmp.
error_handler="$(sed -n '/^on_error() {/,/^}/p' "$FILE")"
[[ -n "$error_handler" ]]
set +e
failure_output="$(bash -c '
    set -Eeuo pipefail
    eval "$1"
    trap on_error ERR
    phase="cleanup"
    log() { printf "%s\\n" "$*"; }
    printf "%s\\n" "No space left on device" >&2
    false
    printf "%s\\n" "UNREACHABLE_MONITOR_OR_REBOOT"
' bash "$error_handler" 2>&1)"
failure_rc=$?
set -e
[[ "$failure_rc" -eq 1 ]]
[[ "$failure_output" == *'FAIL phase=cleanup rc=1'* ]]
[[ "$failure_output" != *'UNREACHABLE_MONITOR_OR_REBOOT'* ]]


# Restore screenshot-style notices without broad CV/Hermes/public monitoring.
grep -Fq 'compose_images_snapshot' "$FILE"
grep -Fq 'write_weekly_report' "$FILE"
grep -Fq 'journalctl "_SYSTEMD_INVOCATION_ID=$run_id"' "$FILE"
grep -Fq 'rpi5-maintenance-notify@start-rpi5-update.service.service' "$FILE"
! grep -Eq '^OnSuccess=' "$ROOT/ops/systemd/rpi5-update.service"
# Exercise the real synchronous call with a mock, both success and failure.
report_fn="$(sed -n '/^send_weekly_report() {/,/^}/p' "$FILE")"
[[ -n "$report_fn" ]]
eval "$report_fn"
(
    INVOCATION_ID=0123456789abcdef0123456789abcdef
    calls=0
    outcome=0
    log() { last_log="$*"; }
    systemctl() {
        [[ "$#" -eq 2 && "$1" == start && "$2" == "rpi5-maintenance-notify@weekly-report-${INVOCATION_ID}.service" ]] || return 99
        calls=$((calls + 1))
        return "$outcome"
    }
    send_weekly_report
    [[ "$calls" -eq 1 && "$last_log" == 'Weekly Telegram notification completed' ]]
    outcome=1
    send_weekly_report
    [[ "$calls" -eq 2 && "$last_log" == 'WARN: weekly Telegram notification failed; no retry' ]]
)
# Ensure monitor, report, blocking notification and reboot remain ordered.
monitor_line="$(grep -n '^"\$MONITOR_BIN"
grep -Fq 'MONITOR_INVOCATION_ID' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq '/run/rpi5-maintenance-reports/' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq 'stat -c' "$ROOT/ops/bin/rpi5-maintenance-notify"
! grep -Fqi 'hermes' "$FILE"
! grep -Fq 'CV_COMPOSE' "$FILE"
! grep -Fq 'docker system prune' "$FILE"

printf '%s\n' 'simple update contract PASS'
 "$FILE" | cut -d: -f1)"
report_line="$(grep -n '^write_weekly_report
grep -Fq 'MONITOR_INVOCATION_ID' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq '/run/rpi5-maintenance-reports/' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq 'stat -c' "$ROOT/ops/bin/rpi5-maintenance-notify"
! grep -Fqi 'hermes' "$FILE"
! grep -Fq 'CV_COMPOSE' "$FILE"
! grep -Fq 'docker system prune' "$FILE"

printf '%s\n' 'simple update contract PASS'
 "$FILE" | cut -d: -f1)"
notify_line="$(grep -n '^send_weekly_report
grep -Fq 'MONITOR_INVOCATION_ID' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq '/run/rpi5-maintenance-reports/' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq 'stat -c' "$ROOT/ops/bin/rpi5-maintenance-notify"
! grep -Fqi 'hermes' "$FILE"
! grep -Fq 'CV_COMPOSE' "$FILE"
! grep -Fq 'docker system prune' "$FILE"

printf '%s\n' 'simple update contract PASS'
 "$FILE" | cut -d: -f1)"
reboot_line="$(grep -n '^[[:space:]]*systemctl reboot
grep -Fq 'MONITOR_INVOCATION_ID' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq '/run/rpi5-maintenance-reports/' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq 'stat -c' "$ROOT/ops/bin/rpi5-maintenance-notify"
! grep -Fqi 'hermes' "$FILE"
! grep -Fq 'CV_COMPOSE' "$FILE"
! grep -Fq 'docker system prune' "$FILE"

printf '%s\n' 'simple update contract PASS'
 "$FILE" | cut -d: -f1)"
(( monitor_line < report_line && report_line < notify_line && notify_line < reboot_line ))
# Test exact report selection with a temporary synthetic report and no network.
(
    fixture="$(mktemp -d)"
    trap 'rm -rf -- "$fixture"' EXIT
    id=0123456789abcdef0123456789abcdef
    printf '%s\n' 'SYNTHETIC EXACT REPORT' >"$fixture/$id.txt"
    chmod 0644 "$fixture/$id.txt"
    # Source the notifier in child shells, mock only the root ownership
    # check and Telegram helper; no privileged or network operations.
    notifier="$(sed "s|/run/rpi5-maintenance-reports/|$fixture/|g" "$ROOT/ops/bin/rpi5-maintenance-notify")"
    run_notifier() (
        stat() { printf '%s\n' '0:644'; }
        python3() { cat; }
        MONITOR_UNIT=wrong.service MONITOR_SERVICE_RESULT=failure MONITOR_INVOCATION_ID=wrong
        eval 'set -- "$1"; '"$notifier"
    )
    output="$(run_notifier "weekly-report-$id")"
    [[ "$output" == 'SYNTHETIC EXACT REPORT'* ]]
    if run_notifier weekly-report-invalid >/dev/null 2>&1; then exit 1; fi
    if run_notifier weekly-report-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa >/dev/null 2>&1; then exit 1; fi
    ln -s "$fixture/$id.txt" "$fixture/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.txt"
    if run_notifier weekly-report-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb >/dev/null 2>&1; then exit 1; fi
)
grep -Fq 'MONITOR_INVOCATION_ID' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq '/run/rpi5-maintenance-reports/' "$ROOT/ops/bin/rpi5-maintenance-notify"
grep -Fq 'stat -c' "$ROOT/ops/bin/rpi5-maintenance-notify"
! grep -Fqi 'hermes' "$FILE"
! grep -Fq 'CV_COMPOSE' "$FILE"
! grep -Fq 'docker system prune' "$FILE"

printf '%s\n' 'simple update contract PASS'
