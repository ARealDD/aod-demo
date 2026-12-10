# Copyright (c) 2025, PostgreSQL Global Development Group

# Identity context: tokens submitted through the protocol message, their
# validation, the context built from them, and its lifetime.
#
# The scenarios follow the requirements of the identity-context change.
# Data role DDL and the trusted issuer list are covered by the data_role and
# trusted_issuer regression tests; this test covers everything that needs a
# token on a connection.

use strict;
use warnings FATAL => 'all';

use File::Copy;
use JSON::PP;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

if ($ENV{with_ssl} ne 'openssl')
{
	plan skip_all => 'identity tokens require OpenSSL';
}

my $dir = PostgreSQL::Test::Utils::tempdir;
my $tokdir = "$dir/tok";
mkdir $tokdir or die "could not create $tokdir: $!";

# Start the server first: the short-lived token below must not run out
# while initdb is still working.
my $node = PostgreSQL::Test::Cluster->new('identity');
$node->init;

# Trust authentication: the tests log in as several roles, and connect as a
# data role name to see that the server has no such role.  (On Windows the
# default setup uses SSPI, which would refuse those users first.)
open my $hba, '>', $node->data_dir . '/pg_hba.conf'
  or die "could not write pg_hba.conf: $!";
print $hba "local all all trust\n" unless $windows_os;
print $hba "host all all 127.0.0.1/32 trust\n";
print $hba "host all all ::1/128 trust\n";
close $hba;

$node->start;

command_ok([ 'identity_test', 'gen', $tokdir ], 'generate keys and tokens');

my $tokens = decode_json(slurp_file("$tokdir/tokens.json"));
my $issued_at = slurp_file("$tokdir/now");
$issued_at =~ s/\s+$//;

# Each token is also written to its own file, for the helper's SET command.
foreach my $name (keys %$tokens)
{
	open my $fh, '>', "$tokdir/$name" or die "could not write $name: $!";
	print $fh $tokens->{$name};
	close $fh;
}

# The issuer reads its keys from a local file.  Tests swap the file's content
# to simulate key rotation and an unreachable key source.
my $jwks = "$tokdir/current_jwks.json";
copy("$tokdir/jwks.json", $jwks) or die "copy failed: $!";
my $jwks_sql = $jwks;
$jwks_sql =~ s/'/''/g;

$node->safe_psql(
	'postgres', qq{
	CREATE DATA ROLE analyst;
	CREATE DATA ROLE op_agent;
	CREATE ROLE regress_reader LOGIN;
	CREATE ROLE app LOGIN;
	SELECT pg_create_trusted_issuer('https://idp.example.com',
		'file://$jwks_sql', 'aod', 'roles', 'sub', 3600,
		ARRAY['sub', 'region'], NULL, 300, true, true);
});

# Turn a script into the helper's input.  A line "SET a u" names token files
# under $tokdir ("-" means no token).
sub script_input
{
	my ($script) = @_;
	my @lines;
	foreach my $l (split /\n/, $script)
	{
		$l =~ s/^\s+//;
		next if $l eq '';
		if ($l =~ /^SET (\S+) (\S+)$/)
		{
			my ($a, $u) = ($1, $2);
			$a = "$tokdir/$a" unless $a eq '-';
			$u = "$tokdir/$u" unless $u eq '-';
			$l = "SET $a $u";
		}
		elsif ($l =~ /^TXN (\S+)$/)
		{
			my $u = $1;
			$u = "$tokdir/$u" unless $u eq '-';
			$l = "TXN $u";
		}
		elsif ($l =~ /^PIPE (\S+) (.*)$/)
		{
			my ($u, $q) = ($1, $2);
			$u = "$tokdir/$u" unless $u eq '-';
			$l = "PIPE $u $q";
		}
		push @lines, $l;
	}
	return join("\n", @lines) . "\n";
}

# Run a script through the helper program on a new connection and return its
# output.
sub session
{
	my ($script, %params) = @_;
	my $connstr = $node->connstr('postgres');
	# a superuser cannot establish a context; use an ordinary login account
	$connstr .= " user=" . (defined $params{user} ? $params{user} : 'app');
	# session parameters have to be set before the connection: a context
	# freezes them
	$connstr .= " options='" . $params{options} . "'" if defined $params{options};

	my $in = script_input($script);
	my ($out, $err) = ('', '');
	IPC::Run::run([ 'identity_test', 'client', $connstr ],
		'<' => \$in, '>' => \$out, '2>' => \$err);
	$out =~ s/\r//g;
	return $out;
}

# An interactive helper session, for tests that change something between two
# steps on the same connection.
sub start_session
{
	my %s = (in => '', out => '', err => '');
	$s{h} = IPC::Run::start(
		[ 'identity_test', 'client',
		  $node->connstr('postgres') . ' user=app' ],
		'<' => \$s{in}, '>' => \$s{out}, '2>' => \$s{err});
	return \%s;
}

