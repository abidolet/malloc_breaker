#!/bin/bash

RED=''
GREEN=''
CYAN=''
GRAY=''
BOLD=''
NC=''

function setup_colors()
{
	if [[ -t 1 && -z "${NO_COLOR+x}" ]]; then
		RED='\033[0;31m'
		GREEN='\033[0;32m'
		CYAN='\033[0;36m'
		GRAY='\033[90m'
		BOLD='\033[1m'
		NC='\033[0m'
	fi
}

function info()
{
	echo -e "${CYAN}[INFO]    ${NC} $1"
}

function fatal()
{
	echo -e "${RED}${BOLD}[FATAL]   ${NC} $1" >&2
	exit 2
}

function file()
{
	echo -e "${GRAY}\`$1\`${NC}"
}

function ok()
{
	echo -e "${GREEN}[OK]      ${NC} $1"
}

function ko()
{
	echo -e "${RED}[KO]      ${NC} $1"
}

function usage()
{
	cat <<'USAGE'
Usage: malloc-breaker.sh [options] -- <command> [arguments]

Runs <command> once to count its malloc, read and write calls (N), then
re-runs it under valgrind N times, making the i-th call fail on the i-th run.
Calls made by forked children are neither counted nor made to fail.

Options:
  --fail <list>            calls to make fail, comma-separated
                           (default: malloc,read,write)
  -j N                     iterations in parallel (default: 1); above 1,
                           <command> must be safe to run concurrently with
                           itself (no shared output file)
  --junit <file>           write a JUnit XML report
  --log-dir <dir>          where to keep logs; use one directory per run
                           (logs of a previous run found there are removed)
  --valgrind-opts "<...>"  extra valgrind options (word-split, appended
                           after the defaults)
  --timeout <seconds>      kill a run (counting or iteration) that lasts
                           longer than this; reported as a timeout KO
                           (default: no limit)
  -h, --help               show this help

Exit status: 0 all iterations OK, 1 at least one KO, 2 usage/install error.
USAGE
}

log_dir=""
tmp_log_dir=0
keep_logs=0
timeout_s=""
calls="malloc,read,write"
running=0
failures=0
declare -A pid_iter=()
declare -a tmo=()
declare -a started=()
declare -a judged=()
declare -a res_type=()
declare -a res_call=()
declare -a res_msg=()
v_type=""
v_msg=""
v_call=""

function cleanup()
{
	if [[ $tmp_log_dir -eq 1 && $keep_logs -eq 0 && -n "$log_dir" ]]; then
		rm -rf -- "$log_dir"
	fi
}

