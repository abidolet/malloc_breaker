# malloc_breaker

Checks that a C program survives when `malloc`, `read` or `write` fails.

It runs your program once to count its calls (N), then re-runs it N times under valgrind, making the i-th call fail on the i-th run. Every leak, invalid access, crash or timeout is reported with the call that caused it.

- `malloc` fails with `NULL` and `errno = ENOMEM`
- `read` and `write` fail with `-1` and `errno = EIO`

## Requirements

- Linux with glibc
- bash >= 5.1
- valgrind
- a C compiler (`cc`, or the one set in `$CC`)

## Installation

```sh
git clone https://github.com/abidolet/malloc_breaker.git
```

There is nothing to build: the script compiles `libmalloc_breaker.so` next to itself on first use.

## Usage

```sh
./malloc_breaker.sh [options] -- <command> [arguments]
```

```sh
./malloc_breaker.sh -- ./my_program arg1 arg2
./malloc_breaker.sh --fail malloc -- ./my_program
./malloc_breaker.sh -j 8 --timeout 10 -- ./my_program
./malloc_breaker.sh --junit report.xml --log-dir logs -- ./my_program
```

| Option | Description |
| --- | --- |
| `--fail <list>` | Calls to make fail, comma-separated (default: `malloc,read,write`) |
| `-j N` | Iterations in parallel (default: 1). Above 1, the command must be safe to run concurrently with itself |
| `--junit <file>` | Write a JUnit XML report |
| `--log-dir <dir>` | Where to keep logs. Logs of a previous run found there are removed |
| `--valgrind-opts "<...>"` | Extra valgrind options, appended after the defaults |
| `--timeout <seconds>` | Kill a run that lasts longer than this and report it as KO (default: no limit) |
| `-h`, `--help` | Show the help |

| Exit status | Meaning |
| --- | --- |
| 0 | All iterations OK, or no call to test |
| 1 | At least one KO |
| 2 | Usage, installation or counting error |

## Example

This program forgets to free `a` when the second `malloc` fails:

```c
a = malloc(16);
if (!a)
	return (0);
b = malloc(32);
if (!b)
	return (1);
```

```
$ ./malloc_breaker.sh -- ./leak
[OK]       No error when malloc n°1 failed.
[KO]       Memory leaks detected when malloc n°2 failed! Check `/tmp/tmp.e4KHw1K0Rs/call_2.valgrind.log` for more details.
[KO]       Malloc breaker tests failed for 1/2 calls.
[INFO]     Logs kept in `/tmp/tmp.e4KHw1K0Rs`
```

Compile your program with `-g` to get line numbers in the valgrind logs.

## Verdicts

| Type | Meaning |
| --- | --- |
| `leak` | Memory still allocated at exit, including "still reachable" blocks |
| `invalid` | Any other valgrind error, such as an invalid read or write |
| `signal` | The program crashed or was killed by a signal |
| `timeout` | The run exceeded `--timeout` |
| `abnormal` | Valgrind itself did not finish properly |
| `unreached` | The call to break was never reached under valgrind, so nothing was tested |

The type appears in the JUnit report, along with a command to reproduce the failure. The exit code of your program is not checked: returning an error after a failed call is fine.

## Limitations

- `calloc` and `realloc` are not made to fail.
- Reads and writes made inside libc, such as those of `printf`, are not made to fail.
- Calls made by forked children are neither counted nor made to fail.
- The program runs with `/dev/null` as standard input.
- Statically linked binaries and wrapper scripts are not supported: pass the program itself.
- If the program defines its own `malloc`, leave `malloc` out of `--fail`.
- The program must exit normally when nothing fails, not through `_exit` or `exec`.