# Send a script and wait until the output matches $until.
sub step
{
	my ($s, $script, $until) = @_;
	$s->{in} .= script_input($script);
	$s->{h}->pump until $s->{out} =~ $until;
	$s->{out} =~ s/\r//g;
}

sub finish_session
{
	my ($s, $script) = @_;
	$s->{in} .= script_input($script) if defined $script;
	$s->{h}->finish;
	$s->{out} =~ s/\r//g;
	return $s->{out};
}

# safe_psql, with line ends normalized.
sub sql
{
	my $r = $node->safe_psql(@_);
	$r =~ s/\r//g;
	return $r;
}

# The text of token "name", for a conninfo keyword.
sub tok { return $tokens->{ $_[0] }; }

my $info = 'SELECT content_id, issuer, subject, roles, claims FROM pg_context_info()';
my $id_only = 'SELECT content_id FROM pg_context_info()';
my ($out, $stdout, $stderr, $ret, $log_offset);

###########################################################################
# Requirement: token expiry.  This runs first: the token is short-lived.
###########################################################################

# access_short expires 20 seconds after issue (SHORT_LIFETIME in the
# helper); the end user token outlives it, so the context ends with the
# access token.
my $wait = $issued_at + 20 - time() + 1;
if ($wait > 21)
{
	BAIL_OUT('the short-lived token was issued in the future');
}
if ($wait < 2)
{
	fail('the test ran too slowly to check expiry inside a transaction');
}
else
{
	$out = session(
		qq{
		SET access_short user
		SQL BEGIN
		SQL SELECT subject FROM pg_context_info()
		SLEEP $wait
		SQL SELECT subject FROM pg_context_info()
		SQL ROLLBACK
		SQL SELECT 1
	});
	like($out,
		qr/RES TUPLES 1\nROW wang\nSLEPT\nRES FATAL\nERR .*identity token has expired\n/,
		'a statement after the earliest exp in a transaction is refused');
	like($out,
		qr/identity token has expired\nRES COMMAND 0\nRES FATAL\nERR .*identity token has expired\n$/,
		'ROLLBACK still runs, and a new transaction with the expired token is refused'
	);
}

###########################################################################
# Requirement: tokens are submitted only through the protocol.
###########################################################################

($ret, $stdout, $stderr) =
  $node->psql('postgres', "SET identity_token = 'x'");
like($stderr, qr/unrecognized configuration parameter "identity_token"/,
	'SQL cannot set identity_token');

($ret, $stdout, $stderr) =
  $node->psql('postgres', "SELECT pg_set_identity('x')");
like($stderr, qr/function pg_set_identity\(unknown\) does not exist/,
	'there is no SQL function to set the identity');

# Two tokens submitted through the message: the transaction has a context.
$out = session(
	qq{
	SET access user
	SQL $info
});
like($out,
	qr/^SET 1\nRES TUPLES 1\nROW [0-9a-f]{32}\|https:\/\/idp\.example\.com\|wang\|\{analyst,op_agent\}\|/m,
	'two tokens give the transaction a context');

# An empty submission clears the sticky end user token.
$out = session(
	qq{
	SET - user
	SQL $id_only
	SET - -
	SQL $id_only
});
like($out, qr/RES TUPLES 1\n.*SET 1\nRES TUPLES 0\n$/s,
	'an empty submission clears the context');

# The libpq connection keywords send the message right after connecting.
$out = sql(
	'postgres', 'SELECT subject FROM pg_context_info()',
	connstr => $node->connstr('postgres')
	  . ' user=app identity_token='
	  . tok('access')
	  . ' end_user_token='
	  . tok('user'));
is($out, 'wang',
	'identity_token and end_user_token keywords establish a context');

###########################################################################
# Requirement: viewing the current context.
###########################################################################

$out = session(
	qq{
	SET - user
	SQL SELECT issuer, subject, roles, claims->>'region' FROM pg_context_info()
},
	user => 'regress_reader');
like($out,
	qr/RES TUPLES 1\nROW https:\/\/idp\.example\.com\|wang\|\{op_agent\}\|east\n/,
	'pg_context_info shows the context, also to a non-superuser');

$out = session(qq{
	SQL $info
});
like($out, qr/^CONN ok\nRES TUPLES 0\n$/,
	'no tokens: pg_context_info returns no row');

###########################################################################
# Requirement: end users and applications are not database objects.
###########################################################################

$out = session(
	qq{
	SET access user
	SQL SELECT count(*) FROM pg_roles WHERE rolname IN ('wang', 'crm')
	SQL SELECT count(*) FROM pg_data_roles WHERE drname IN ('wang', 'crm')
});
like($out, qr/RES TUPLES 1\nROW 0\nRES TUPLES 1\nROW 0\n$/,
	'establishing a context adds no role for the end user or the application');

