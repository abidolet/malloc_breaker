#include <stdlib.h>

int	main(void)
{
	char	*a;
	char	*b;

	a = malloc(16);
	if (!a)
		return (0);
	b = malloc(32);
	if (!b)
		return (1);
	a[0] = 'a';
	b[0] = 'b';
	free(b);
	free(a);
	return (0);
}
