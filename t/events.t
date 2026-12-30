#!/usr/bin/env perl

# Strings in an event are characters. Strings in a response are UTF-8.

use strict;
use warnings;

use JSON::PP;
use Log::Log4perl qw(:easy);
use MIME::Base64 qw(encode_base64);
use Test::More;

use Amazon::Lambda::Runtime::Context;
use Amazon::Lambda::Runtime::Event;

########################################################################
# Each handler saves what it was given
########################################################################
my @RECEIVED;

{
  no strict 'refs'; ## no critic

  my %METHODS = ( SQS => 'on_message', SNS => 'on_notification', S3 => 'on_s3_event', ALB => 'on_request' );

  foreach my $class ( keys %METHODS ) {
    @{"My::${class}::ISA"} = ("Amazon::Lambda::Runtime::Event::$class");

    *{"My::${class}::$METHODS{$class}"} = sub {
      my ( $self, @args ) = @_;

      push @RECEIVED, \@args;

      return $class eq 'ALB' ? encode_json( $self->_alb_response( 200, $args[2] ) ) : undef;
    };
  }
}

# debug, because an error in a message that is not logged is not found
my $appender = Log::Log4perl::Appender->new( 'Log::Log4perl::Appender::String', name => 'log' );
$appender->layout( Log::Log4perl::Layout::PatternLayout->new('%m%n') );

my $logger = Log::Log4perl->get_logger;
$logger->level($DEBUG);
$logger->add_appender($appender);

########################################################################
sub process {
########################################################################
  my ( $class, $event ) = @_;

  @RECEIVED = ();

  return "My::$class"->new( event => $event, logger => $logger )->process;
}

my $text = "\x{e9} \x{263a}";
my $json = JSON::PP->new->encode( { name => $text } );  # characters, like the strings in an event

########################################################################
subtest 'SQS' => sub {
########################################################################
  my $envelope = JSON::PP->new->encode( { Type => 'Notification', Message => $json } );

  my @tests = (
    [ 'JSON',                   $json,                                       { name => $text } ],
    [ 'SNS envelope',           $envelope,                                   { name => $text } ],
    [ 'text',                   $text,                                       $text ],
    [ 'array',                  '[1,2]',                                     [ 1, 2 ] ],
    [ 'number',                 '1.0',                                       '1.0' ],
    [ 'string',                 '"text"',                                    '"text"' ],
    [ 'true',                   'true',                                      'true' ],
    [ 'null',                   'null',                                      'null' ],
    [ 'text of an SNS message', '{"Type":"Notification","Message":"hello"}', 'hello' ],
  );

  foreach my $test (@tests) {
    my ( $name, $body, $expected ) = @{$test};
    process( SQS => { Records => [ { body => $body } ] } );
    is_deeply( $RECEIVED[0]->[0], $expected, $name );
  }

  is( process( SQS => { Records => [ { body => '{"Event":"s3:TestEvent"}' } ] } ), '{"status":"ok"}', 's3:TestEvent' );
  is( scalar @RECEIVED,                                                            0,                 'is ignored' );
};

########################################################################
subtest 'SNS' => sub {
########################################################################
  foreach my $test ( [ $json, { name => $text } ], [ $text, $text ] ) {
    process( SNS => { Records => [ { Sns => { Message => $test->[0] } } ] } );
    is_deeply( $RECEIVED[0]->[0], $test->[1], ref $test->[1] ? 'JSON' : 'text' );
  }
};

########################################################################
subtest 'S3 event from SNS' => sub {
########################################################################
  my $record  = { eventName => 'ObjectCreated:Put', s3 => { bucket => { name => $text } } };
  my $message = JSON::PP->new->encode( { Records => [$record] } );

  process( S3 => { Records => [ { EventSource => 'aws:sns', Sns => { Message => $message } } ] } );
  is_deeply( $RECEIVED[0]->[0], $record, 'record' );

  is( process( S3 => { Records => [ { EventSource => 'aws:sns', Sns => { Message => '[1]' } } ] } ),
    '{"status":"ok"}', 'not an S3 event' );
};

########################################################################
subtest 'ALB' => sub {
########################################################################
  my $form     = 'first+name=%C3%A9+%E2%98%BA&plus=1%2B1&empty=&flag';
  my $expected = { 'first name' => $text, plus => '1+1', empty => q{}, flag => q{} };

  foreach my $base64 ( 0, 1 ) {
    my $response
      = process(
      ALB => { httpMethod => 'POST', path => '/', isBase64Encoded => $base64, body => $base64 ? encode_base64($form) : $form }
      );

    is_deeply( $RECEIVED[0]->[2], $expected, $base64 ? 'base64 parameters' : 'parameters' );

    # what the client gets: the body of the response, as UTF-8
    my $body = decode_json($response)->{body};
    is_deeply( JSON::PP->new->decode($body), $expected, 'response is encoded once' );
  }

  process( ALB => { body => "name=$text" } );
  is( $RECEIVED[0]->[2]->{name}, $text, 'characters that are not escaped' );

  my $alb = My::ALB->new( event => {}, logger => $logger );

  foreach my $body ( $text, "\xc3\xa9 \xe2\x98\xba" ) {
    is( $alb->_alb_response( 200, $body )->{body}, $text, 'string body: bytes or characters' );
  }
};

########################################################################
subtest 'ALB errors are private' => sub {
########################################################################
  no warnings qw(once redefine); ## no critic

  local *My::ALB::on_request = sub { die "no access for db_user\n"; };

  my $context = Amazon::Lambda::Runtime::Context->new( { headers => { 'lambda-runtime-aws-request-id' => 'id-1' } } );

  foreach my $test ( [ $context, { request_id => 'id-1' } ], [ undef, {} ] ) {
    my $response = decode_json( My::ALB->new( event => {}, logger => $logger, context => $test->[0] )->process );

    is( $response->{statusCode}, 500, 'status' );
    is_deeply(
      decode_json( $response->{body} ),
      { error => '500 Internal Server Error', %{ $test->[1] } },
      $test->[0] ? 'client only gets the request id' : 'there may be no context'
    );
  }

  like( $appender->string, qr/request_id=id-1\son_request\sfailed:\sno\saccess\sfor\sdb_user/xsm, 'error is logged' );
};

done_testing;

1;
