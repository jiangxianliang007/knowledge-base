#!/usr/bin/env bash
# Fiber v0.11 RC migration helper. Run as the node user, using bash.
set -euo pipefail
umask 077
MODE="${1:-help}"; shift || true
RPC_URL="${RPC_URL:-http://127.0.0.1:8227}"
FNN="${FNN:-../fnn}"
STORE="${STORE:-$PWD/fiber/store}"
IDS="${IDS:-v1-channels.txt}"
APPROVED="${APPROVED:-v1-approved.txt}"
LOG="${LOG:-logs/node.log}"
die() { printf "%s\n" "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "Missing command: $1"; }
ids() { [[ -f "$1" ]] || die "Missing ID file: $1"; awk 'NF && ($0 !~ /^0x[0-9a-fA-F]+$/ || length($0)!=66) {bad=1} END{exit bad}' "$1" || die "Invalid channel ID in $1"; }
offline() {
  [[ -x "$FNN" && -f "$STORE/CURRENT" ]] || die "Check FNN and RocksDB path";
  [[ -n "${SERVICE:-}" ]] || die "Set SERVICE to the exact stopped systemd unit";
  local state; state=$(systemctl show "$SERVICE" -p ActiveState --value);
  [[ "$state" == inactive || "$state" == failed ]] || die "Stop $SERVICE first (state: $state)";
  [[ "$(systemctl show "$SERVICE" -p LoadState --value)" == loaded ]] || die "Unknown service";
  printf "Binary: %s\nStore: %s\nService: %s\n" "$(realpath "$FNN")" "$(realpath "$STORE")" "$SERVICE" >&2;
  # The operator must verify the service really uses this store; RocksDB also enforces its lock.
}
case "$MODE" in
  rpc)
    need curl; need jq; need sort
    [[ $# -eq 0 ]] || die "Use RPC_URL and FIBER_RPC_TOKEN environment variables";
    # Token is optional. Send header via stdin, not the process argument list.
    rpc() {
      local params="$1" token="${FIBER_RPC_TOKEN:-}";
      [[ "$token" != *$'\n'* && "$token" != *$'\r'* ]] || die "Invalid token";
      if [[ -n "$token" ]]; then
        printf "Authorization: Bearer %s\n" "$token" | curl -fsS --connect-timeout 10 --max-time 300 -H @- -H "Content-Type: application/json" "$RPC_URL" -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"list_channels\",\"params\":[$params]}"
      else
        curl -fsS --connect-timeout 10 --max-time 300 -H "Content-Type: application/json" "$RPC_URL" -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"list_channels\",\"params\":[$params]}"
      fi
    }
    valid() { jq -e '.error == null and (.result.channels | type == "array") and all(.result.channels[]; (.channel_id | type == "string" and test("^0x[0-9a-fA-F]{64}$")))' >/dev/null; }
    a=$(rpc '{"include_closed":true}'); valid <<< "$a" || die "list_channels failed or malformed response";
    b='{"result":{"channels":[]}}';
    if p=$(rpc '{"only_pending":true}') && valid <<< "$p"; then b="$p"; else echo "WARNING: only_pending unavailable; opening records may be missed" >&2; fi
    tmp=$(mktemp "${IDS}.XXXXXX"); trap 'rm -f -- "$tmp"' EXIT
    # Include ALL states, including Closed(COOPERATIVE), to avoid missing internal pending work.
    printf "%s\n%s\n" "$a" "$b" | jq -rs '[.[].result.channels[]] | unique_by(.channel_id) | .[] | [.channel_id, (.state|tostring)] | @tsv' | tee /dev/stderr | cut -f1 | sort -u > "$tmp"
    mv -- "$tmp" "$IDS"; echo "RPC candidate IDs: $(wc -l < "$IDS"); saved: $IDS";
    echo "Candidates include V2 and safely closed V1; never use this list directly for deletion."
    ;;
  inspect)
    offline; ids "$IDS";
    [[ "$IDS" != "$APPROVED" ]] || die "Input and output must differ";
    tmp=$(mktemp "${APPROVED}.XXXXXX"); trap 'rm -f -- "$tmp"' EXIT
    n=0; ok=0; skipped=0; failed=0;
    while IFS= read -r id || [[ -n "$id" ]]; do
      [[ -n "$id" ]] || continue; n=$((n+1));
      if out=$("$FNN" drop-v1-channel --store-path "$STORE" --channel-id "$id" --dry-run 2>&1); then
        echo "$id" >> "$tmp"; ok=$((ok+1)); printf "[%s] eligible: %s\n%s\n" "$n" "$id" "$out";
      elif [[ "$out" == *"already safely closed"* || "$out" == *"not a V1 record"* || "$out" == *"is not V1"* ]]; then
        skipped=$((skipped+1)); printf "[%s] skipped: %s\n%s\n" "$n" "$id" "$out";
      else failed=$((failed+1)); printf "[%s] unresolved: %s\n%s\n" "$n" "$id" "$out" >&2;
      fi
    done < <(sort -u "$IDS")
    mv -- "$tmp" "$APPROVED"; echo "Total=$n Eligible=$ok Skipped=$skipped Unresolved=$failed; saved: $APPROVED";
    echo "Eligible is NOT proof of settlement. Review and remove unsafe IDs before apply.";
    [[ "$failed" -eq 0 ]] || exit 2;
    ;;
  extract)
    [[ -r "$LOG" ]] || die "Cannot read log: $LOG";
    tmp=$(mktemp "${IDS}.XXXXXX"); trap 'rm -f -- "$tmp"' EXIT
    awk '/Error: Exit because Migration 20261113000001 failed:/ {buf=""; active=1; found=1; header=$0; omitted=0; next} active && /^Hash256\(/ {buf=buf $0 "\n"; next} active && /additional records omitted/ {omitted=1} {active=0} END {if(!found) exit 2; print header > "/dev/stderr"; if(omitted) print "WARNING: log truncated" > "/dev/stderr"; printf "%s",buf}' "$LOG" | grep -oE '^Hash256\(0x[0-9a-fA-F]{64}\)' | sed 's/Hash256(//;s/)//' | sort -u > "$tmp" || die "No IDs in latest matching failure";
    mv -- "$tmp" "$IDS"; cat "$IDS"; echo "Latest failure IDs: $(wc -l < "$IDS")";
    ;;
  apply)
    offline; ids "$APPROVED";
    [[ "${NETWORK:-}" == testnet || "${NETWORK:-}" == devnet ]] || die "Only testnet/devnet supported";
    [[ -n "${BACKUP:-}" && -d "$BACKUP" ]] || die "Set BACKUP to a verified offline backup directory";
    [[ "$(realpath "$BACKUP")" != "$(realpath "$STORE")" ]] || die "Backup must not be live store";
    printf "Permanently abandon selected protection; verify on-chain settlement and backup first.\n";
    read -r -p "Type ABANDON to proceed: " answer; [[ "$answer" == ABANDON ]] || die "Cancelled";
    ok=0; fail=0;
    while IFS= read -r id || [[ -n "$id" ]]; do
      [[ -n "$id" ]] || continue;
      # Default path retains preview checks; explicit FORCE_ORPHAN=1 bypasses evidence checks on 54669b4.
      if [[ "${FORCE_ORPHAN:-0}" == 1 ]]; then
        if "$FNN" drop-v1-channel --store-path "$STORE" --channel-id "$id" --yes; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAILED $id" >&2; fi
      else
        if printf "yes\n" | "$FNN" drop-v1-channel --store-path "$STORE" --channel-id "$id"; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAILED $id" >&2; fi
      fi
    done < <(sort -u "$APPROVED")
    echo "Success=$ok Failed=$fail"; [[ "$fail" -eq 0 ]];
    ;;
  status)
    [[ -r "$LOG" ]] || die "Cannot read log: $LOG";
    awk '/Starting node with git version/ {buf=""} /Starting node with git version|Scanning database records|Database migration required|Continue\?|Migrating v|Migration complete|Store sync writes|Starting fiber|Error: Exit|ERROR|panic/ {buf=buf $0 "\n"} END {printf "%s",buf}' "$LOG";
    ;;
  *) echo "Usage: bash fiber-v1-upgrade.sh {rpc|inspect|extract|apply|status}";;
esac
