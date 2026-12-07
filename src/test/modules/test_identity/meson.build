# Copyright (c) 2025, PostgreSQL Global Development Group

# The helper program signs tokens with OpenSSL, and the server only accepts
# identity tokens in an OpenSSL build.
if not ssl.found() or ssl_library != 'openssl'
  subdir_done()
endif

identity_test_sources = files(
  'identity_test.c',
)

if host_system == 'windows'
  identity_test_sources += rc_bin_gen.process(win32ver_rc, extra_args: [
    '--NAME', 'identity_test',
    '--FILEDESC', 'identity_test - identity token helper program',])
endif

identity_test = executable('identity_test',
  identity_test_sources,
  dependencies: [frontend_code, libpq, ssl],
  kwargs: default_bin_args + {
    'install': false,
  },
)
testprep_targets += identity_test

tests += {
  'name': 'test_identity',
  'sd': meson.current_source_dir(),
  'bd': meson.current_build_dir(),
  'tap': {
    'env': {
      'with_ssl': ssl_library,
    },
    'tests': [
      't/001_identity.pl',
    ],
    'deps': [identity_test],
  },
}
