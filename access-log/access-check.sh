#!/bin/bash
#
# review_logs_spanel.sh - Top IPs / user agents from SPanel Apache domain logs
#
# Reads:   /var/log/apache/domlogs/<user>/<domain>   (combined log format)
# Skips:   *.error_log files and empty logs
# Needs:   bash, GNU awk (gawk), tac, sort, date
#
# Run as root to scan all users. A normal user can only scan their own logs.
# Read-only: the script never modifies the logs.

DOMLOGS_DIR="${DOMLOGS_DIR:-/var/log/apache/domlogs}"
MAX_LIST="${MAX_LIST:-20}"         # domains shown in "Requests per domain"
TOP_UA=5                           # user agents shown
GRACE=120                          # seconds of out-of-order lines tolerated (see notes)

RED=$'\033[31;1m'; GREEN=$'\033[32;1m'; YELLOW=$'\033[33;1m'
CYAN=$'\033[36;1m'; DEFAULT=$'\033[0m'
if [ ! -t 1 ] || [ -n "$NO_COLOR" ]; then RED=; GREEN=; YELLOW=; CYAN=; DEFAULT=; fi

export LC_ALL=C

AWK=$(command -v gawk)
if [ -z "$AWK" ]; then
  echo "GNU awk (gawk) is required but was not found." >&2
  exit 1
fi

if [ ! -d "$DOMLOGS_DIR" ]; then
  echo "Log directory $DOMLOGS_DIR not found." >&2
  exit 1
fi

TMP=$(mktemp) || exit 1
DOMS=$(mktemp) || exit 1
PICK=$(mktemp) || exit 1
trap 'rm -f "$TMP" "$DOMS" "$PICK" "$PICK.sel"' EXIT

# Where to read answers from. When run as "curl ... | bash", stdin is the
# script itself, so prompts must read from the terminal (/dev/tty) instead.
if [ -t 0 ]; then
  INPUT=/dev/stdin
elif { : < /dev/tty; } 2>/dev/null; then
  INPUT=/dev/tty
else
  INPUT=/dev/stdin   # no terminal at all: answers can be piped in
fi

ask() {
  if ! read -e -r -p "${CYAN}$1${DEFAULT} " "$2" < "$INPUT"; then
    echo
    echo "${RED}No input available - exiting.${DEFAULT}" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------- user scope
while true; do
  if [ "$(id -u)" -ne 0 ]; then
    default_user=$(whoami)
    ask "User to scan [$default_user]:" scope
    scope=${scope:-$default_user}
  else
    ask "User to scan (username, or 'all' for every user) [all]:" scope
    scope=${scope:-all}
  fi

  if [ "$scope" = "all" ]; then
    users=$(find "$DOMLOGS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
    break
  elif [ -d "$DOMLOGS_DIR/$scope" ]; then
    users=$scope
    break
  else
    echo "${RED}No logs found for user '$scope'.${DEFAULT} Available users:"
    find "$DOMLOGS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '  %f\n' | sort
  fi
done

# ---------------------------------------------------------------- timeframe
# Accepts: 30s, 10 seconds, 5m, 15 min, 2h, 3 hours, 1d, 1 day, 1h30m, none
parse_timeframe() {
  local s=${1,,} total=0 num unit
  s=${s//[[:space:]]/}
  s=${s//,/}
  s=${s//and/}
  [ -z "$s" ] && return 1
  while [ -n "$s" ]; do
    [[ $s =~ ^([0-9]+)([a-z]+)(.*)$ ]] || return 1
    num=${BASH_REMATCH[1]}; unit=${BASH_REMATCH[2]}; s=${BASH_REMATCH[3]}
    case $unit in
      s|sec|secs|second|seconds) total=$(( total + num )) ;;
      m|min|mins|minute|minutes) total=$(( total + num * 60 )) ;;
      h|hr|hrs|hour|hours)       total=$(( total + num * 3600 )) ;;
      d|day|days)                total=$(( total + num * 86400 )) ;;
      w|week|weeks)              total=$(( total + num * 604800 )) ;;
      *) return 1 ;;
    esac
  done
  [ "$total" -gt 0 ] || return 1
  echo "$total"
}