###########################################################################
# Requirement: data roles cannot be used to log in.
###########################################################################

($ret, $stdout, $stderr) = $node->psql('postgres', 'SELECT 1',
	connstr => $node->connstr('postgres') . ' user=analyst');
isnt($ret, 0, 'cannot connect as a data role');
like($stderr, qr/role "analyst" does not exist/,
	'login as a data role reports a missing role');

###########################################################################
# Requirement: token validation; failures end the connection.
###########################################################################

my $bad_roles = qr/role claim "roles" is missing or not a non-empty string array/;
my %reject = (
	badsig => qr/token signature does not verify/,
	untrusted_iss =>
	  qr/issuer "https:\/\/untrusted\.example\.com" is not trusted/,
	expired => qr/token has expired/,
	no_iat => qr/token has no iat/,
	long_life => qr/token lifetime exceeds the limit/,
	aud_mismatch => qr/access token audience does not match/,
	aud_missing => qr/access token has no aud/,
	empty_roles => $bad_roles,
	no_roles => $bad_roles,
	roles_not_array => $bad_roles,
	unknown_role => qr/names data role "nosuchrole" which does not exist/,
	user_no_sub => qr/token has no "sub" claim/,);

foreach my $name (sort keys %reject)
{
	$log_offset = -s $node->logfile;
	my $set = $name eq 'user_no_sub' ? "SET - $name" : "SET $name -";
	$out = session(
		qq{
		$set
		SQL SELECT 1
	});
	like($out, qr/^SET 0\nERR .*$reject{$name}.*\nDEAD\n$/m,
		"token $name: rejected with the reason, connection ended");
	ok($node->log_contains($reject{$name}, $log_offset),
		"token $name: reason is logged");
}

# After a rejected token, a new connection without tokens works normally.
$out = session(qq{
	SQL SELECT 1
});
like($out, qr/^CONN ok\nRES TUPLES 1\nROW 1\n$/,
	'reconnecting without tokens works');

# A rejected token in a connection keyword fails the connection itself.
($ret, $stdout, $stderr) = $node->psql('postgres', 'SELECT 1',
	connstr => $node->connstr('postgres') . ' user=app identity_token=' . tok('badsig'));
isnt($ret, 0, 'a rejected token in identity_token fails the connection');
like($stderr, qr/token signature does not verify/,
	'a rejected token in identity_token: the reason is reported');

# The end user token's audience is not checked.
$out = session(
	qq{
	SET access user_aud_other
	SQL SELECT subject FROM pg_context_info()
});
like($out, qr/SET 1\nRES TUPLES 1\nROW wang\n$/,
	'end user token audience is not checked');

###########################################################################
# Requirement: effective token and enabled data roles.
###########################################################################

$out = session(
	qq{
	SET access user
	SQL SELECT roles FROM pg_context_info()
});
like($out, qr/ROW \{analyst,op_agent\}\n$/,
	'roles are the union of both tokens');

$out = session(
	qq{
	SET access_roles_other -
	SQL SELECT issuer, subject, roles FROM pg_context_info()
});
like($out, qr/ROW https:\/\/idp\.example\.com\|wang\|\{op_agent\}\n$/,
	'access token only: it is the effective token');

###########################################################################
# Requirement: context content.
###########################################################################

# Only the claims in the issuer's list: the access token also has aud,
# client_id, roles, iat and exp.
$out = session(
	qq{
	SET access -
	SQL SELECT claims FROM pg_context_info()
});
like($out, qr/ROW \{"sub": "wang", "region": "east"\}\n$/,
	'claims outside the issuer list are not part of the context');

# The application (access token iss and client_id) is part of the content:
# the same effective token with and without an access token gives different
# content IDs.
my ($with_app) = session(
	qq{
	SET access user
	SQL $id_only
}) =~ /ROW ([0-9a-f]{32})/;
my ($without_app) = session(
	qq{
	SET - user
	SQL $id_only
}) =~ /ROW ([0-9a-f]{32})/;
ok( defined $with_app && defined $without_app && $with_app ne $without_app,
	'the application is part of the context content');

###########################################################################
# Requirement: content ID.
###########################################################################

my ($id_access) = session(
	qq{
	SET access -
	SQL $id_only
}) =~ /ROW ([0-9a-f]{32})/;
ok(defined $id_access, 'a context has a content ID');

my ($id_reordered) = session(
	qq{
	SET access_reordered -
	SQL $id_only
}) =~ /ROW ([0-9a-f]{32})/;
is($id_reordered, $id_access, 'claim order does not change the content ID');

my ($id_other_roles) = session(
	qq{
	SET access_roles_other -
	SQL $id_only
}) =~ /ROW ([0-9a-f]{32})/;
isnt($id_other_roles, $id_access,
	'different roles give a different content ID');

