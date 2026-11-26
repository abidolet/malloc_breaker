#include <stdlib.h>
#include <string.h>

int	main(void)
{
	char	*(*volatile copy)(char *, const char *, size_t);
	char	buf[32];
	char	*p;

	copy = strncpy;
	memset(buf, 'x', sizeof(buf));
	copy(buf + 4, buf, 8);
	p = malloc(16);
	free(p);
	return (0);
}
