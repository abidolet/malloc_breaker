#include <stdio.h>
#include <stdlib.h>

int	main(void)
{
	char	*a;
	char	*b;
	char	*c;

	a = malloc(16);
	if (!a)
		return (1);
	b = malloc(32);
	if (!b)
	{
		free(a);
		return (1);
	}
	c = malloc(64);
	if (!c)
	{
		free(b);
		free(a);
		return (1);
	}
	a[0] = 'a';
	b[0] = 'b';
	c[0] = 'c';
	printf("clean: %c%c%c\n", a[0], b[0], c[0]);
	free(c);
	free(b);
	free(a);
	return (0);
}