$node->restart;
my ($id_after_restart) = session(
	qq{
	SET access -
	SQL $id_only
}) =~ /ROW ([0-9a-f]{32})/;
is($id_after_restart, $id_access, 'the content ID survives a restart');

###########################################################################
# Requirement: context content is append-only.
###########################################################################

my $rows_sql =
  "SELECT string_agg(oid::text || ':' || xmin::text, ',' ORDER BY oid) FROM pg_context WHERE ctxid = '$id_access'";
my $before = sql('postgres', $rows_sql);
$out = session(
	qq{
	SET access -
	SQL $id_only
	SQL $id_only
});
like($out, qr/ROW $id_access\nRES TUPLES 1\nROW $id_access\n$/,
	'the same content in two transactions has the same content ID');
my $after = sql('postgres', $rows_sql);
is($after, $before,
	'existing content rows are kept unchanged; the same content is not written again');

my $leak = sql('postgres',
	"SELECT count(*) FROM pg_context WHERE pg_context::text LIKE '%eyJ%'");
is($leak, '0', 'raw tokens are not stored');

###########################################################################
# Requirement: the context is bound to a transaction.
###########################################################################

$out = session(
	qq{
	SET access -
	SQL BEGIN
	SQL $id_only
	SQL COMMIT
	SQL SELECT count(*) FROM pg_context_info() WHERE false
	SQL $id_only
});
like($out,
	qr/RES COMMAND 0\nRES TUPLES 1\nROW $id_access\nRES COMMAND 0\nRES TUPLES 1\nROW 0\nRES TUPLES 1\nROW $id_access\n$/,
	'the context lasts for the transaction, and each new transaction has it again'
);

$out = session(
	qq{
	SET access user
	SQL DISCARD ALL
	SQL SELECT subject || ':' || array_to_string(roles, ',') FROM pg_context_info()
});
like($out, qr/RES COMMAND 0\nRES TUPLES 1\nROW wang:analyst\n$/,
	'DISCARD ALL drops the end user token and keeps the application credential');

$out = session(
	qq{
	SET - user
	SQL DISCARD ALL
	SQL $id_only
});
like($out, qr/RES COMMAND 0\nRES TUPLES 0\n$/,
	'DISCARD ALL clears a connection that only had an end user token');

$out = session(
	qq{
	SET access -
	SQL BEGIN
	SET access_roles_other -
	SQL $id_only
	SQL ROLLBACK
	SQL $id_only
});
like($out,
	qr/SET 0\nERR identity tokens cannot be changed inside a transaction block\nRES TUPLES 1\nROW $id_access\n/,
	'submitting tokens inside a transaction block is an error, and the transaction goes on'
);
like($out, qr/RES COMMAND 0\nRES TUPLES 1\nROW $id_access\n$/,
	'the context is unchanged after the refused submission');

###########################################################################
# Requirement: public key fetch and cache.  The key file is swapped below.
###########################################################################

# Cache hit: load k1 into the backend's cache, make the key source
# unavailable, then submit another k1 token on the same connection.
{
	my $s = start_session();
	step($s, qq{
		SET access -
		SQL SELECT 'loaded'
	}, qr/ROW loaded\n/);
	rename($jwks, "$jwks.away") or die "rename failed: $!";
	step($s, qq{
		SET access_reordered -
		SQL SELECT subject FROM pg_context_info()
	}, qr/ROW wang\n|DEAD\n/);
	like($s->{out}, qr/ROW loaded\nSET 1\nRES TUPLES 1\nROW wang\n$/,
		'cache hit: token accepted without fetching the key set');

	# A kid that is not cached needs a fetch, which fails.  The last read was
	# a moment ago, so wait out the retry interval first.
	$out = finish_session($s, qq{
		SQL SELECT pg_sleep(2)
		SET access_k2 -
		SQL SELECT 1
	});
	like($out, qr/SET 0\nERR .*could not read public key file.*\nDEAD\n$/,
		'fetch failure: the token is rejected');
	rename("$jwks.away", $jwks) or die "rename failed: $!";
}

# After a failed fetch, keys fetched earlier are not used: a k1 token needs
# the key source again.
rename($jwks, "$jwks.away") or die "rename failed: $!";
$out = session(qq{
	SET access -
	SQL SELECT 1
});
like($out, qr/SET 0\nERR .*could not read public key file.*\nDEAD\n$/,
	'while the key source is unavailable, a k1 token is rejected too');
rename("$jwks.away", $jwks) or die "rename failed: $!";

# A key set that does not contain the kid rejects the token.
$out = session(qq{
	SET access_k2 -
	SQL SELECT 1
});
like($out,
	qr/SET 0\nERR .*public key "k2" of issuer "https:\/\/idp\.example\.com" was not found.*\nDEAD\n$/,
	'kid missing from the key set: rejected');

