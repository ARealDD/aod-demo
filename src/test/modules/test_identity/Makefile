# src/test/modules/test_identity/Makefile

PGFILEDESC = "identity_test - identity token helper program"
PGAPPICON = win32

PROGRAM = identity_test
OBJS = $(WIN32RES) identity_test.o

NO_INSTALL = 1

PG_CPPFLAGS = -I$(libpq_srcdir)
PG_LIBS_INTERNAL += $(libpq_pgport)
PG_LIBS += $(filter -lcrypto -lssl, $(LIBS))

TAP_TESTS = 1

ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = src/test/modules/test_identity
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
