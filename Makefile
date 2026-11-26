CC ?= cc
CFLAGS += -Wall -Wextra -Werror -fPIC -O2
NAME = libmalloc_breaker.so
SRC = src/malloc_breaker.c
OBJ = $(SRC:.c=.o)

all: $(NAME)

$(NAME): $(OBJ)
	$(CC) -shared -o $@ $(OBJ) -ldl

%.o: %.c
	$(CC) $(CFLAGS) -c $< -o $@

test: all
	./tests/run.sh

clean:
	rm -f $(OBJ)
	rm -rf tests/build

fclean: clean
	rm -f $(NAME)

re: fclean all

.PHONY: all test clean fclean re
