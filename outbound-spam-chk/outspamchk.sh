#!/usr/bin/env bash
# exim-spam-scan.sh - read-only outbound spam check for Exim servers
#
# Default output is short: one line per check, green OK or red with the
# offending senders only. Use -v to see the full top-N tables.
# Nothing is modified, deleted, frozen or released.
#
# Usage: exim-spam-scan.sh [-H hours] [-t limit] [-q limit] [-i limit] [-l logfile] [-n top] [-v] [-Q] [-C]
#   -H  hours to look back in the log                 (default 24)
#   -t  messages per sender before it is flagged       (default 200)
#   -q  queue size before it is flagged                (default 500)
#   -i  distinct login IPs per mailbox before flagged  (default 5)
#   -l  path to Exim main log                          (default: auto-detect)
#   -n  rows per table in verbose mode                 (default 10)
#   -v  verbose: show full top-N tables, not only flagged rows
#   -Q  skip mail queue checks (log only)
#   -C  no colours
#
# Run as root (queue listing and exim -Mvh need it).

set -u
export LC_ALL=C

HOURS=24; THRESHOLD=200; QLIMIT=500; IPLIMIT=5; LOG=""; TOP=10
VERBOSE=0; SKIP_QUEUE=0; COLOR=1

while getopts ":H:t:q:i:l:n:vQCh" opt; do
  case "$opt" in
    H) HOURS=$OPTARG ;;   t) THRESHOLD=$OPTARG ;; q) QLIMIT=$OPTARG ;;
    i) IPLIMIT=$OPTARG ;; l) LOG=$OPTARG ;;       n) TOP=$OPTARG ;;
    v) VERBOSE=1 ;;       Q) SKIP_QUEUE=1 ;;      C) COLOR=0 ;;
    h) sed -n '2,21p' "$0"; exit 0 ;;
    *) echo "Unknown option -$OPTARG (use -h)" >&2; exit 1 ;;
  esac
done
for v in HOURS THRESHOLD QLIMIT IPLIMIT TOP; do
  case "${!v}" in ''|*[!0-9]*) echo "$v must be a positive integer" >&2; exit 1 ;; esac
done