# Key rotation: a miss fetches the key set again, which now has k2.
{
	my $s = start_session();
	step($s, qq{
		SET access -
		SQL SELECT 'loaded'
	}, qr/ROW loaded\n/);
	copy("$tokdir/jwks_k2.json", $jwks) or die "copy failed: $!";
	$out = finish_session($s, qq{
		SQL SELECT pg_sleep(2)
		SET access_k2 -
		SQL SELECT subject FROM pg_context_info()
	});
	like($out, qr/ROW loaded\nRES TUPLES 1\nROW \nSET 1\nRES TUPLES 1\nROW wang\n$/,
		'cache miss: the key set is fetched again and the token accepted');
	copy("$tokdir/jwks.json", $jwks) or die "copy failed: $!";
}

###########################################################################
# Requirement: removing an issuer rejects its tokens.
###########################################################################

{
	my $s = start_session();
	step($s, qq{
		SET access -
		SQL SELECT 'loaded'
	}, qr/ROW loaded\n/);
	$node->safe_psql('postgres',
		"SELECT pg_drop_trusted_issuer('https://idp.example.com')");
	$out = finish_session($s, qq{
		SET access -
		SQL SELECT 1
	});
	like($out,
		qr/ROW loaded\nSET 0\nERR .*issuer "https:\/\/idp\.example\.com" is not trusted.*\nDEAD\n$/,
		'after the issuer is removed, its token is rejected on a connection that cached its key'
	);
	$node->safe_psql(
		'postgres', qq{
		SELECT pg_create_trusted_issuer('https://idp.example.com',
			'file://$jwks_sql', 'aod', 'roles', 'sub', 3600,
			ARRAY['sub', 'region'], NULL, 300, true, true);
	});
}

###########################################################################
# Requirement: the context does not change authorization.
###########################################################################

$node->safe_psql(
	'postgres', q{
	CREATE TABLE id_dg (id int, region text, note text);
	INSERT INTO id_dg VALUES (1, 'east', 'n1'), (2, 'west', 'n2'), (3, 'east', NULL);
	GRANT SELECT ON id_dg TO app;
	CREATE DATA GRANT id_dg_east AS SELECT (id, region) ON id_dg
		WHERE (region = 'east') TO analyst;
	ALTER TABLE id_dg SET (data_grants_only = on);
	CREATE ROLE regress_none LOGIN;
	GRANT SELECT ON id_dg TO regress_none;
});

my $query = 'SELECT id, region, note FROM id_dg ORDER BY id';
my $plain = session(
	qq{
	SQL $query
},
	user => 'app');
my $with_tokens = session(
	qq{
	SET access user
	SQL $query
},
	user => 'app');
like($plain, qr/RES TUPLES 0\n$/,
	'without a context a governed table yields no rows');
like($with_tokens,
	qr/SET 1\nRES TUPLES 2\nROW 1\|east\|\nROW 3\|east\|\n$/,
	'the context decides rows and cells: only east rows, note masked');

# The context has analyst and op_agent; only analyst has a grant.
my $none_plain = session(
	qq{
	SQL $query
},
	user => 'regress_none');
my $none_ctx = session(
	qq{
	SET access_roles_other -
	SQL $query
},
	user => 'regress_none');
is($none_ctx, "CONN ok\nSET 1\nRES TUPLES 0\n",
	'a context whose roles have no grant sees nothing');

###########################################################################
# Requirement: plan cache.  Cached plans follow the identity context, and
# grant changes, within one session.
###########################################################################

$node->safe_psql(
	'postgres', q{
	CREATE FUNCTION id_dg_count() RETURNS bigint LANGUAGE plpgsql
	  AS $$ BEGIN RETURN (SELECT count(*) FROM id_dg); END $$;
});

{
	my $s = start_session();
	step($s, qq{
		SET access_roles_other -
		SQL PREPARE q AS SELECT id FROM id_dg ORDER BY id
		TXN user_li
		SQL EXECUTE q
		TXN user_li
		SQL SELECT id_dg_count()
		TXN user
		SQL EXECUTE q
		TXN user
		SQL SELECT id_dg_count()
		TXN user_li
		SQL EXECUTE q
		SQL SELECT 'step1'
	}, qr/ROW step1\n/);
	like($s->{out},
		qr/TXN 1\nRES TUPLES 2\nROW 1\nROW 3\nTXN 1\nRES TUPLES 1\nROW 2\nTXN 1\nRES TUPLES 0\nTXN 1\nRES TUPLES 1\nROW 0\nTXN 1\nRES TUPLES 2\nROW 1\nROW 3\n/,
		'prepared statements and PL/pgSQL plans follow the identity context');

	# a grant change made by another session invalidates the cached plan
	$node->safe_psql('postgres',
		"CREATE OR REPLACE DATA GRANT id_dg_east AS SELECT (id, region) ON id_dg TO analyst"
	);
	$out = finish_session($s, qq{
		TXN user_li
		SQL EXECUTE q
	});
	like($out, qr/ROW step1\nTXN 1\nRES TUPLES 3\nROW 1\nROW 2\nROW 3\n$/,
		'a cached plan follows a grant change');
	$node->safe_psql('postgres',
		"CREATE OR REPLACE DATA GRANT id_dg_east AS SELECT (id, region) ON id_dg WHERE (region = 'east') TO analyst"
	);
}