while true; do
  ask "Timeframe (e.g. 30s, 10 minutes, 2h, 1 day, 1h30m) or 'none' for the whole log:" timeframe
  if [ "${timeframe,,}" = "none" ]; then
    seconds=0
    break
  elif seconds=$(parse_timeframe "$timeframe"); then
    break
  else
    echo "${RED}Could not read that timeframe. Try again.${DEFAULT}"
  fi
done

ask "How many top IPs to show [10]:" top_n
[[ $top_n =~ ^[0-9]+$ ]] && [ "$top_n" -gt 0 ] || top_n=10

if [ "$seconds" -gt 0 ]; then
  cutoff=$(( $(date +%s) - seconds ))
  echo "${YELLOW}Counting requests since $(date -d "@$cutoff" '+%d/%b/%Y %H:%M:%S %Z')${DEFAULT}"
else
  cutoff=0
  echo "${YELLOW}Counting all entries in the current logs${DEFAULT}"
fi

# ---------------------------------------------------------------- extraction
# Each matching request becomes one line in $TMP:  user<TAB>domain<TAB>ip<TAB>user-agent
# With a timeframe, files are read newest-first (tac) and reading stops once
# lines are older than the cutoff, so large logs stay fast.
extract() {
  "$AWK" -v cutoff="$1" -v grace="$GRACE" -v usr="$2" -v dom="$3" '
    BEGIN {
      OFS = "\t"
      split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " ")
      for (i = 1; i <= 12; i++) mon[m[i]] = i
    }
    {
      if (cutoff > 0) {
        if (!match($0, /\[([0-9]{2})\/([A-Za-z]{3})\/([0-9]{4}):([0-9]{2}):([0-9]{2}):([0-9]{2}) ([+-])([0-9]{2})([0-9]{2})\]/, t))
          next
        ts = mktime(t[3] " " mon[t[2]] " " t[1] " " t[4] " " t[5] " " t[6], 1)
        off = t[8] * 3600 + t[9] * 60
        ts += (t[7] == "+") ? -off : off
        if (ts < cutoff) {
          if (ts < cutoff - grace) exit
          next
        }
      }
      ip = $1
      ua = "-"
      if (match($0, /"([^"]*)"[[:space:]]*$/, u)) ua = u[1]
      gsub(/\t/, " ", ua)
      print usr, dom, ip, ua
    }'
}

for user in $users; do
  for f in "$DOMLOGS_DIR/$user"/*; do
    [ -f "$f" ] && [ -s "$f" ] || continue
    case $f in *.error_log|*.gz|*.bz2) continue ;; esac
    domain=${f##*/}
    if [ "$cutoff" -gt 0 ]; then
      tac "$f" | extract "$cutoff" "$user" "$domain"
    else
      extract 0 "$user" "$domain" < "$f"
    fi
  done
done > "$TMP"

if [ ! -s "$TMP" ]; then
  echo "${GREEN}No requests found in that timeframe.${DEFAULT}"
  exit 0
fi

# ---------------------------------------------------------------- reports
total=$(wc -l < "$TMP")

# $DOMS: rank<TAB>count<TAB>domain<TAB>user, busiest first
"$AWK" -F'\t' '{ c[$2 "\t" $1]++ } END { for (k in c) print c[k] "\t" k }' "$TMP" \
  | sort -t$'\t' -k1,1nr -k2,2 | "$AWK" -F'\t' -v OFS='\t' '{ print NR, $0 }' > "$DOMS"
domain_count=$(wc -l < "$DOMS")

echo
printf '%sRequests per domain%s (total: %s)\n' "$RED" "$DEFAULT" "$total"
printf '%-4s %-8s %s\n' "#" "COUNT" "DOMAIN"
"$AWK" -F'\t' -v max="$MAX_LIST" 'NR <= max { printf "%-4d %-8d %s (%s)\n", $1, $2, $3, $4 }' "$DOMS"
if [ "$domain_count" -gt "$MAX_LIST" ]; then
  "$AWK" -F'\t' -v max="$MAX_LIST" 'NR > max { n++; r += $2 }
    END { printf "... %d more domains with %d requests in total (pick them by number or name below)\n", n, r }' "$DOMS"
fi