# ---------- colours (off when piped to a file or with -C) ----------
if [ "$COLOR" -eq 1 ] && [ -t 1 ]; then
  RED=$'\e[1;31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; CYN=$'\e[1;36m'; DIM=$'\e[2m'; RST=$'\e[0m'
else
  RED=""; GRN=""; YEL=""; CYN=""; DIM=""; RST=""
fi

ISSUE_FILE=$(mktemp) || exit 1
WIN=""
trap 'rm -f "$ISSUE_FILE" ${WIN:+"$WIN"}' EXIT
section() { printf '\n%s%s%s\n' "$CYN" "$1" "$RST"; }
ok()      { printf '  %sOK%s   %s\n' "$GRN" "$RST" "$1"; }
bad()     { printf '  %sHIGH%s %s\n' "$RED" "$RST" "$1"; echo x >> "$ISSUE_FILE"; }
skip()    { printf '  %sSKIP%s %s\n' "$YEL" "$RST" "$1"; }

# Count values from stdin and print flagged rows (or top-N in verbose mode).
# $1 = label for the OK line, $2 = limit
report() {
  local label=$1 limit=$2 data flagged
  data=$(grep -v '^$' | sort | uniq -c | sort -rn)
  if [ -z "$data" ]; then ok "$label: no activity"; return; fi
  flagged=$(printf '%s\n' "$data" | awk -v t="$limit" '$1>=t')
  if [ -n "$flagged" ]; then
    bad "$label: $(printf '%s\n' "$flagged" | wc -l) over $limit"
  else
    ok "$label: top is $(printf '%s\n' "$data" | head -1 | awk '{c=$1;$1="";printf "%s (%d)", substr($0,2), c}')"
  fi
  printf '%s\n' "$data" | { if [ "$VERBOSE" -eq 1 ]; then head -n "$TOP"; else awk -v t="$limit" '$1>=t' | head -n "$TOP"; fi; } |
    awk -v t="$limit" -v R="$RED" -v D="$DIM" -v Z="$RST" '{
      c=$1; $1=""; s=substr($0,2); col=(c>=t)?R:D
      printf "         %s%7d  %s%s\n", col, c, s, Z }'
}

# ---------- locate exim and its log ----------
EXIM=$(command -v exim 2>/dev/null || command -v exim4 2>/dev/null || true)
[ -z "$EXIM" ] && [ -x /usr/sbin/exim ] && EXIM=/usr/sbin/exim
if [ -z "$LOG" ]; then
  for c in /var/log/exim/mainlog /var/log/exim_mainlog /var/log/exim4/mainlog; do
    [ -r "$c" ] && { LOG=$c; break; }
  done
fi
if [ -z "$LOG" ] && [ -n "$EXIM" ]; then
  p=$("$EXIM" -bP log_file_path 2>/dev/null | sed 's/^[^=]*= *//; s/:.*//; s/%s/main/')
  [ -n "$p" ] && [ -r "$p" ] && LOG=$p
fi
CUTOFF=$(date -d "-${HOURS} hours" '+%F %T' 2>/dev/null) || { echo "needs GNU date" >&2; exit 1; }

printf '%sExim outbound spam scan%s  %s  last %sh  limit %s/sender\n' "$CYN" "$RST" "$(hostname)" "$HOURS" "$THRESHOLD"
printf '%slog: %s%s\n' "$DIM" "${LOG:-NOT FOUND}" "$RST"
[ "$(id -u)" -ne 0 ] && printf '%sWARNING: not root, queue checks may fail%s\n' "$YEL" "$RST"

# ---------- queue ----------
QUEUE_SENDERS=""
section "1. Mail queue"
if [ "$SKIP_QUEUE" -eq 1 ]; then skip "disabled with -Q"
elif [ -z "$EXIM" ]; then skip "exim binary not found"
else
  QLIST=$("$EXIM" -bp 2>/dev/null)
  QCOUNT=$("$EXIM" -bpc 2>/dev/null); QCOUNT=${QCOUNT:-0}
  FROZEN=$(printf '%s\n' "$QLIST" | grep -c '\*\*\* frozen \*\*\*')
  if [ "$QCOUNT" -ge "$QLIMIT" ]; then bad "queue size: $QCOUNT (frozen: $FROZEN)"
  else ok "queue size: $QCOUNT (frozen: $FROZEN)"; fi
  QUEUE_SENDERS=$(printf '%s\n' "$QLIST" | awk '
      /^ *[0-9]+[smhdw] +[0-9.]+[KMG]? +[^ ]+ +</ {
        s=$4; gsub(/[<>]/,"",s); if (s=="") s="<>(bounce)"; print s "\t" $3 }')
  printf '%s\n' "$QUEUE_SENDERS" | cut -f1 | report "queued per sender" "$THRESHOLD"
fi

# ---------- log ----------
if [ -z "$LOG" ] || [ ! -r "$LOG" ]; then
  section "2. Log checks"; skip "main log not found, pass it with -l"
else
  WIN=$(mktemp) || exit 1
  awk -v c="$CUTOFF" 'substr($0,1,19) >= c' "$LOG" | grep ' <= ' > "$WIN"
  printf '%s%s messages sent/received in window%s\n' "$DIM" "$(wc -l < "$WIN")" "$RST"

  section "2. Mailbox logins (SMTP auth, A=)"
  grep -o ' A=[^ ]*' "$WIN" | sed 's/^ A=[^:]*://' | report "messages per mailbox" "$THRESHOLD"
  grep ' A=' "$WIN" | awk '{ u=""; ip=""
        for(i=1;i<=NF;i++){
          if($i~/^A=/){u=$i; sub(/^A=[^:]*:/,"",u)}
          if(ip=="" && $i~/^\[[0-9a-fA-F.:]+\](:[0-9]+)?$/){ip=$i; gsub(/^\[|\].*/,"",ip)} }
        if(u!="" && ip!="" && !((u,ip) in s)){ s[u,ip]=1; print u } }' |
    report "login IPs per mailbox" "$IPLIMIT"

  section "3. PHP / sendmail (local users, U=)"
  grep -o ' U=[^ ]*' "$WIN" | sed 's/^ U=//' | grep -vxE 'mailnull|exim|Debian-exim' |
    report "messages per system user" "$THRESHOLD"
  if grep -q ' T="' "$WIN"; then
    grep -o ' T="[^"]*"' "$WIN" | sed 's/^ T="//; s/"$//' | cut -c1-70 |
      report "same subject repeated" "$THRESHOLD"
  else
    skip "subjects not logged (log_selector +subject)"
  fi

  section "4. Bounces"
  B=$(grep -c ' <= <> ' "$WIN")
  if [ "$B" -ge "$THRESHOLD" ]; then bad "bounces generated: $B (often follows spam runs)"
  else ok "bounces generated: $B"; fi
fi

# ---------- evidence: headers of flagged queue senders ----------
if [ -n "$QUEUE_SENDERS" ] && [ -n "$EXIM" ]; then
  FLAGGED_Q=$(printf '%s\n' "$QUEUE_SENDERS" | cut -f1 | sort | uniq -c | sort -rn |
              awk -v t="$THRESHOLD" '$1>=t && $2!="<>(bounce)"{print $2}' | head -n 3)
  if [ -n "$FLAGGED_Q" ]; then
    section "5. Sample headers from flagged queue senders"
    for s in $FLAGGED_Q; do
      id=$(printf '%s\n' "$QUEUE_SENDERS" | awk -F'\t' -v s="$s" '$1==s{print $2; exit}')
      printf '  %s%s%s  [%s]\n' "$RED" "$s" "$RST" "$id"
      "$EXIM" -Mvh "$id" 2>/dev/null |
        grep -iE '^[0-9]+[A-Z* ] +(Subject|From|X-PHP-Originating-Script):' |
        sed 's/^[0-9]*[A-Z* ] */         /' | cut -c1-150
    done
  fi
fi

# ---------- verdict ----------
ISSUES=$(wc -l < "$ISSUE_FILE")
echo
if [ "$ISSUES" -gt 0 ]; then
  printf '%s>>> %d check(s) over limit - investigate the HIGH lines above%s\n' "$RED" "$ISSUES" "$RST"
  exit 2
else
  printf '%s>>> No high outbound activity found%s\n' "$GRN" "$RST"
fi