###########################################################################
# Parallel workers check privileges again when they start; they must skip
# the same relations as the leader.  regress_reader has no privilege on
# id_dg: only the context grants access.
###########################################################################

$out = session(
	qq{
	SET access -
	SQL SELECT count(*) FROM id_dg
},
	user => 'regress_reader',
	options => '-c debug_parallel_query=on');
like($out, qr/RES TUPLES 1\nROW 2\n$/,
	'parallel workers follow the context when checking privileges');

###########################################################################
# Requirement: tokens only through the protocol -- the libpq keywords also
# apply when psql reconnects with \connect (asynchronous connection).
###########################################################################

{
	my $uri =
		'postgresql:///postgres?host='
	  . $node->host
	  . '&port='
	  . $node->port
	  . '&user=app&identity_token='
	  . tok('access');
	($ret, $stdout, $stderr) = $node->psql('postgres',
		"\\c $uri\nSELECT subject FROM pg_context_info();");
	$stdout =~ s/\r//g;
	is($stdout, 'wang', '\connect with identity_token establishes a context');
}

###########################################################################
# Requirement: a key set has a lifetime, and the transition switches relax
# only a missing exp or aud.
###########################################################################

sub alter_issuer
{
	my ($ttl, $exp, $aud) = @_;
	$node->safe_psql(
		'postgres', qq{
		SELECT pg_alter_trusted_issuer('https://idp.example.com',
			'file://$jwks_sql', 'aod', 'roles', 'sub', 3600,
			ARRAY['sub', 'region'], NULL, $ttl, $exp, $aud)});
}

$out = session(qq{SET nbf_future -
SQL SELECT 1
});
like($out, qr/ERR .*token is not valid yet/,
	'nbf in the future: rejected');

$out = session(qq{SET nbf_near -
SQL SELECT 1
});
like($out, qr/ROW 1
$/, 'nbf within the sixty second tolerance: accepted');

$out = session(qq{SET aud_array -
SQL SELECT 1
});
like($out, qr/ROW 1
$/, 'an aud array with the expected audience: accepted');

alter_issuer(300, 'false', 'true');
$out = session(qq{SET no_exp -
SQL SELECT 1
});
like($out, qr/ROW 1
$/,
	'enforce_exp off: a token without exp is accepted');

alter_issuer(300, 'true', 'true');
$out = session(qq{SET no_exp -
SQL SELECT 1
});
like($out, qr/ERR .*token has no exp/,
	'enforce_exp on: a token without exp is rejected');

alter_issuer(300, 'true', 'false');
$out = session(qq{SET aud_missing -
SQL SELECT 1
});
like($out, qr/ROW 1
$/,
	'enforce_aud off: an access token without aud is accepted');
alter_issuer(300, 'true', 'true');

# A zero lifetime makes every use read the file, so a withdrawn key stops
# working without waiting for a kid miss.
alter_issuer(0, 'true', 'true');
copy("$tokdir/jwks_k2_only.json", $jwks) or die "copy failed: $!";
$out = session(qq{SET access -
SQL SELECT 1
});
like($out, qr/ERR .*public key "k1" of issuer .* was not found/,
	'a withdrawn key is refused once the set is stale');
$out = session(qq{SET access_k2 -
SQL SELECT 1
});
like($out, qr/ROW 1
$/, 'the key of the replaced file is accepted');
copy("$tokdir/jwks.json", $jwks) or die "copy failed: $!";
alter_issuer(300, 'true', 'true');

# An oversized file is refused before it is parsed.
open my $big, '>', $jwks or die "could not write $jwks: $!";
print $big 'x' x (1024 * 1024 + 1);
close $big;
$out = session(qq{SET access -
SQL SELECT 1
});
like($out, qr/ERR .*larger than 1048576/,
	'an oversized key file is refused');
copy("$tokdir/jwks.json", $jwks) or die "copy failed: $!";

unless ($windows_os)
{
	chmod 0666, $jwks or die "chmod failed: $!";
	$out = session(qq{SET access -
SQL SELECT 1
});
	like($out, qr/ERR .*writable by everyone/,
		'a key file writable by everyone is refused');
	chmod 0644, $jwks or die "chmod failed: $!";
}

