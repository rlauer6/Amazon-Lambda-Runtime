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
use MIME::Base64 qw(decode_base64);
use JSON::PP qw(decode_json);
use POSIX qw(WNOHANG);
use Socket qw(SOL_SOCKET SO_LINGER);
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

  my $length  = 0;
  my $chunked = 0;
  my $trailer;
  my $content_type;

  while ( my $header = <$client> ) {
    chomp $header;
    last if !length $header;

    if ( $header =~ /\Acontent-length:\s*(\d+)/ixsm ) {
      $length = $1;
    }
    elsif ( $header =~ /\Atransfer-encoding:\s*chunked/ixsm ) {
      $chunked = 1;
    }
    elsif ( $header =~ /\Atrailer:\s*(.*)/ixsm ) {
      $trailer = $1;
    }
    elsif ( $header =~ /\Acontent-type:\s*(.*)/ixsm ) {
      $content_type = $1;
    }
  }

  my $body = q{};

  if ($length) {
    read $client, $body, $length;
  }

  my %received = ( method => $method, path => $path );

  if ($chunked) {
    if ( $args{drop} ) {
      setsockopt $client, SOL_SOCKET, SO_LINGER, pack 'ii', 1, 0;  # like a crash
      close $client;
      return \%received;
    }

    ( $body, $received{trailers} ) = read_chunks($client);
    $received{trailer}      = $trailer;
    $received{content_type} = $content_type;
  }

  $received{body} = $body;

  if ( $args{delay} && $path =~ /\/$args{delay}\z/xsm ) {
    sleep 3;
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

  return \%received;
}

