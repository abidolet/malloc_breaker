#include <stdlib.h>

int	main(void)
{
	char	*p;

	p = malloc(16);
	p[0] = 'x';
	free(p);
	return (0);
}