###########################################################################
# Requirement: the application credential is fixed on the connection, end
# user tokens follow transactions, and a refused transaction-level token
# does not let work run under the application alone.
###########################################################################

my $who = q{SELECT subject || ':' || array_to_string(roles, ',') FROM pg_context_info()};

$out = session(qq{
	SET access -
	TXN user_li
	SQL $who
	SQL $who
});
like($out, qr/TXN 1\nRES TUPLES 1\nROW li:analyst\nRES TUPLES 1\nROW wang:analyst\n$/,
	'a transaction-level token travels with the statement and lasts one transaction');

$out = session(qq{
	SET access -
	TXN user_li
	SQL $who
	TXN user
	SQL $who
});
like($out, qr/ROW li:analyst\nTXN 1\nRES TUPLES 1\nROW wang:analyst,op_agent\n$/,
	'each transaction can carry a different end user');

$out = session(qq{
	SET access user
	TXN user_li
	SQL $who
	SQL $who
});
like($out, qr/ROW li:analyst\nRES TUPLES 1\nROW wang:analyst,op_agent\n$/,
	'after the transaction the sticky end user token applies again');

$out = session(qq{
	SET access -
	TXN user_li
	SQL BEGIN
	SQL $who
	SQL $who
	SQL COMMIT
	SQL $who
});
like($out,
	qr/RES COMMAND 0\nRES TUPLES 1\nROW li:analyst\nRES TUPLES 1\nROW li:analyst\nRES COMMAND 0\nRES TUPLES 1\nROW wang:analyst\n$/,
	'the token covers a whole transaction block');

$out = session(qq{
	SET access -
	TXN user_li
	SQL SELEC 1
	SQL $who
});
like($out, qr/ERR .*syntax error.*\nRES TUPLES 1\nROW wang:analyst\n$/,
	'a token is dropped with its transaction even if no statement ran');

$out = session(qq{
	SET access -
	PIPE user_li $who
});
like($out, qr/RES TUPLES 1\nROW li:analyst\n$/,
	'a transaction-level token works in pipeline mode');

# refusal: the connection stays, statements fail until a new token
$out = session(qq{
	SET access -
	TXN badsig
	SQL BEGIN
	SQL SELECT 1
	SQL ROLLBACK
	SQL SELECT 1
	TXN user_li
	SQL $who
});
like($out,
	qr/TXN 1\nRES FATAL\nERR .*transaction identity token was rejected: token signature does not verify\nRES FATAL\nERR .*transaction identity token was rejected.*\nRES COMMAND 0\nRES FATAL\nERR .*transaction identity token was rejected.*\nTXN 1\nRES TUPLES 1\nROW li:analyst\n$/,
	'a refused token fails every statement but ROLLBACK, until a new token');

$out = session(qq{
	SET access user
	TXN badsig
	SQL SELECT 1
	SQL DISCARD ALL
	SQL $who
});
like($out, qr/ERR .*was rejected.*\nRES COMMAND 0\nRES TUPLES 1\nROW wang:analyst\n$/,
	'DISCARD ALL clears the refusal and keeps the application');

$out = session(qq{
	SET access -
	TXN badsig
	SQL SELECT 1
	TXN -
	SQL $who
});
like($out, qr/ERR .*was rejected.*\nTXN 1\nRES TUPLES 1\nROW wang:analyst\n$/,
	'an empty transaction-level submission clears the refusal');

$out = session(qq{
	SET access -
	SQL BEGIN
	TXN user_li
	SQL SELECT 1
	SQL ROLLBACK
	SQL SELECT 1
});
like($out,
	qr/TXN 1\nRES FATAL\nERR .*cannot be submitted inside a transaction block\nRES COMMAND 0\nRES FATAL\nERR .*was rejected/,
	'a transaction-level token inside a transaction block is refused');

# the application: renewal, another application, no access token
$out = session(qq{
	SET access -
	SET access_renew -
	SQL $who
	SET access_report -
	SQL SELECT 1
});
like($out, qr/SET 1\nSET 1\nRES TUPLES 1\nROW wang:analyst\nSET 0\nERR .*cannot replace the credential of application "crm".*\nDEAD\n$/,
	'the same application may renew its credential, another one ends the connection');

$out = session(qq{
	SET access user
	SET - user_li
	SQL $who
	SET - -
	SQL $who
});
like($out, qr/SET 1\nRES TUPLES 1\nROW li:analyst\nSET 1\nRES TUPLES 1\nROW wang:analyst\n$/,
	'a submission without an access token keeps the application credential');

# the application claim applies to transaction-level tokens too
$node->safe_psql(
	'postgres', qq{
	SELECT pg_alter_trusted_issuer('https://idp.example.com',
		'file://$jwks_sql', 'aod', 'roles', 'sub', 3600,
		ARRAY['sub', 'region'], 'azp', 300, true, true)});