########################################################################
# Returns the body and the trailers
########################################################################
sub read_chunks {
########################################################################
  my ($client) = @_;

  my $body = q{};

  while ( my $size = <$client> ) {
    chomp $size;
    last if !hex $size;

    read $client, my $chunk, hex $size;
    $body .= $chunk;

    my $end = <$client>;
    die "invalid chunk\n"
      if $end ne "\r\n";
  }

  my %trailers;

  while ( my $line = <$client> ) {
    chomp $line;
    last if !length $line;

    my ( $name, $value ) = split /:\s*/xsm, $line, 2;
    $trailers{$name} = $value;
  }

  return ( $body, \%trailers );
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
    delete @ENV{qw(LAMBDA_MODULE _HANDLER LOG_LEVEL http_proxy HTTP_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY)};

    %ENV = ( %ENV, %SECRETS, %{ $args{env} // {} } );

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

my $INIT_ERROR = 'Could not initialize the function. See its log.';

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

    my ($reason) = $stderr =~ /initialize\sruntime\n(.*)\z/xsm;
    like( $reason, $expected, 'with the reason' );

    foreach my $var ( sort keys %SECRETS ) {
      unlike( $stderr, qr/\Q$SECRETS{$var}\E/xsm, "$var is not logged" );
    }

    is( scalar @requests, 1, 'one request' )
      or return;

    is( "$requests[0]->{method} $requests[0]->{path}", 'POST /2018-06-01/runtime/init/error', 'reported to Lambda' );

    my $error = decode_json( $requests[0]->{body} );

    is( $error->{errorType},    'Runtime.InitError', 'error type' );
    is( $error->{errorMessage}, $INIT_ERROR,         'the reason is not sent' );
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

my %STREAM = (
  stream             => sub { \$_[0]->write('one,'); \$_[0]->write( encode_json( ['☺'] ) ); },
  stream_binary      => sub { \$_[0]->write("\\x{ff}\\x{00}\\r\\n\\x{e9}"); },
  stream_empty       => sub { \$_[0]->write(\$_) for 'a', q{}, undef, 'b'; },
  stream_nothing     => sub { return; },
  stream_die_first   => sub { die "early ☺\\n"; },
  stream_die         => sub { \$_[0]->write('partial'); die "late ☺\\n"; },
  stream_die_closed  => sub { \$_[0]->write('all'); \$_[0]->close; die "too late\\n"; },
  stream_wide        => sub { \$_[0]->write('☺'); },
  stream_wide_second => sub { \$_[0]->write('partial'); \$_[0]->write('☺'); },
  stream_large       => sub { for ( 1 .. 200 ) { \$_[0]->write( 'x' x 100_000 ); } },
  stream_ignore      => sub { for ( 1 .. 200 ) { eval { \$_[0]->write( 'x' x 100_000 ); }; } },
);

my %HTML = ( headers => { 'Content-Type' => 'text/html', 'X-Number' => 1 } );

%STREAM = (
  %STREAM,
  http          => sub { \$_[0]->http_response( status => 201, %HTML, cookies => [ 'a=1', 'b=2' ] ); \$_[0]->write('<p>'); \$_[0]->write('hi'); },
  http_defaults => sub { \$_[0]->http_response; \$_[0]->write('x'); },
  http_no_body  => sub { \$_[0]->http_response( status => 302, headers => { Location => '/' } ); },
  http_twice    => sub { \$_[0]->http_response(%HTML); \$_[0]->http_response( status => 404 ); \$_[0]->write('x'); },
  http_die      => sub { \$_[0]->http_response(%HTML); die "oops\\n"; },
  http_die_late => sub { \$_[0]->http_response(%HTML); \$_[0]->write('x'); die "oops\\n"; },
  http_late     => sub { \$_[0]->write('x'); \$_[0]->http_response(%HTML); },
  http_unknown  => sub { \$_[0]->http_response( header => {} ); },
  http_status   => sub { \$_[0]->http_response( status => '200 OK' ); },
  http_headers  => sub { \$_[0]->http_response( headers => { a => [1] } ); },
  http_cookies  => sub { \$_[0]->http_response( cookies => 'a=1' ); },
  http_large    => sub { \$_[0]->http_response( headers => { a => 'x' x 16_384 } ); },
);

foreach my \$name ( keys %STREAM ) {
  \$RESULT{\$name} = sub { return \$STREAM{\$name}; };
}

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
subtest 'streams' => sub {
########################################################################
  my %expected = (
    stream         => qq(one,["\xe2\x98\xba"]),
    stream_binary  => "\xff\x00\r\n\xe9",
    stream_empty   => 'ab',
    stream_nothing => q{},
    stream_large   => 'x' x 20_000_000,
  );

  foreach my $test ( sort keys %expected ) {
    my ( $stderr, @sent ) = invoke($test);

    is_deeply( [ map { $_->{path} } @sent ], ['response'], "$test: one response" )
      or next;

    ok( $sent[0]->{body} eq $expected{$test}, "$test: body" );
    is_deeply( $sent[0]->{trailers}, {}, "$test: no error" );
    unlike( $stderr, qr/streaming\serror|the\sstream/xsm, "$test: nothing is logged" );
  }
};

########################################################################
subtest 'streaming error before anything is sent' => sub {
########################################################################
  my %expected = (
    stream_die_first => qr/\Aearly\s\x{263a}$/xsm,
    stream_wide      => qr/\Awrite[(][)]\sneeds\sbytes/xsm,
  );

  foreach my $test ( sort keys %expected ) {
    my ( undef, @sent ) = invoke($test);

    is_deeply( [ map { $_->{path} } @sent ], ['error'], "$test: is an invocation error" )
      or next;

    like( decode_json( $sent[0]->{body} )->{errorMessage}, $expected{$test}, "$test: message" );
  }
};

########################################################################
subtest 'streaming error after something is sent' => sub {
########################################################################
  my ( $type, $body ) = map {"Lambda-Runtime-Function-Error-$_"} qw(Type Body);

  my %expected = (
    stream_die         => qr/\Alate\s\x{263a}$/xsm,
    stream_wide_second => qr/\Awrite[(][)]\sneeds\sbytes/xsm,
  );

  foreach my $test ( sort keys %expected ) {
    my ( $stderr, @sent ) = invoke($test);

    is_deeply( [ map { $_->{path} } @sent ], ['response'], "$test: one response" )
      or next;

    is( $sent[0]->{body},              'partial',      "$test: body" );
    is( $sent[0]->{trailer},           "$type, $body", "$test: trailers are declared" );
    is( $sent[0]->{trailers}->{$type}, 'Exception',    "$test: type" );
    like( decode_json( decode_base64( $sent[0]->{trailers}->{$body} ) )->{errorMessage}, $expected{$test}, "$test: message" );
    like( $stderr, qr/streaming\serror/xsm,                                                                "$test: is logged" );
  }

  my ( $stderr, @sent ) = invoke('stream_die_closed');

  is_deeply( [ @{ $sent[0] }{qw(body trailers)} ], [ 'all', {} ], 'after close: the response was complete' );
  is( scalar @sent, 1, 'after close: nothing else is sent' );
  like( $stderr, qr/streaming\serror:\stoo\slate/xsm, 'after close: is logged' );
};

########################################################################
subtest 'HTTP clients do not get exceptions' => sub {
########################################################################
  my %events = (
    'function URL' => '"requestContext":{"http":{"path":"/"}}',
    'API Gateway'  => '"httpMethod":"GET","requestContext":{"apiId":"x"}',
  );

  my $private = 'Internal Server Error, request_id=id-1';

  foreach my $name ( sort keys %events ) {
    my $http = sub {
      my ($test) = @_;
      return invoke( $test, event => qq({"test":"$test",$events{$name}}) );
    };

    foreach my $test (qw(stream_die_first stream_wide http_die)) {
      my ( $stderr, @sent ) = $http->($test);

      is_deeply( [ map { $_->{path} } @sent ], ['response'], "$name, $test: one response" )
        or next;

      my ( $json, $body ) = split /\0{8}/xsm, $sent[0]->{body}, 2;

      is( decode_json($json)->{statusCode}, 500, "$name, $test: status" );
      is_deeply( decode_json($body),   { error => '500 Internal Server Error', request_id => 'id-1' }, "$name, $test: body" );
      is_deeply( $sent[0]->{trailers}, {}, "$name, $test: no trailers" );
      like( $stderr, qr/request_id=id-1\sstreaming\serror:\s\w/xsm, "$name, $test: is logged" );
    }

    my ( undef, $late ) = $http->('stream_die');
    my $trailer = decode_json( decode_base64( $late->{trailers}->{'Lambda-Runtime-Function-Error-Body'} ) );
    is( $trailer->{errorMessage}, $private, "$name: trailers" );

    my ( $stderr, $error ) = $http->('die');
    is( $error->{path},                                'error',  "$name: not a stream" );
    is( decode_json( $error->{body} )->{errorMessage}, $private, "$name: not a stream, message" );
    like( $stderr, qr/request_id=id-1\s\xc3\xa9/xsm, "$name: not a stream, is logged" );
  }

  # an ALB can't use a stream
  my ( undef, $alb )
    = invoke( 'stream_die_first', event => '{"test":"stream_die_first","httpMethod":"GET","requestContext":{"elb":{}}}' );
  is( $alb->{path}, 'error', 'ALB' );
};

########################################################################
subtest 'HTTP status and headers of a stream' => sub {
########################################################################
  my $html = { 'Content-Type' => 'text/html', 'X-Number' => '1' };

  my %expected = (
    http          => [ { statusCode => 201, headers => $html,               cookies => [ 'a=1', 'b=2' ] }, '<p>hi' ],
    http_defaults => [ { statusCode => 200, headers => {},                  cookies => [] },               'x' ],
    http_no_body  => [ { statusCode => 302, headers => { Location => '/' }, cookies => [] },               q{} ],
    http_twice    => [ { statusCode => 404, headers => {},                  cookies => [] },               'x' ],
    http_die_late => [ { statusCode => 200, headers => $html,               cookies => [] },               'x' ],
  );

  foreach my $test ( sort keys %expected ) {
    my ( undef, @sent ) = invoke($test);

    is_deeply( [ map { $_->{path} } @sent ], ['response'], "$test: one response" )
      or next;

    my ( $json, $body ) = split /\0{8}/xsm, $sent[0]->{body}, 2;

    is( $sent[0]->{content_type}, 'application/vnd.awslambda.http-integration-response', "$test: content type" );
    is_deeply( [ decode_json($json), $body ], $expected{$test}, "$test: response" );
    is( scalar keys %{ $sent[0]->{trailers} }, $test eq 'http_die_late' ? 2 : 0, "$test: trailers" );
  }

  my ( undef, @sent ) = invoke('stream');
  is( $sent[0]->{content_type}, 'application/octet-stream', 'content type if it is not used' );

  my %errors = (
    http_die     => qr/\Aoops$/xsm,
    http_unknown => qr/unknown\soption:\sheader\s/xsm,
    http_status  => qr/status\smust\sbe/xsm,
    http_headers => qr/headers\smust\sbe/xsm,
    http_cookies => qr/cookies\smust\sbe/xsm,
    http_large   => qr/too\slarge/xsm,
  );

  foreach my $test ( sort keys %errors ) {
    ( undef, @sent ) = invoke($test);

    is_deeply( [ map { $_->{path} } @sent ], ['error'], "$test: is an invocation error" )
      or next;

    like( decode_json( $sent[0]->{body} )->{errorMessage}, $errors{$test}, "$test: message" );
  }

  my ( $stderr, $late ) = invoke('http_late');
  is( $late->{body}, 'x', 'after a write: nothing is added to the body' );
  like( $stderr, qr/must\sbe\scalled\sbefore\swrite/xsm, 'after a write: is an error' );
};

########################################################################
subtest 'stream is not accepted' => sub {
########################################################################
  foreach my $test (qw(stream_large stream_ignore)) {
    my ( $stderr, @sent ) = invoke( $test, drop => 1 );
    like( $stderr, qr/could\snot\swrite\sto\sthe\sstream/xsm, "$test: connection is lost" );
  }

  my ($stderr) = invoke( 'stream', response_status => '500 Error' );
  like( $stderr, qr/stream\swas\snot\saccepted:\s500\sError/xsm, 'reason is logged' );
};

########################################################################
subtest 'response is not accepted' => sub {
########################################################################
  my ( $stderr, @sent ) = invoke( 'bytes', response_status => '500 Error' );

  is_deeply( [ map { $_->{path} } @sent ], [qw(response error)], 'an error is reported' );
  is( decode_json( $sent[-1]->{body} )->{errorType}, 'Runtime.ResponseError', 'error type' );
  like( $stderr, qr/could\snot\ssend\sthe\sresponse:\s500\sError/xsm, 'and the reason is logged' );

  # Lambda tells the caller, and refuses another error
  ( $stderr, @sent ) = invoke( 'bytes', response_status => '413 Too Large' );

  is_deeply( [ map { $_->{path} } @sent ], [qw(response)], 'too large: no other report' );
  like( $stderr, qr/could\snot\ssend\sthe\sresponse:\s413\sToo\sLarge/xsm, 'too large: the reason is logged' );
};

########################################################################
subtest 'init errors can be objects and have any character' => sub {
########################################################################
  write_module( DieMessage =>
      qq{$parent\nuse utf8;\nsub new { shift->SUPER::new; die bless {}, 'My::E'; }\nsub My::E::message { return '☺'; }} );

  my ( $status, $stderr, @requests ) = run_plambda('DieMessage');

  is( $status,                                             1,           'exit status' );
  is( decode_json( $requests[0]->{body} )->{errorMessage}, $INIT_ERROR, 'reported to Lambda' );
  like( $stderr, qr/\xe2\x98\xba/xsm, 'logged' );
  unlike( $stderr, qr/Wide\scharacter/xsm, 'without a warning' );
};

########################################################################
subtest 'events are only logged for debug' => sub {
########################################################################
  my $event = '{"test":"zero","Records":[{"eventSource":"aws:sqs","body":"private"}]}';

  my ($stderr) = invoke( 'zero', event => $event );
  unlike( $stderr, qr/private/xsm, 'info: event is not logged' );
  like( $stderr, qr/request_id=id-1\ssource=aws:sqs$/xsm, 'info: request id and source' );

  ($stderr) = invoke('zero');
  like( $stderr, qr/request_id=id-1\ssource=unknown$/xsm, 'info: other events' );

  my @sent;
  ( $stderr, @sent ) = invoke( 'zero', event => '{"test":"zero","Records":"not ours"}' );
  is( $sent[0]->{path}, 'response', 'any event is passed to the handler' );

  ($stderr) = invoke( 'zero', event => $event, env => { LOG_LEVEL => 'debug' } );
  like( $stderr, qr/private/xsm, 'debug: event is logged' );
};

########################################################################
subtest 'proxies are not used' => sub {
########################################################################
  foreach my $var (qw(http_proxy HTTP_PROXY all_proxy)) {

    # nothing is listening there
    my ( undef, @sent ) = invoke( 'zero', env => { $var => 'http://127.0.0.1:1' } );

    is_deeply( [ map { $_->{path} } @sent ], ['response'], $var );
  }
};

########################################################################
subtest 'timeout' => sub {
########################################################################
  write_module( Impatient => qq{use parent qw(Handler);\nsub new { return shift->SUPER::new( timeout => 1 ); }} );

  my $event = '{"test":"zero"}';

  my ( $status, $stderr, @requests ) = run_plambda( 'Impatient', event => $event, delay => 'next' );

  is_deeply( [ map { $_->{path} =~ /([^\/]+)\z/xsm } @requests ],
    [qw(next response next)], 'waits longer than the timeout for an event' );
  like( $stderr, qr/could\snot\sread\sthe\snext\sevent:\s500\sError/xsm, 'an error is logged' );

  ( $status, $stderr, @requests ) = run_plambda( 'Impatient', event => $event, delay => 'response' );

  like( $stderr, qr/could\snot\ssend\sthe\sresponse:\s599/xsm, 'but not to send a response' );
};

done_testing;

1;
