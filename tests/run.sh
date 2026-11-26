#!/bin/bash

RED=''
GREEN=''
YELLOW=''
CYAN=''
NC=''

if [[ -t 1 && -z "${NO_COLOR+x}" ]]; then
	RED='\033[0;31m'
	GREEN='\033[0;32m'
	YELLOW='\033[0;33m'
	CYAN='\033[0;36m'
	NC='\033[0m'
fi

function info()
{
	echo -e "${CYAN}[INFO]    ${NC} $1"
}

function fatal()
{
	echo -e "${RED}[FATAL]   ${NC} $1"
	exit 1
}

function ok()
{
	echo -e "${GREEN}[OK]      ${NC} $1"
}

function ko()
{
	echo -e "${RED}[KO]      ${NC} $1"
}

function skip()
{
	echo -e "${YELLOW}[SKIP]    ${NC} $1"
}

n_pass=0
n_fail=0
n_skip=0

function assert_eq()
{
	if [[ "$2" == "$3" ]]; then
		ok "$1"
		n_pass=$((n_pass + 1))
	else
		ko "$1 (expected '$2', got '$3')"
		n_fail=$((n_fail + 1))
	fi
}

function assert_true()
{
	local desc=$1

	shift
	if "$@" > /dev/null 2>&1; then
		ok "$desc"
		n_pass=$((n_pass + 1))
	else
		ko "$desc"
		n_fail=$((n_fail + 1))
	fi
}

function skip_assert()
{
	skip "$1"
	n_skip=$((n_skip + 1))
}

root=$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")
cd "$root" || fatal "Cannot enter $root."

lib="$root/libmalloc_breaker.so"
mb="$root/malloc-breaker"
build="tests/build"
[[ -f "$lib" ]] || fatal "$lib not found. Run \`make\` first."
command -v valgrind > /dev/null 2>&1 || fatal "valgrind not found in PATH."

work=$(mktemp -d) || fatal "Cannot create a temporary directory."
trap 'rm -rf -- "$work"' EXIT

export NO_COLOR=1

mkdir -p "$build"
for t in clean leak crash exit255 exit124 nomalloc fork hang overlap; do
	"${CC:-cc}" -g -O0 -Wall -Wextra -Werror -o "$build/$t" "tests/targets/$t.c" \
		|| fatal "Cannot compile tests/targets/$t.c."
done

vg_lib_opts=(--soname-synonyms=somalloc=nouserintercepts -q)

function count_run()
{
	if [[ "${4:-}" == "valgrind" ]]; then
		LD_PRELOAD="$lib" MALLOC_BREAKER_TARGET="$1" MALLOC_COUNT_FILE="$2" \
			valgrind "${vg_lib_opts[@]}" "$3" > /dev/null 2>&1 < /dev/null
	else
		LD_PRELOAD="$lib" MALLOC_BREAKER_TARGET="$1" MALLOC_COUNT_FILE="$2" \
			"$3" > /dev/null 2>&1 < /dev/null
	fi
}

function count_procs()
{
	local n=0
	local f

	for f in /proc/[0-9]*/cmdline; do
		if [[ "$(tr '\0' ' ' < "$f" 2> /dev/null)" == *"$1"* ]]; then
			n=$((n + 1))
		fi
	done
	echo "$n"
}

function junit_unescape()
{
	sed -e 's/&quot;/"/g' -e 's/&gt;/>/g' -e 's/&lt;/</g' -e 's/&amp;/\&/g'
}

info "Library"

count_run clean "$work/c1" "$build/clean"
count_run clean "$work/c2" "$build/clean"
count_run clean "$work/c3" "$build/clean" valgrind
c1=$(cat "$work/c1" 2> /dev/null)
c2=$(cat "$work/c2" 2> /dev/null)
c3=$(cat "$work/c3" 2> /dev/null)
assert_true "count file of clean is an integer > 0" test "${c1:-0}" -gt 0
assert_eq "count of clean is identical on two runs" "$c1" "$c2"
assert_eq "count of clean is identical under valgrind" "$c1" "$c3"

count_run other "$work/c4" "$build/clean"
assert_true "no count file when the target name does not match" test ! -e "$work/c4"

rc=$( ( LD_PRELOAD="$lib" MALLOC_BREAKER_TARGET=crash MALLOC_FAIL_AT=1 "$build/crash" > /dev/null 2>&1; echo $? ) 2> /dev/null)
assert_eq "crash with MALLOC_FAIL_AT=1 dies of SIGSEGV (139)" "139" "$rc"

LD_PRELOAD="$lib" MALLOC_BREAKER_TARGET=fork MALLOC_COUNT_FILE="$work/fork.count" \
	"$build/fork" 2>&1 < /dev/null | cat > /dev/null
assert_eq "fork: the count is the parent's, not the later-exiting child's" "5" \
	"$(cat "$work/fork.count" 2> /dev/null)"

info "Launcher"

"$mb" -- "$build/fork" 2>&1 | grep -q 'all 5 malloc calls'
assert_eq "fork: the launcher tests all 5 malloc of the parent" "0" "${PIPESTATUS[1]}"

