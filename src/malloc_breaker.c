#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern void	*__libc_malloc(size_t);

static void	*(*real_malloc)(size_t) = NULL;
static int	resolving = 0;
static int	initialized = 0;
static int	active = 0;
static long	fail_at = 0;
static long	malloc_called = 0;
static pid_t	owner_pid = 0;

static void	init_env(void)
{
	const char	*target;
	const char	*env;
	char		*end;
	long		value;

	if (__atomic_load_n(&initialized, __ATOMIC_ACQUIRE))
		return ;
	/* Too early: libc has not set the program name yet, retry on the next call. */
	if (!program_invocation_short_name || !*program_invocation_short_name)
		return ;
	target = getenv("MALLOC_BREAKER_TARGET");
	if (target && *target && !strcmp(target, program_invocation_short_name))
	{
		active = 1;
		owner_pid = getpid();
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
		if (write(2, msg, sizeof(msg) - 1) < 0)
			(void)0;
		abort();
	}
	__atomic_store_n(&real_malloc, (void *(*)(size_t))sym, __ATOMIC_RELEASE);
}

void	*malloc(size_t size)
{
	void	*(*fn)(size_t);
	long	n;

	fn = __atomic_load_n(&real_malloc, __ATOMIC_ACQUIRE);
	if (!fn)
	{
		if (resolving)
			return (__libc_malloc(size));
		resolve_real_malloc();
		fn = __atomic_load_n(&real_malloc, __ATOMIC_ACQUIRE);
	}
	init_env();
	if (!active)
		return (fn(size));
	n = __atomic_add_fetch(&malloc_called, 1, __ATOMIC_RELAXED);
	if (n == fail_at)
	{
		errno = ENOMEM;
		return (NULL);
	}
	return (fn(size));
}

__attribute__((constructor)) static void	record_owner(void)
{
	init_env();
}

__attribute__((destructor)) static void	write_malloc_called(void)
{
	const char	*path;
	char		buf[32];
	char		*p;
	long		n;
	int			fd;

	init_env();
	path = getenv("MALLOC_COUNT_FILE");
	if (!active || !path || !*path || getpid() != owner_pid)
		return ;
	n = __atomic_load_n(&malloc_called, __ATOMIC_RELAXED);
	p = buf + sizeof(buf);
	*--p = '\n';
	while (1)
	{
		*--p = '0' + n % 10;
		n /= 10;
		if (!n)
			break ;
	}
	fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
	if (fd < 0)
		return ;
	if (write(fd, p, buf + sizeof(buf) - p) < 0)
		(void)0;
	close(fd);
}
