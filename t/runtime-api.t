#!/usr/bin/env perl

# Runs plambda.pl against a mock of the Lambda Runtime API.

use strict;
use warnings;

use Cwd qw(abs_path);
use English qw(-no_match_vars);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use IO::Select;
use IO::Socket::INET;
use JSON::PP qw(decode_json);
use POSIX qw(WNOHANG);
use Test::More;

my $plambda = abs_path( dirname(__FILE__) . '/../bin/plambda.pl' );
my $dir     = tempdir( CLEANUP => 1 );

my @inc = map { abs_path($_) // () } grep { !ref } @INC;

# Lambda provides credentials like this, and users add their own secrets
my %SECRETS = (
  AWS_SECRET_ACCESS_KEY => 'test-secret-key',
  AWS_SESSION_TOKEN     => 'test-session-token',
  DB_PASSWORD           => 'test-password',
);

########################################################################
sub write_module {
########################################################################
  my ( $name, $code ) = @_;

  open my $fh, '>', "$dir/$name.pm"
    or die "could not write $name.pm: $OS_ERROR\n";

  print {$fh} "package $name;\nuse strict;\nuse warnings;\n$code\n1;\n";

  close $fh
    or die "could not write $name.pm: $OS_ERROR\n";

  return;
}

########################################################################
# Read one request, answer it, and return what was sent
########################################################################
sub answer_request {
########################################################################
  my ( $client, %args ) = @_;

  local $RS = "\r\n";

  my $request = <$client> // q{};
  my ( $method, $path ) = split /\s/xsm, $request;

  my $length = 0;

  while ( my $header = <$client> ) {
    chomp $header;
    last if !length $header;

    if ( $header =~ /\Acontent-length:\s*(\d+)/ixsm ) {
      $length = $1;
    }
  }

  my $body = q{};

  if ($length) {
    read $client, $body, $length;
  }

  my $status  = $args{status} // '202 Accepted';
  my $headers = q{};
  my $content = q{};

  if ( $path =~ /\/next\z/xsm && defined $args{event} ) {
    $status  = '200 OK';
    $headers = "Lambda-Runtime-Aws-Request-Id: id-1\r\n";
    $content = $args{event};
  }
  elsif ( $path =~ /\/next\z/xsm && $args{next_status} ) {
    $status = $args{next_status};
  }
  elsif ( $path =~ /\/response\z/xsm && $args{response_status} ) {
    $status = $args{response_status};
  }

  printf {$client} "HTTP/1.1 %s\r\n%sContent-Length: %d\r\nConnection: close\r\n\r\n%s", $status, $headers, length $content,
    $content;
  close $client;

  return { method => $method, path => $path, body => $body };
}

########################################################################
# Returns the exit status, STDERR and the requests that were received. An
# event is only sent once. The next time plambda.pl gets an error and exits.
########################################################################
sub run_plambda {
########################################################################
  my ( $module, %args ) = @_;

  my $server = IO::Socket::INET->new( LocalAddr => '127.0.0.1', Proto => 'tcp', Listen => 5 )
    or die "could not create server: $OS_ERROR\n";

  my $log = "$dir/stderr.log";
  my $pid = fork // die "fork failed: $OS_ERROR\n";

  if ( !$pid ) {
    delete @ENV{qw(LAMBDA_MODULE _HANDLER LOG_LEVEL http_proxy HTTP_PROXY all_proxy ALL_PROXY)};

    %ENV = ( %ENV, %SECRETS );

    $ENV{AWS_LAMBDA_RUNTIME_API} = sprintf '127.0.0.1:%s', $server->sockport;

    if ( defined $module ) {
      $ENV{LAMBDA_MODULE} = $module;
    }

    open STDERR, '>', $log
      or die "could not open $log: $OS_ERROR\n";

    exec $EXECUTABLE_NAME, ( map {"-I$_"} $dir, @inc ), $plambda
      or die "exec failed: $OS_ERROR\n";
  }

  my $select  = IO::Select->new($server);
  my $timeout = time + 30;
  my $exited  = 0;
  my $status;
  my @requests;

  while ( !$exited ) {
    if ( waitpid( $pid, WNOHANG ) == $pid ) {
      $status = $CHILD_ERROR >> 8;
      $exited = 1;
    }
    elsif ( time > $timeout ) {
      kill 'KILL', $pid;
      waitpid $pid, 0;
      die "plambda.pl did not exit\n";
    }

    while ( $select->can_read( $exited ? 0 : 0.1 ) ) {
      push @requests, answer_request( scalar $server->accept, %args );

      if ( defined $args{event} && $requests[-1]->{path} =~ /\/next\z/xsm ) {
        delete $args{event};
        $args{next_status} = '500 Error';
      }
    }
  }

  open my $fh, '<', $log
    or die "could not open $log: $OS_ERROR\n";

  my $stderr = do { local $RS = undef; <$fh> };
  close $fh;

  return ( $status, $stderr, @requests );
}

########################################################################
# Handler classes
########################################################################
my $parent = 'use parent qw(Amazon::Lambda::Runtime);';

write_module( Good      => $parent );
write_module( BadSyntax => 'my $x = ;' );
write_module( DieString => qq{$parent\nsub new { die "no database\\n"; }} );
write_module( DieObject => qq{$parent\nsub new { die bless {}, 'My::Error'; }} );
write_module( NoObject  => qq{$parent\nsub new { return; }} );
write_module( NoNew     => q{} );

my @INIT_ERRORS = (
  [ 'no LAMBDA_MODULE',             undef,       qr/no\sLAMBDA_MODULE/xsm ],
  [ 'module does not exist',        'Missing',   qr/locate\sMissing[.]pm/xsm ],
  [ 'nested module does not exist', 'My::Class', qr/locate\sMy\/Class[.]pm/xsm ],
  [ 'syntax error',                 'BadSyntax', qr/syntax\serror/xsm ],
  [ 'new() dies',                   'DieString', qr/\Ano\sdatabase$/xsm ],
  [ 'new() dies with an object',    'DieObject', qr/My::Error/xsm ],
  [ 'new() returns nothing',        'NoObject',  qr/did\snot\sreturn\san\sobject/xsm ],
  [ 'there is no new()',            'NoNew',     qr/locate\sobject\smethod\s"new"/xsm ],
);

########################################################################
foreach my $test (@INIT_ERRORS) {
########################################################################
  my ( $name, $module, $expected ) = @{$test};

  subtest "init error: $name" => sub {
    my ( $status, $stderr, @requests ) = run_plambda($module);

    is( $status, 1, 'exit status' );
    like( $stderr, qr/ERROR:\sCould\snot\sinitialize\sruntime/xsm, 'logged' );

    foreach my $var ( sort keys %SECRETS ) {
      unlike( $stderr, qr/\Q$SECRETS{$var}\E/xsm, "$var is not logged" );
    }

    is( scalar @requests, 1, 'one request' )
      or return;

    is( "$requests[0]->{method} $requests[0]->{path}", 'POST /2018-06-01/runtime/init/error', 'reported to Lambda' );

    my $error = decode_json( $requests[0]->{body} );

    is( $error->{errorType}, 'Runtime.InitError', 'error type' );
    like( $error->{errorMessage}, $expected, 'error message' );
  };
}

########################################################################
subtest 'the report fails' => sub {
########################################################################
  my ( $status, $stderr ) = run_plambda( 'DieString', status => '500 Error' );

  is( $status, 1, 'exit status' );
  like( $stderr, qr/no\sdatabase/xsm,                               'original error is logged' );
  like( $stderr, qr/Could\snot\sreport\sthe\serror\sto\sLambda/xsm, 'and so is the failure' );
};

########################################################################
subtest 'errors after initialization are not init errors' => sub {
########################################################################
  foreach my $module (qw(Good Good.pm)) {
    my ( $status, $stderr, @requests ) = run_plambda( $module, status => '500 Error' );

    isnt( $status, 0, "$module: exit status" );
    like( $stderr, qr/invoking\sGood[.]handler/xsm, 'handler was created' );
    is_deeply(
      [ map {"$_->{method} $_->{path}"} @requests ],
      ['GET /2018-06-01/runtime/invocation/next'],
      'only asked for an event'
    );
  }
};

########################################################################
# What a handler returns or throws, and what Lambda gets
########################################################################
write_module( Handler => <<"END_OF_CODE");
$parent
use utf8;
use JSON;

my %RESULT = (
  bytes      => sub { return encode_json( { name => 'é ☺' } ); },
  latin1     => sub { return to_json( { name => 'é' } ); },
  characters => sub { return to_json( { name => 'é ☺' } ); },
  echo       => sub {
    my ( \$self, \$event ) = \@_;
    \$self->get_logger->info("name is \$event->{name}");
    return JSON->new->utf8->canonical->encode( { name => \$event->{name}, length => length \$event->{name} } );
  },
  zero       => sub { return 0; },
  empty      => sub { return q{}; },
  nothing    => sub { return; },
  hash       => sub { return { name => 'x' }; },
  die        => sub { die "é ☺\\n"; },
  die_hash   => sub { die { code => 1 }; },
  die_object => sub { die bless { text => 'é ☺' }, 'My::Exception'; },
  die_opaque => sub { die bless {}, 'My::Opaque'; },
);

sub handler { my ( \$self, \$event ) = \@_; return \$RESULT{ \$event->{test} }->( \$self, \$event ); }

sub My::Exception::message { return \$_[0]->{text}; }
END_OF_CODE

########################################################################
sub invoke {
########################################################################
  my ( $test, %args ) = @_;

  my ( $status, $stderr, @requests ) = run_plambda( 'Handler', event => qq({"test":"$test"}), %args );

  my @sent = grep { $_->{method} eq 'POST' } @requests;

  foreach my $request (@sent) {
    $request->{path} =~ s/\A.*\/id-1\///xsm;
  }

  # it asked for another event, so it survived
  is( ( scalar grep { $_->{method} eq 'GET' } @requests ), 2, "$test: ready for the next event" );

  return ( $stderr, @sent );
}

########################################################################
subtest 'responses' => sub {
########################################################################
  my %expected = (
    bytes      => qq({"name":"\xc3\xa9 \xe2\x98\xba"}),
    latin1     => qq({"name":"\xc3\xa9"}),
    characters => qq({"name":"\xc3\xa9 \xe2\x98\xba"}),
    zero       => '0',
    empty      => q{},
  );

  foreach my $test ( sort keys %expected ) {
    my ( undef, @sent ) = invoke($test);
    is_deeply( \@sent, [ { method => 'POST', path => 'response', body => $expected{$test} } ], $test );
  }

  my ( undef, @sent ) = invoke('nothing');
  is_deeply( \@sent, [], 'nothing is sent for undef' );
};

########################################################################
subtest 'errors' => sub {
########################################################################
  my %expected = (
    die        => [ Exception                 => qr/\A\x{e9}\s\x{263a}$/xsm ],
    die_hash   => [ Exception                 => qr/\A[{]"code":1[}]\z/xsm ],
    die_object => [ Exception                 => qr/\A\x{e9}\s\x{263a}\z/xsm ],
    die_opaque => [ Exception                 => qr/\AMy::Opaque=HASH/xsm ],
    hash       => [ 'Runtime.InvalidResponse' => qr/returned\sa\sreference\s[(]HASH[)]/xsm ],
  );

  foreach my $test ( sort keys %expected ) {
    my ( $stderr, @sent )    = invoke($test);
    my ( $type,   $message ) = @{ $expected{$test} };

    is_deeply( [ map { $_->{path} } @sent ], ['error'], "$test: one error" )
      or next;

    my $error = decode_json( $sent[0]->{body} );
    is( $error->{errorType}, $type, "$test: type" );
    like( $error->{errorMessage}, $message, "$test: message" );
  }
};

########################################################################
subtest 'text in an event' => sub {
########################################################################
  my $json = qq({"test":"echo","name":"\xc3\xa9 \xe2\x98\xba"});

  my ( $stderr, @sent ) = invoke( 'echo', event => $json );

  is( $sent[0]->{body}, qq({"length":3,"name":"\xc3\xa9 \xe2\x98\xba"}), 'is characters, and makes a round trip' );
  like( $stderr, qr/name\sis\s\xc3\xa9\s\xe2\x98\xba$/xsm, 'is logged as UTF-8' );
  unlike( $stderr, qr/Wide\scharacter/xsm, 'without a warning' );
};

########################################################################
subtest 'response is not accepted' => sub {
########################################################################
  my ( $stderr, @sent ) = invoke( 'bytes', response_status => '413 Too Large' );

  is_deeply( [ map { $_->{path} } @sent ], [qw(response error)], 'an error is reported' );
  is( decode_json( $sent[-1]->{body} )->{errorType}, 'Runtime.ResponseError', 'error type' );
  like( $stderr, qr/could\snot\ssend\sthe\sresponse:\s413\sToo\sLarge/xsm, 'and the reason is logged' );
};

########################################################################
subtest 'init errors can be objects and have any character' => sub {
########################################################################
  write_module( DieMessage =>
      qq{$parent\nuse utf8;\nsub new { shift->SUPER::new; die bless {}, 'My::E'; }\nsub My::E::message { return '☺'; }} );

  my ( $status, $stderr, @requests ) = run_plambda('DieMessage');

  is( $status,                                             1,          'exit status' );
  is( decode_json( $requests[0]->{body} )->{errorMessage}, "\x{263a}", 'reported to Lambda' );
  like( $stderr, qr/\xe2\x98\xba/xsm, 'logged' );
  unlike( $stderr, qr/Wide\scharacter/xsm, 'without a warning' );
};

done_testing;

1;