"$mb" -- "$build/clean" > "$work/clean.out" 2>&1
assert_eq "clean: exit code 0" "0" "$?"
assert_eq "clean: one [OK] line per malloc" "$c1" "$(grep -c '^\[OK\] .*malloc n°[0-9]* failed' "$work/clean.out")"

"$mb" -- "$build/leak" > "$work/leak.out" 2>&1
assert_true "leak: malloc #1 is shown as OK" grep -q '^\[OK\] .*malloc n°1 failed' "$work/leak.out"
assert_true "leak: malloc #2 is shown as KO" grep -q '^\[KO\] .*malloc n°2 failed' "$work/leak.out"

"$mb" --junit "$work/leak.xml" -- "$build/leak" > /dev/null 2>&1
assert_eq "leak: exit code 1" "1" "$?"
assert_eq "leak: exactly one <failure" "1" "$(grep -c '<failure' "$work/leak.xml")"
assert_eq "leak: the failure is a leak for malloc #2" "1" \
	"$(grep -A1 'name="malloc #2"' "$work/leak.xml" | grep -c 'failure type="leak"')"

"$mb" --junit "$work/crash.xml" -- "$build/crash" > /dev/null 2>&1
assert_eq "crash: exit code 1" "1" "$?"
assert_eq "crash: a <failure of type signal" "1" \
	"$(grep -c 'failure type="signal"' "$work/crash.xml")"

for t in leak crash; do
	"$mb" -j 1 --junit "$work/$t.j1.xml" -- "$build/$t" > /dev/null 2>&1
	rc1=$?
	"$mb" -j 4 --junit "$work/$t.j4.xml" -- "$build/$t" > /dev/null 2>&1
	rc4=$?
	v1=$(grep -oE 'name="malloc #[0-9]+"|failure type="[a-z]+"' "$work/$t.j1.xml")
	v4=$(grep -oE 'name="malloc #[0-9]+"|failure type="[a-z]+"' "$work/$t.j4.xml")
	assert_eq "$t: same exit code with -j 1 and -j 4" "$rc1" "$rc4"
	assert_eq "$t: same verdicts with -j 1 and -j 4" "$v1" "$v4"
done

"$mb" --junit "$work/clean.xml" -- "$build/clean" > /dev/null 2>&1
if command -v xmllint > /dev/null 2>&1; then
	assert_true "JUnit of clean is well-formed XML" xmllint --noout "$work/clean.xml"
	assert_true "JUnit of leak is well-formed XML" xmllint --noout "$work/leak.xml"
	assert_true "JUnit of crash is well-formed XML" xmllint --noout "$work/crash.xml"
else
	skip_assert "JUnit well-formedness (xmllint not installed)"
fi

repro=$(sed -n '/<failure/{n;p;q}' "$work/leak.xml" | junit_unescape)
replay=$(bash -c "$repro" 2>&1)
assert_true "leak: reproduction command from the JUnit replays the leak" \
	grep -Eq 'definitely lost: [1-9]' <<< "$replay"

"$mb" --junit "$work/zero.xml" -- "$build/nomalloc" > /dev/null 2>&1
assert_eq "no malloc: exit code 0 and an empty JUnit report" "0 1" \
	"$? $(grep -c 'tests="0" failures="0"' "$work/zero.xml")"

"$mb" "$build/clean" > /dev/null 2>&1
assert_eq "usage: missing '--' gives exit code 2" "2" "$?"
"$mb" -- > /dev/null 2>&1
assert_eq "usage: missing command gives exit code 2" "2" "$?"
"$mb" --bogus -- "$build/clean" > /dev/null 2>&1
assert_eq "usage: unknown option gives exit code 2" "2" "$?"
"$mb" -j 0 -- "$build/clean" > /dev/null 2>&1
assert_eq "usage: -j 0 gives exit code 2" "2" "$?"
"$mb" -j abc -- "$build/clean" > /dev/null 2>&1
assert_eq "usage: -j abc gives exit code 2" "2" "$?"
"$mb" -- "$build/does_not_exist" > /dev/null 2>&1
assert_eq "usage: nonexistent command gives exit code 2" "2" "$?"

"$mb" --log-dir "$work/logs-leak" -- "$build/leak" > /dev/null 2>&1
assert_true "--log-dir keeps the valgrind log of the KO iteration" test -s "$work/logs-leak/malloc_2.valgrind.log"
assert_true "--log-dir drops the logs of the OK iteration" test ! -e "$work/logs-leak/malloc_1.valgrind.log"
"$mb" --log-dir "$work/logs-clean" -- "$build/clean" > /dev/null 2>&1
assert_eq "--log-dir keeps no iteration logs when everything is OK" "0" \
	"$(find "$work/logs-clean" -name 'malloc_*' | wc -l)"

"$build/exit255" > /dev/null 2>&1
assert_eq "exit255: the witness really exits with 255" "255" "$?"
"$mb" -- "$build/exit255" > /dev/null 2>&1
assert_eq "exit255: a clean exit(255) is not a failure" "0" "$?"

