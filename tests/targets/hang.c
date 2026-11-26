#include <stdlib.h>

int	main(void)
{
	char	*p;

	p = malloc(16);
	if (!p)
	{
		while (1)
			;
	}
	free(p);
	return (0);
}
