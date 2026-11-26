#include <stdlib.h>
#include <sys/types.h>
#include <unistd.h>

static void	use_malloc(int times)
{
	void	*p;

	while (times-- > 0)
	{
		p = malloc(8);
		free(p);
	}
}

int	main(void)
{
	pid_t	parent;
	int		i;

	use_malloc(3);
	parent = getpid();
	if (fork() == 0)
	{
		i = 0;
		while (getppid() == parent && i++ < 500)
			usleep(10000);
		return (0);
	}
	use_malloc(2);
	return (0);
}