mkdir "$work/with space"
cp "$mb" "$lib" "$work/with space/"
"$work/with space/malloc-breaker" -- "$build/clean" > "$work/space.out" 2>&1
assert_eq "library path with a space: exit code 2" "2" "$?"
assert_true "library path with a space: explicit message" grep -q 'library path' "$work/space.out"

"$mb" --log-dir "$work/50%p%%" --junit "$work/pct.xml" -- "$build/leak" > /dev/null 2>&1
assert_eq "'%' in --log-dir: leak exit code 1" "1" "$?"
assert_true "'%' in --log-dir: the log is where expected" test -s "$work/50%p%%/malloc_2.valgrind.log"
assert_eq "'%' in --log-dir: the verdict is still a leak" "1" "$(grep -c 'failure type="leak"' "$work/pct.xml")"
"$mb" --log-dir "$work/50%p%%" -- "$build/clean" > /dev/null 2>&1
assert_eq "'%' in --log-dir: clean exit code 0" "0" "$?"

"$mb" --junit "$work/overlap.xml" -- "$build/overlap" > /dev/null 2>&1
assert_eq "overlap: exit code 1" "1" "$?"
failures=$(grep -c '<failure' "$work/overlap.xml")
assert_true "overlap: there are failures" test "$failures" -gt 0
assert_eq "overlap: a non-leak error is invalid, not leak" "$failures" \
	"$(grep -c 'failure type="invalid"' "$work/overlap.xml")"

"$mb" --valgrind-opts "-q" -- "$build/clean" > /dev/null 2>&1
assert_eq "valgrind-opts: -q gives exit code 2" "2" "$?"
"$mb" --valgrind-opts "--leak-check=full --log-file=/dev/null" -- "$build/clean" > /dev/null 2>&1
assert_eq "valgrind-opts: --log-file= gives exit code 2" "2" "$?"
"$mb" --valgrind-opts "--leak-check=no" -- "$build/clean" > /dev/null 2>&1
assert_eq "valgrind-opts: --leak-check=no is still accepted" "0" "$?"

"$mb" --timeout abc -- "$build/clean" > /dev/null 2>&1
assert_eq "usage: --timeout abc gives exit code 2" "2" "$?"
"$mb" --timeout 0 -- "$build/clean" > /dev/null 2>&1
assert_eq "usage: --timeout 0 gives exit code 2" "2" "$?"
"$mb" --timeout 120 -- "$build/clean" > /dev/null 2>&1
assert_eq "timeout: a run within the limit is not affected" "0" "$?"

start=$SECONDS
"$mb" --timeout 3 --junit "$work/hang.xml" -- "$build/hang" "$work" > /dev/null 2>&1
assert_eq "timeout: looping witness gives exit code 1" "1" "$?"
assert_eq "timeout: the failure is of type timeout" "1" "$(grep -c 'failure type="timeout"' "$work/hang.xml")"
assert_true "timeout: bounded duration" test $((SECONDS - start)) -lt 30
assert_eq "timeout: no process left behind" "0" "$(count_procs "$work")"

start=$SECONDS
"$mb" --timeout 2 -- sleep 301 > /dev/null 2>&1
assert_eq "timeout: a counting run that hangs gives exit code 2" "2" "$?"
assert_true "timeout: the counting run is bounded too" test $((SECONDS - start)) -lt 30
assert_eq "timeout: no counting process left behind" "0" "$(count_procs "sleep 301")"

"$mb" --timeout 60 -- "$build/exit124" > /dev/null 2>&1
assert_eq "timeout: a clean exit(124) is not a timeout" "0" "$?"

printf '#!/bin/sh\nexec "%s"\n' "$build/clean" > "$work/wrapper.sh"
chmod +x "$work/wrapper.sh"
echo stale > "$work/wrapper.xml"
MALLOC_BREAKER_TARGET=clean "$mb" --junit "$work/wrapper.xml" -- "$work/wrapper.sh" > /dev/null 2>&1
assert_eq "wrapper script: exit code 2, never a silent OK" "2" "$?"
assert_eq "count failure: the JUnit report carries an error" "1" \
	"$(grep -c '<error type="count"' "$work/wrapper.xml")"
if command -v xmllint > /dev/null 2>&1; then
	assert_true "count failure: the JUnit report is well-formed XML" xmllint --noout "$work/wrapper.xml"
else
	skip_assert "count failure JUnit well-formedness (xmllint not installed)"
fi

mkdir "$work/logs-stale"
echo old > "$work/logs-stale/malloc_9.valgrind.log"
"$mb" --log-dir "$work/logs-stale" -- "$build/clean" > /dev/null 2>&1
assert_true "--log-dir: logs of a previous run are removed" test ! -e "$work/logs-stale/malloc_9.valgrind.log"

echo
if [[ $n_fail -eq 0 ]]; then
	ok "$n_pass assertions passed, $n_skip skipped."
	exit 0
fi
ko "$n_fail assertions failed, $n_pass passed, $n_skip skipped."
exit 1