$out = session(qq{
	SET access -
	TXN user_azp_other
	SQL SELECT 1
	TXN user_li
	SQL $who
});
like($out, qr/ERR .*application claim "azp" does not match the access token\nTXN 1\nRES TUPLES 1\nROW li:analyst\n$/,
	'a transaction-level token of another application is refused, the connection stays');
$node->safe_psql(
	'postgres', qq{
	SELECT pg_alter_trusted_issuer('https://idp.example.com',
		'file://$jwks_sql', 'aod', 'roles', 'sub', 3600,
		ARRAY['sub', 'region'], NULL, 300, true, true)});

# the verified token cache does not outlive a withdrawn key
$node->safe_psql(
	'postgres', qq{
	SELECT pg_alter_trusted_issuer('https://idp.example.com',
		'file://$jwks_sql', 'aod', 'roles', 'sub', 3600,
		ARRAY['sub', 'region'], NULL, 0, true, true)});
{
	my $s = start_session();
	step($s, qq{
		SET access -
		TXN user_li
		SQL SELECT 'cached'
	}, qr/ROW cached\n/);
	copy("$tokdir/jwks_k2_only.json", $jwks) or die "copy failed: $!";
	$out = finish_session($s, qq{
		SQL SELECT pg_sleep(2)
		TXN user_li
		SQL $who
	});
	like($out, qr/ERR .*was rejected: public key "k1" of issuer .* was not found/,
		'a cached token is refused once its key is withdrawn');
	copy("$tokdir/jwks.json", $jwks) or die "copy failed: $!";
}
$node->safe_psql(
	'postgres', qq{
	SELECT pg_alter_trusted_issuer('https://idp.example.com',
		'file://$jwks_sql', 'aod', 'roles', 'sub', 3600,
		ARRAY['sub', 'region'], NULL, 300, true, true)});

# a key file older than jwks_ttl still serves two tokens verified in the
# same second (the access token and the end user token)
utime(time() - 3600, time() - 3600, $jwks) or die "utime failed: $!";
$out = session(qq{
	SET access user
	SQL $who
});
like($out, qr/SET 1\nRES TUPLES 1\nROW wang:analyst,op_agent\n$/,
	'an old, unchanged key file serves two tokens in the same second');

# a superuser cannot submit either kind of token
{
	my $su = sql('postgres', 'SELECT current_user');
	my $offset = -s $node->logfile;
	$out = session(qq{
	TXN user_li
	SQL SELECT 1
}, user => $su);
	# On Windows the error can be lost: the server exits with the query
	# still unread, and the socket is reset.  The server log has the reason.
	like($out,
		qr/TXN 1\nRES FATAL\nERR .*(cannot be used by a superuser|server closed the connection).*\nDEAD\n$/,
		'a superuser submitting a transaction-level token is disconnected');
	ok($node->log_contains('identity tokens cannot be used by a superuser', $offset),
		'the reason is a superuser submitting a token');
	$out = session(qq{
	SET access -
}, user => $su);
	like($out, qr/SET 0\nERR .*cannot be used by a superuser/,
		'a superuser submitting a connection-level token is disconnected');
}

###########################################################################
# Requirement: a context cannot open another database connection
###########################################################################

$node->safe_psql('postgres',
	'CREATE EXTENSION dblink; CREATE EXTENSION postgres_fdw;');
$node->safe_psql('postgres', sprintf(q{
	CREATE SERVER id_loop FOREIGN DATA WRAPPER postgres_fdw
	  OPTIONS (host '127.0.0.1', port '%d', dbname 'postgres');
	CREATE USER MAPPING FOR app SERVER id_loop OPTIONS (user 'app', password 'x');
	CREATE FOREIGN TABLE id_loop_t (id int) SERVER id_loop;
	GRANT SELECT ON id_loop_t TO app;
}, $node->port));

{
	# a password in the string satisfies dblink's own non-superuser check;
	# the connection is never made
	my $connstr = sprintf('host=127.0.0.1 port=%d dbname=postgres user=app password=x',
						  $node->port);

	$out = session(qq{
	SET access -
	SQL SELECT dblink_connect('$connstr')
});
	like($out,
		qr/ERR .*database connection cannot be established within an identity context/,
		'dblink cannot connect within a context');

	$out = session(qq{
	SET access -
	SQL SELECT count(*) FROM id_loop_t
});
	like($out,
		qr/ERR .*database connection cannot be established within an identity context/,
		'a foreign table cannot be read within a context');

	# without a context, server-side connections still work
	my $dbl = $node->safe_psql('postgres', qq{
	SELECT dblink_connect('$connstr');
	SELECT dblink_disconnect();
});
	$dbl =~ s/\r//g;
	is($dbl, "OK\nOK", 'dblink connects without a context');
}

$node->stop;
done_testing();
