CC      ?= clang
CFLAGS  ?= -O2 -Wall -Wextra
LDFLAGS := -framework ApplicationServices -framework IOKit
PREFIX  ?= /usr/local

rgbforce: src/rgbforce.c
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)

install: rgbforce
	install -d $(PREFIX)/bin
	install -m 755 rgbforce $(PREFIX)/bin/rgbforce

clean:
	rm -f rgbforce

.PHONY: install clean