echo
printf '%sTop %s IPs (all scanned domains)%s\n' "$RED" "$top_n" "$DEFAULT"
printf '%-8s %-40s %s\n' "COUNT" "IP" "MOST HIT DOMAIN"
"$AWK" -F'\t' '
  { c[$3]++; d[$3 SUBSEP $2]++ }
  END {
    for (k in d) {
      split(k, p, SUBSEP)
      if (d[k] > best[p[1]]) { best[p[1]] = d[k]; bdom[p[1]] = p[2] }
    }
    for (ip in c) printf "%-8d %-40s %s (%d)\n", c[ip], ip, bdom[ip], best[ip]
  }' "$TMP" | sort -rn | head -n "$top_n"

echo
# Turns the picker answer into rank numbers in $PICK.
# Accepts: 1   1,3   1-5   2 4   scala.example.com   all   (mixed is fine)
pick_domains() {
  local answer=${1,,} tok a b i bad=0
  : > "$PICK"
  if [ "$answer" = "all" ]; then
    cut -f1 "$DOMS" > "$PICK"; return 0
  fi
  for tok in ${answer//,/ }; do
    if [[ $tok =~ ^([0-9]+)-([0-9]+)$ ]]; then
      a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
      [ "$a" -gt "$b" ] && { i=$a; a=$b; b=$i; }
      for (( i = a; i <= b && i <= domain_count; i++ )); do echo "$i"; done >> "$PICK"
      [ "$a" -ge 1 ] && [ "$a" -le "$domain_count" ] || bad=1
    elif [[ $tok =~ ^[0-9]+$ ]]; then
      if [ "$tok" -ge 1 ] && [ "$tok" -le "$domain_count" ]; then echo "$tok" >> "$PICK"; else bad=1; fi
    else
      # domain name (case-insensitive, exact match; www. prefix ignored)
      if ! "$AWK" -F'\t' -v d="${tok#www.}" 'tolower($3) == d { print $1; f = 1 } END { exit !f }' "$DOMS" >> "$PICK"; then
        bad=1
      fi
    fi
    [ "$bad" -eq 1 ] && { echo "${RED}Not found: $tok${DEFAULT}"; return 1; }
  done
  [ -s "$PICK" ]
}

while true; do
  ask "Show top IPs per domain? Enter numbers (e.g. 1  or 1,3  or 1-5), a domain name, 'all', or 'n' to skip [1]:" per_domain
  per_domain=${per_domain:-1}
  case ${per_domain,,} in n|no) break ;; esac
  if pick_domains "$per_domain"; then
    # domain/user pairs to show, in rank order, then their top IPs
    sort -un "$PICK" | "$AWK" -F'\t' 'NR == FNR { want[$1] = 1; next } ($1 in want) { print $3 "\t" $4 "\t" $2 }' - "$DOMS" > "$PICK.sel"
    "$AWK" -F'\t' -v n="$top_n" -v red="$RED" -v def="$DEFAULT" '
      NR == FNR { order[++nd] = $1 "\t" $2; tot[$1 "\t" $2] = $3; next }
      ($2 "\t" $1) in tot { c[$2 "\t" $1, $3]++ }
      END {
        for (i = 1; i <= nd; i++) {
          k = order[i]; split(k, p, "\t")
          printf "\n%sDomain: %s (%s)%s (%d requests)\n", red, p[1], p[2], def, tot[k]
          printf "%-8s %s\n", "COUNT", "IP"; fflush()
          cmd = "sort -rn | head -n " n
          for (x in c) { split(x, q, SUBSEP); if (q[1] == k) printf "%-8d %s\n", c[x], q[2] | cmd }
          close(cmd)
        }
      }' "$PICK.sel" "$TMP"
    rm -f "$PICK.sel"
    break
  fi
done

echo
ask "Show top $TOP_UA user agents? (y/n)" show_ua
if [ "${show_ua,,}" = "y" ]; then
  echo
  printf '%sTop %s user agents%s\n' "$RED" "$TOP_UA" "$DEFAULT"
  printf '%-8s %-8s %s\n' "COUNT" "IPs" "USER AGENT"
  "$AWK" -F'\t' '
    { c[$4]++; if (!seen[$4 SUBSEP $3]++) ips[$4]++ }
    END { for (ua in c) printf "%-8d %-8d %s\n", c[ua], ips[ua], ua }' "$TMP" \
    | sort -rn | head -n "$TOP_UA"
fi