function on_signal()
{
	local tries=0

	trap '' HUP INT TERM
	if [[ ${#pid_iter[@]} -gt 0 ]]; then
		kill "${!pid_iter[@]}" 2> /dev/null
		while [[ -n "$(jobs -pr)" && $tries -lt 30 ]]; do
			sleep 0.1
			tries=$((tries + 1))
		done
		kill -KILL "${!pid_iter[@]}" 2> /dev/null
		wait 2> /dev/null
	fi
	keep_logs=0
	exit "$1"
}

function count_fatal()
{
	keep_logs=1
	if [[ -n "$junit_file" ]]; then
		{
			echo '<?xml version="1.0" encoding="UTF-8"?>'
			echo '<testsuite name="malloc-breaker" tests="1" failures="0" errors="1">'
			echo "<testcase classname=\"malloc-breaker.$(xesc "$target")\" name=\"count\">"
			echo "<error type=\"count\" message=\"$(xesc "$1")\"/>"
			echo '</testcase>'
			echo '</testsuite>'
		} > "$junit_file"
	fi
	fatal "$1 Output: $(file "$log_dir/malloc_breaker.count.out")"
}

function start_count()
{
	LD_PRELOAD="$preload" MALLOC_BREAKER_TARGET="$target" MALLOC_BREAKER_CALLS="$calls" MALLOC_FAIL_AT='' MALLOC_COUNT_FILE="$count_file" \
		exec "${tmo[@]}" "${cmd[@]}" < /dev/null > "$log_dir/malloc_breaker.count.out" 2>&1
}

function start_iteration()
{
	local i=$1

	LD_PRELOAD="$preload" MALLOC_BREAKER_TARGET="$target" MALLOC_BREAKER_CALLS="$calls" MALLOC_FAIL_AT="$i" MALLOC_FAIL_FILE="$log_dir/call_$i.injected" \
		MALLOC_COUNT_FILE="$log_dir/call_$i.count" \
		exec "${tmo[@]}" valgrind "${vg_opts[@]}" "--log-file=${log_dir//%/%%}/call_$i.valgrind.log" "${cmd[@]}" \
		< /dev/null > "$log_dir/call_$i.out" 2>&1
}

function judge()
{
	local i=$1
	local rc=$2
	local vlog="$log_dir/call_$i.valgrind.log"
	local line=""
	local counts
	local what
	local main_pid=""
	local killed="Process terminating with default action of signal"
	local elapsed=$((SECONDS - ${started[$i]:-$SECONDS}))

	v_type=""
	v_msg=""
	v_call="call $i"
	if [[ -s "$log_dir/call_$i.injected" ]]; then
		v_call=$(< "$log_dir/call_$i.injected")
	fi
	what="${v_call/ / n°}"
	if [[ -n "$timeout_s" && ($rc -eq 124 || $rc -eq 137) && $elapsed -ge $timeout_s ]]; then
		v_type="timeout"
		v_msg="Timed out after ${timeout_s}s when $what failed!"
		return
	fi
	if [[ -f "$vlog" ]] && read -r line < "$vlog" && [[ "$line" =~ ^==([^=]*\ )?([0-9]+)== ]]; then
		main_pid="^==([^=]* )?${BASH_REMATCH[2]}=="
	fi
	if [[ -n "$main_pid" ]] && line=$(grep -Em 1 "$main_pid $killed|$killed (4|6|7|8|11) " "$vlog") \
		&& [[ "$line" =~ signal\ ([0-9]+)\ \(([A-Za-z0-9]+)\) ]]; then
		v_type="signal"
		v_msg="Program crashed with signal ${BASH_REMATCH[1]} (${BASH_REMATCH[2]}) when $what failed!"
		return
	fi
	if [[ $rc -eq 137 && ! -e "$log_dir/call_$i.count" ]]; then
		v_type="signal"
		v_msg="Program killed by signal 9 (SIGKILL) when $what failed!"
		return
	fi
	if [[ -z "$main_pid" ]] || ! grep -Eq "$main_pid ERROR SUMMARY: [0-9]" "$vlog"; then
		v_type="abnormal"
		v_msg="Valgrind ended abnormally (exit code $rc"
		if [[ "$rc" -ge 128 ]]; then
			v_msg+=", signal $((rc - 128)) SIG$(kill -l $((rc - 128)) 2> /dev/null)"
		fi
		v_msg+=") when $what failed!"
		return
	fi
	if grep -Eq 'ERROR SUMMARY: [1-9]' "$vlog"; then
		counts=$(awk '
			function flush()
			{
				if (stack)
				{
					leak = head ~ /(definitely|indirectly|possibly) lost|still reachable/ && head ~ /loss record/
					if (head ~ /^Process terminating with default action of signal/)
						killed[pid] = 1
					if (killed[pid] && (leak || head ~ /^Process terminating/))
						ignored++
					else if (leak)
						leaks++
					else
						others++
				}
				head = ""
				stack = 0
			}
			{
				prefix = $1
				sub(/^==[0-9]+== ?/, "")
				if ($0 == "")
					flush()
				else
				{
					if (head == "" && $0 !~ /^Thread [0-9]+:/)
					{
						head = $0
						pid = prefix
					}
					if ($0 ~ /^ +(at|by) 0x/)
						stack = 1
				}
			}
			END { flush(); print leaks + 0, others + 0, ignored + 0 }
		' "$vlog")
		if [[ "$counts" =~ ^[1-9][0-9]*\ 0\  ]]; then
			v_type="leak"
			v_msg="Memory leaks detected when $what failed!"
			return
		elif [[ ! "$counts" =~ ^0\ 0\ [1-9] ]]; then
			v_type="invalid"
			v_msg="Memory error detected when $what failed!"
			return
		fi
	fi
	if [[ ! -e "$log_dir/call_$i.injected" ]]; then
		v_type="unreached"
		v_msg="Call n°$i was never reached under valgrind, nothing was tested!"
	fi
}

function finish_iteration()
{
	judge "$1" "$2"
	rm -f -- "$log_dir/call_$1.injected" "$log_dir/call_$1.count"
	judged[$1]=1
	res_type[$1]=$v_type
	res_msg[$1]=$v_msg
	res_call[$1]=$v_call
	if [[ -n "$v_type" ]]; then
		failures=$((failures + 1))
	else
		rm -f -- "$log_dir/call_$1.valgrind.log" "$log_dir/call_$1.out"
	fi
}

function reap_one()
{
	local pid=""
	local rc
	local i

	{ wait -n -p pid; } 2> /dev/null
	rc=$?
	if [[ -z "$pid" ]]; then
		running=0
		return 1
	fi
	running=$((running - 1))
	i=${pid_iter[$pid]:-}
	if [[ -n "$i" ]]; then
		unset "pid_iter[$pid]"
		finish_iteration "$i" "$rc"
	fi
	return 0
}

function xml_clean()
{
	if command -v iconv > /dev/null 2>&1; then
		iconv -c -f UTF-8 -t UTF-8 2> /dev/null
	else
		cat
	fi | LC_ALL=C tr -d '\000-\010\013\014\016-\037' \
		| sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

function xesc()
{
	local out

	out=$(printf '%s' "$1" | xml_clean)
	printf '%s' "$out"
}

function repro_command()
{
	local i=$1
	local word
	local quoted
	local out=""

	for word in "LD_PRELOAD=$preload" "MALLOC_BREAKER_TARGET=$target" "MALLOC_BREAKER_CALLS=$calls" "MALLOC_FAIL_AT=$i" \
		valgrind "${vg_opts[@]}" "${cmd[@]}"; do
		printf -v quoted '%q' "$word"
		out+="$quoted "
	done
	printf '%s< /dev/null' "$out"
}

function write_junit()
{
	local total=$1
	local failures=$2
	local i

	{
		echo '<?xml version="1.0" encoding="UTF-8"?>'
		echo "<testsuite name=\"malloc-breaker\" tests=\"$total\" failures=\"$failures\">"
		for ((i = 1; i <= total; i++)); do
			if [[ -z "${res_type[$i]:-}" ]]; then
				echo "<testcase classname=\"malloc-breaker.$(xesc "$target")\" name=\"${res_call[$i]/ / #}\"/>"
				continue
			fi
			echo "<testcase classname=\"malloc-breaker.$(xesc "$target")\" name=\"${res_call[$i]/ / #}\">"
			echo "<failure type=\"${res_type[$i]}\" message=\"$(xesc "${res_msg[$i]}")\">"
			{
				repro_command "$i"
				printf '\n\n'
				if [[ -f "$log_dir/call_$i.valgrind.log" ]]; then
					head -n 200 "$log_dir/call_$i.valgrind.log"
				fi
			} | xml_clean
			echo "</failure>"
			echo "</testcase>"
		done
		echo "</testsuite>"
	} > "$junit_file" || fatal "Cannot write JUnit report $(file "$junit_file")."
}

setup_colors

if ((BASH_VERSINFO[0] < 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] < 1))); then
	fatal "bash >= 5.1 is required (found $BASH_VERSION)."
fi

max_jobs=1
junit_file=""
user_log_dir=""
vg_extra_str=""
have_sep=0
cmd=()

while [[ $# -gt 0 ]]; do
	case "$1" in
		-j)
			[[ $# -ge 2 ]] || fatal "Option -j requires an argument."
			max_jobs=$2
			shift 2
			;;
		--fail)
			[[ $# -ge 2 ]] || fatal "Option --fail requires an argument."
			calls=$2
			shift 2
			;;
		--junit)
			[[ $# -ge 2 ]] || fatal "Option --junit requires an argument."
			junit_file=$2
			shift 2
			;;
		--log-dir)
			[[ $# -ge 2 ]] || fatal "Option --log-dir requires an argument."
			user_log_dir=$2
			shift 2
			;;
		--valgrind-opts)
			[[ $# -ge 2 ]] || fatal "Option --valgrind-opts requires an argument."
			vg_extra_str=$2
			shift 2
			;;
		--timeout)
			[[ $# -ge 2 ]] || fatal "Option --timeout requires an argument."
			timeout_s=$2
			shift 2
			;;
		-h | --help)
			usage
			exit 0
			;;
		--)
			have_sep=1
			shift
			cmd=("$@")
			break
			;;
		*)
			fatal "Unknown option: $1 (try --help)."
			;;
	esac
done

if [[ -f "$junit_file" && -w "$junit_file" ]]; then
	: > "$junit_file"
fi
[[ $have_sep -eq 1 ]] || fatal "Missing '--' before the command (try --help)."
[[ ${#cmd[@]} -gt 0 ]] || fatal "Missing command after '--' (try --help)."
[[ "$max_jobs" =~ ^[1-9][0-9]*$ ]] || fatal "Option -j expects a positive integer, got '$max_jobs'."
[[ "$calls" =~ ^(malloc|read|write)(,(malloc|read|write))*$ ]] \
	|| fatal "Option --fail expects a comma-separated list of malloc, read and write, got '$calls'."
if [[ -n "$timeout_s" ]]; then
	[[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || fatal "Option --timeout expects a positive integer, got '$timeout_s'."
	command -v timeout > /dev/null 2>&1 || fatal "timeout not found in PATH."
	tmo=(timeout -k 2 "$timeout_s")
fi

script_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
lib="$script_dir/libmalloc_breaker.so"
[[ "$lib" != *[$' \t:']* ]] || fatal "The library path contains a space, a tab or ':', which LD_PRELOAD cannot handle: $(file "$lib")"
src="$script_dir/malloc_breaker.c"
if [[ ! -f "$lib" || "$src" -nt "$lib" ]]; then
	"${CC:-cc}" -shared -fPIC -O2 -o "$lib.$$" "$src" -ldl && mv -f -- "$lib.$$" "$lib" \
		|| fatal "Cannot build $(file "$lib")."
fi
command -v valgrind > /dev/null 2>&1 || fatal "valgrind not found in PATH."
target=$(basename -- "${cmd[0]}")
if [[ "${cmd[0]}" != */* ]]; then
	resolved=$(type -P -- "${cmd[0]}")
	[[ -n "$resolved" ]] || fatal "Command not found: ${cmd[0]}"
	cmd[0]=$resolved
elif [[ ! -f "${cmd[0]}" || ! -x "${cmd[0]}" ]]; then
	fatal "Command not found or not executable: ${cmd[0]}"
fi
preload="$lib${LD_PRELOAD:+:$LD_PRELOAD}"

vg_extra=()
read -r -a vg_extra <<< "$vg_extra_str"
for opt in "${vg_extra[@]}"; do
	case "$opt" in
		-q | --quiet | --log-file=* | --log-fd=* | --log-socket=* | --xml=yes | --trace-children=yes | --time-stamp=yes)
			fatal "Valgrind option '$opt' is not allowed in --valgrind-opts: it would break the verdicts."
			;;
	esac
done
vg_opts=(
	--command-line-only=yes
	--soname-synonyms=somalloc=nouserintercepts
	--leak-check=full
	--show-leak-kinds=all
	--errors-for-leak-kinds=all
	--error-exitcode=99
	--vgdb=no
	"${vg_extra[@]}"
)

trap 'cleanup' EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

if [[ -n "$user_log_dir" ]]; then
	mkdir -p -- "$user_log_dir" || fatal "Cannot create log directory $(file "$user_log_dir")."
	log_dir=$(CDPATH='' cd -- "$user_log_dir" && pwd) || fatal "Cannot enter log directory $(file "$user_log_dir")."
	rm -f -- "$log_dir"/call_[0-9]*.{valgrind.log,out,injected,count}
else
	log_dir=$(mktemp -d) && log_dir=$(readlink -f -- "$log_dir") || fatal "Cannot create a temporary directory."
	tmp_log_dir=1
fi

if [[ -n "$junit_file" ]]; then
	junit_dir=$(dirname -- "$junit_file")
	if [[ ! -d "$junit_dir" || ! -w "$junit_dir" || -d "$junit_file" || (-e "$junit_file" && ! -w "$junit_file") ]]; then
		fatal "Cannot write JUnit report $(file "$junit_file")."
	fi
fi

count_file="$log_dir/malloc_breaker.count"
rm -f -- "$count_file"
count_start=$SECONDS
start_count &
pid_iter[$!]=0
{ wait "$!"; } 2> /dev/null
count_rc=$?
unset "pid_iter[$!]"
total=""
if [[ -f "$count_file" ]]; then
	total=$(< "$count_file")
fi
if [[ -n "$timeout_s" && ($count_rc -eq 124 || $count_rc -eq 137) && $((SECONDS - count_start)) -ge $timeout_s ]]; then
	count_fatal "Timed out after ${timeout_s}s while counting calls."
fi
if [[ ! "$total" =~ ^[0-9]+$ ]]; then
	count_fatal "Could not count calls (no valid count written). Likely causes: statically linked binary, wrapper script instead of the program itself, program defining its own malloc (leave it out of --fail), program killed by a signal even without injected failure, or program leaving through _exit or exec."
fi
total=$((10#$total))
rm -f -- "$count_file" "$log_dir/malloc_breaker.count.out"

if [[ $total -eq 0 ]]; then
	info "No call to $calls detected, skipping malloc breaker tests."
	if [[ -n "$junit_file" ]]; then
		write_junit 0 0
	fi
	exit 0
fi

for ((i = 1; i <= total; i++)); do
	if [[ $running -ge $max_jobs ]]; then
		reap_one
	fi
	started[i]=$SECONDS
	start_iteration "$i" &
	pid_iter[$!]=$i
	running=$((running + 1))
done
while [[ $running -gt 0 ]]; do
	reap_one || break
done
wait
for ((i = 1; i <= total; i++)); do
	if [[ -z "${judged[$i]:-}" ]]; then
		finish_iteration "$i" 0
	fi
done

for ((i = 1; i <= total; i++)); do
	if [[ -n "${res_type[$i]}" ]]; then
		ko "${res_msg[$i]} Check $(file "$log_dir/call_$i.valgrind.log") for more details."
	else
		ok "No error when ${res_call[$i]/ / n°} failed."
	fi
done

if [[ $failures -eq 0 ]]; then
	ok "Malloc breaker tests passed for all $total calls."
else
	keep_logs=1
	ko "Malloc breaker tests failed for $failures/$total calls."
	info "Logs kept in $(file "$log_dir")"
fi
if [[ -n "$junit_file" ]]; then
	write_junit "$total" "$failures"
fi
exit $((failures > 0))
