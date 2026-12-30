#!/usr/bin/env perl

use strict;
use warnings;

use Test::More;

use Amazon::Lambda::Runtime::Context;

local %ENV = (
  %ENV,
  AWS_LAMBDA_FUNCTION_NAME        => 'my-function',
  AWS_LAMBDA_FUNCTION_VERSION     => '7',
  AWS_LAMBDA_FUNCTION_MEMORY_SIZE => '128',
  AWS_LAMBDA_LOG_GROUP_NAME       => '/aws/lambda/my-function',
  AWS_LAMBDA_LOG_STREAM_NAME      => 'stream',
);

########################################################################
sub context {
########################################################################
  my ($deadline) = @_;

  return Amazon::Lambda::Runtime::Context->new(
    { headers => {
        'lambda-runtime-aws-request-id'       => 'id-1',
        'lambda-runtime-invoked-function-arn' => 'arn:aws:lambda:us-east-1:123456789012:function:my-function',
        'lambda-runtime-client-context'       => qq({"name":"\xe2\x98\xba"}),
        'lambda-runtime-deadline-ms'          => $deadline,
      }
    }
  );
}

########################################################################
subtest 'documented getters' => sub {
########################################################################
  my $context = context('1798661234567');

  my @tests = (
    [ 'my-function',                                                qw(get_functionName get_function_name) ],
    [ '7',                                                          qw(get_functionVersion get_function_version) ],
    [ '128',                                                        qw(get_memoryLimitInMB get_memory_limit_in_mb) ],
    [ '/aws/lambda/my-function',                                    qw(get_logGroupName get_log_group_name) ],
    [ 'stream',                                                     qw(get_logStreamName get_log_stream_name) ],
    [ 'id-1',                                                       qw(get_awsRequestId get_aws_request_id) ],
    [ '1798661234567',                                              qw(get_deadlineMS get_deadline_ms) ],
    [ 'arn:aws:lambda:us-east-1:123456789012:function:my-function', qw(get_invokedFunctionArn get_invoked_function_arn) ],
    [ { name => "\x{263a}" },                                       qw(get_clientContext get_client_context) ],
  );

  foreach my $test (@tests) {
    my ( $expected, @getters ) = @{$test};

    foreach my $getter (@getters) {
      is_deeply( $context->$getter, $expected, $getter );
    }
  }
};

########################################################################
subtest 'remaining time' => sub {
########################################################################
  my $context = context( ( time + 30 ) * 1000 );

  foreach my $method (qw(getRemainingTimeInMillis get_remaining_time_in_millis)) {
    my $remaining = $context->$method;

    # allow for a slow machine
    cmp_ok( $remaining, '<=', 30_000, "$method: not more than there is" );
    cmp_ok( $remaining, '>',  20_000, "$method: about 30 seconds" );
    like( $remaining, qr/\A\d+\z/xsm, "$method: is an integer" );
  }

  is( context( ( time - 10 ) * 1000 )->get_remaining_time_in_millis, 0, 'deadline has passed' );
};

done_testing;

1;
