#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

enum e_call
{
	CALL_MALLOC,
	CALL_READ,
	CALL_WRITE,
	CALL_COUNT
};

extern void	*__libc_malloc(size_t);

static const char	*const g_names[CALL_COUNT] = {"malloc", "read", "write"};

static void	*(*real_malloc)(size_t) = NULL;
static int	resolving = 0;
static int	initialized = 0;
static int	active = 0;
static long	fail_at = 0;
static long	total = 0;
static long	called[CALL_COUNT];
static int	enabled[CALL_COUNT];
static pid_t	owner_pid = 0;
static int	exiting = 0;
static char	count_file[PATH_MAX];
static char	fail_file[PATH_MAX];

static void	copy_env(char *dst, const char *name)
{
	const char	*env;

	env = getenv(name);
	if (env && strlen(env) < PATH_MAX)
		strcpy(dst, env);
}

static void	init_env(void)
{
	const char	*target;
	const char	*env;
	char		*end;
	long		value;
	int			call;

	if (__atomic_load_n(&initialized, __ATOMIC_ACQUIRE))
		return ;
	if (!program_invocation_short_name || !*program_invocation_short_name)
		return ;
	target = getenv("MALLOC_BREAKER_TARGET");
	if (target && *target && !strcmp(target, program_invocation_short_name))
	{
		active = 1;
		owner_pid = getpid();
		copy_env(count_file, "MALLOC_COUNT_FILE");
		copy_env(fail_file, "MALLOC_FAIL_FILE");
		env = getenv("MALLOC_BREAKER_CALLS");
		call = -1;
		while (++call < CALL_COUNT)
			enabled[call] = !env || !*env || strstr(env, g_names[call]);
		env = getenv("MALLOC_FAIL_AT");
		if (env && *env)
		{
			value = strtol(env, &end, 10);
			if (*end == '\0' && value >= 1)
				fail_at = value;
		}
	}
	__atomic_store_n(&initialized, 1, __ATOMIC_RELEASE);
}

static void	resolve_real_malloc(void)
{
	static const char	msg[] = "malloc_breaker: dlsym(malloc) failed\n";
	void				*sym;

	resolving = 1;
	sym = dlsym(RTLD_NEXT, "malloc");
	resolving = 0;
	if (!sym)
	{
		if (syscall(SYS_write, 2, msg, sizeof(msg) - 1) < 0)
			(void)0;
		abort();
	}
	__atomic_store_n(&real_malloc, (void *(*)(size_t))sym, __ATOMIC_RELEASE);
}

static void	write_file(const char *path, int flags, const char *name, long n)
{
	char	buf[64];
	char	*p;
	int		fd;

	p = buf + sizeof(buf);
	*--p = '\n';
	while (1)
	{
		*--p = '0' + n % 10;
		n /= 10;
		if (!n)
			break ;
	}
	if (*name)
	{
		*--p = ' ';
		p -= strlen(name);
		memcpy(p, name, strlen(name));
	}
	fd = syscall(SYS_openat, AT_FDCWD, path, O_WRONLY | O_CREAT | O_CLOEXEC | flags, 0644);
	if (fd < 0)
		return ;
	if (syscall(SYS_write, fd, p, buf + sizeof(buf) - p) < 0)
		(void)0;
	syscall(SYS_close, fd);
}

static void	write_count(void)
{
	if (active && *count_file && getpid() == owner_pid)
		write_file(count_file, O_TRUNC, "", __atomic_load_n(&total, __ATOMIC_RELAXED));
}

static int	must_fail(int call)
{
	long	n;
	long	rank;

	init_env();
	if (!active || !enabled[call] || getpid() != owner_pid)
		return (0);
	n = __atomic_add_fetch(&total, 1, __ATOMIC_RELAXED);
	rank = __atomic_add_fetch(&called[call], 1, __ATOMIC_RELAXED);
	if (exiting)
		write_count();
	if (n != fail_at)
		return (0);
	if (*fail_file)
		write_file(fail_file, O_EXCL, g_names[call], rank);
	return (1);
}

void	*malloc(size_t size)
{
	void	*(*fn)(size_t);

	fn = __atomic_load_n(&real_malloc, __ATOMIC_ACQUIRE);
	if (!fn)
	{
		if (resolving)
			return (__libc_malloc(size));
		resolve_real_malloc();
		fn = __atomic_load_n(&real_malloc, __ATOMIC_ACQUIRE);
	}
	if (must_fail(CALL_MALLOC))
	{
		errno = ENOMEM;
		return (NULL);
	}
	return (fn(size));
}

ssize_t	read(int fd, void *buf, size_t size)
{
	static ssize_t	(*fn)(int, void *, size_t) = NULL;

	if (must_fail(CALL_READ))
	{
		errno = EIO;
		return (-1);
	}
	if (!fn)
		fn = (ssize_t (*)(int, void *, size_t))dlsym(RTLD_NEXT, "read");
	return (fn(fd, buf, size));
}

ssize_t	__read_chk(int fd, void *buf, size_t size, size_t buf_size)
{
	static ssize_t	(*fn)(int, void *, size_t, size_t) = NULL;

	if (must_fail(CALL_READ))
	{
		errno = EIO;
		return (-1);
	}
	if (!fn)
		fn = (ssize_t (*)(int, void *, size_t, size_t))dlsym(RTLD_NEXT, "__read_chk");
	return (fn(fd, buf, size, buf_size));
}

ssize_t	write(int fd, const void *buf, size_t size)
{
	static ssize_t	(*fn)(int, const void *, size_t) = NULL;

	if (must_fail(CALL_WRITE))
	{
		errno = EIO;
		return (-1);
	}
	if (!fn)
		fn = (ssize_t (*)(int, const void *, size_t))dlsym(RTLD_NEXT, "write");
	return (fn(fd, buf, size));
}

__attribute__((constructor)) static void	record_owner(void)
{
	Dl_info	used;
	Dl_info	own;

	init_env();
	if (active && enabled[CALL_MALLOC] && dladdr(dlsym(RTLD_DEFAULT, "malloc"), &used) && dladdr(&active, &own)
		&& used.dli_fbase != own.dli_fbase)
		active = 0;
}

__attribute__((destructor)) static void	write_total(void)
{
	init_env();
	exiting = 1;
	write_count();
}
