# Table of Contents

* [NAME](#name)
* [SYNOPSIS](#synopsis)
* [DESCRIPTION](#description)
  * [The Execution Lifecycle](#the-execution-lifecycle)
  * [Error Handling](#error-handling)
  * [Design Philosophy](#design-philosophy)
  * [Event Framework](#event-framework)
  * [Text in Events](#text-in-events)
  * [Streaming Responses](#streaming-responses)
  * [AWS X-Ray](#aws-x-ray)
  * [Building an Image](#building-an-image)
  * [Deploying](#deploying)
* [METHODS](#methods)
  * [new](#new)
  * [handler](#handler)
  * [register\_event\_handler](#register_event_handler)
  * [get\_logger](#get_logger)
  * [run](#run)
  * [send\_invocation\_error](#send_invocation_error)
  * [send\_init\_error](#send_init_error)
  * [next\_event](#next_event)
  * [send\_invocation\_response](#send_invocation_response)
  * [send\_streaming\_response](#send_streaming_response)
* [NOTES](#notes)
  * [Initialization errors](#initialization-errors)
  * [Logging](#logging)
  * [AWS Reference Implementation](#aws-reference-implementation)
* [SEE ALSO](#see-also)
* [AUTHOR](#author)
* [LICENSE](#license)
# NAME

Amazon::Lambda::Runtime - Perl runtime for AWS Lambda container images

# SYNOPSIS

    package MyLambda;

    use strict;
    use warnings;

    use parent qw(Amazon::Lambda::Runtime);
    use JSON qw(encode_json);

    sub handler {
      my ($self, $event, $context) = @_;
      return encode_json({ message => 'Hello!', input => $event });
    }

    1;

# DESCRIPTION

`Amazon::Lambda::Runtime` provides a clean, transparent implementation
of the AWS Lambda Custom Runtime API for Perl. Unlike runtimes that rely
on pre-built layers or specific Amazon Linux versions, this distribution
is designed for a **container-first deployment model**. You can use any
Linux base image such as `debian:trixie-slim` and manage your
dependencies via a standard `cpanfile`.

`Amazon::Lambda::Runtime` can be used directly to implement Perl Lambda
functions and is also the runtime foundation used by
[Amazon::Lambda::Runtime::Builder](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3ABuilder), which provides higher-level tooling
for building and packaging Perl Lambda applications.

## The Execution Lifecycle

The `bootstrap` script invokes `plambda.pl`. `LAMBDA_MODULE` identifies the
Perl class implementing the Lambda function; the driver loads that class,
sets `_HANDLER` to its `handler` method, and enters the runtime event loop.

1. **Initialization** - locates your handler module via the `LAMBDA_MODULE`
environment variable and instantiates it.
2. **The Event Loop** - calls `run()`, which enters a `while` loop to poll
the Lambda Runtime API for new events.
3. **Persistence** - because the `run()` loop persists within the same
process between warm invocations, initialize expensive resources (database
handles, AWS SDK objects) in your module's `new()` constructor or as
package-level lexical variables so they are reused across invocations.

## Error Handling

The runtime wraps your handler in an `eval` block.

- If your handler **dies**, the runtime catches the exception and
automatically reports `$EVAL_ERROR` to the Lambda service as a function
error. You can throw a string, an object or a reference. See
["exception\_message" in Amazon::Lambda::Runtime::Util](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AUtil#exception_message).

    If the event is a request from a function URL or API Gateway, the text of the
    exception is only logged, because the client could be anyone. The error has
    the request id instead.

- For more controlled error reporting without crashing the process, use
`send_invocation_error($message, $type)`.

## Design Philosophy

`Amazon::Lambda::Runtime` is a Perl Lambda runtime you build using
standard Perl tooling. Every component is visible, documented, and
replaceable. Install it into your container image from CPAN like any
other module. Use `carton` or `cpanm` to install your dependencies.
Customize the Dockerfile to build your image. See ["Building an Image"](#building-an-image).
Nothing is hidden behind a
pre-built base image or a layer ARN maintained by someone else.

If you are evaluating Perl Lambda runtime options you may find other
implementations on CPAN. This one prioritizes transparency, compatibility
with standard Perl idioms, and integration with existing Perl AWS
infrastructure over convenience wrappers or pre-built images. If you can
read a Perl class and a Dockerfile, you understand everything this
distribution does.

## Event Framework

`Amazon::Lambda::Runtime` ships a structured event dispatch framework
covering the most common Lambda event sources: ALB, SQS, SNS, S3, and
EventBridge. The base `handler` method detects the event source and
dispatches to the appropriate handler class via a registry.

Register event handler classes in your Lambda module:

    package MyLambda;

    use parent qw(Amazon::Lambda::Runtime);
    use Amazon::Lambda::Runtime::Event qw(:all);

    __PACKAGE__->register_event_handler($EVENT_SQS => 'MyLambda::SQS');
    __PACKAGE__->register_event_handler($EVENT_S3  => 'MyLambda::S3');

    1;

    package MyLambda::SQS;

    use parent qw(Amazon::Lambda::Runtime::Event::SQS);

    sub on_message {
      my ($self, $body, $record) = @_;
      $self->get_logger->info("received: $body");
    }

    1;

There are three levels of customization - TIMTOWTDI:

1. Override `handler` entirely and ignore the event framework.
2. Register event handler classes via `register_event_handler`. The base
`handler` routes automatically.
3. Subclass an event object and override a single stub method. Pure business
logic - no routing code required.

Available event source constants (exported via `:all`):

    $EVENT_SQS         # aws:sqs
    $EVENT_SNS         # aws:sns
    $EVENT_S3          # aws:s3
    $EVENT_EVENTBRIDGE # aws:events
    $EVENT_ALB         # aws:alb

For sample event payloads for all supported event sources see:
[https://github.com/tschoffelen/lambda-sample-events](https://github.com/tschoffelen/lambda-sample-events)

## Text in Events

All of the strings in an event are Perl characters, not UTF-8 bytes. If a
string in an event is itself JSON, use `from_json` to decode it, not
`decode_json`, which expects bytes and fails if there are any characters
that are not ASCII:

    use JSON qw(from_json);

    my $message = from_json( $record->{body} );

The event classes do this for you when they call your method.

## Streaming Responses

Handlers can stream responses progressively by returning a coderef
instead of a string. The runtime detects the coderef and switches to
chunked HTTP transfer encoding via [Amazon::Lambda::Runtime::Writer](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AWriter):

    sub handler {
      my ($self, $event, $context) = @_;

      return sub {
        my ($writer) = @_;
        $writer->write('{"chunk":1,"message":"Hello"}');
        $writer->write('{"chunk":2,"message":"World"}');
        $writer->close;
      };
    }

Streaming requires a Lambda Function URL configured with
`InvokeMode=RESPONSE_STREAM` or an API Gateway REST API with
streaming +enabled. API Gateway requires `http_response`. Direct CLI
invocations, SQS, SNS, S3, and EventBridge triggers do not support
streaming.

To set the HTTP status, the content type or other headers, call
`http_response` before you write:

    $writer->http_response( headers => { 'Content-Type' => 'text/html' } );

Write bytes, such as the output of `encode_json`, not characters. If the
coderef dies after it has started to write, the caller gets the part that was
sent. The error is logged, and sent to Lambda in trailers, but a client of a
function URL does not get them.

See [Amazon::Lambda::Runtime::Writer](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AWriter) for the full writer API, and what
happens when there is an error.

## AWS X-Ray

For distributed tracing add `AWS::XRay` to your `cpanfile`:

    requires 'AWS::XRay';

`AWS::XRay` communicates with the X-Ray daemon via UDP on
`localhost:2000` - no additional HTTP dependencies are required.

    use AWS::XRay qw(capture);

    sub handler {
      my ($self, $event, $context) = @_;
      capture 'myApp' => sub {
        # your code here
      };
    }

See [AWS::XRay](https://metacpan.org/pod/AWS%3A%3AXRay) on CPAN for full usage details.

## Building an Image

[Amazon::Lambda::Runtime::Builder](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3ABuilder) does all of this for you. To do it
yourself, you need Docker and the AWS CLI.

- 1. Build the base image

    This distribution includes a `Dockerfile` for an image that has Perl,
    `Amazon::Lambda::Runtime` and the modules that it needs. Copy it to your
    project. You need [File::ShareDir](https://metacpan.org/pod/File%3A%3AShareDir) to find it:

        cp $(perl -MFile::ShareDir=dist_file \
          -e 'print dist_file(q{Amazon-Lambda-Runtime}, q{Dockerfile})') Dockerfile.base

        docker build -t perl-lambda-base - < Dockerfile.base

    This installs the latest version from CPAN. Use these build arguments to
    change that:

        --build-arg ALR_VERSION=2.3.0       # this version or later
        --build-arg RESOLVER=02packages,https://cpan.example.com/orepan2

    If your code needs other modules, add them to the `cpanfile` that
    `Dockerfile.base` creates.

- 2. Add your code

    If your class is in `lib/MyLambda.pm`, this is your `Dockerfile`:

        FROM perl-lambda-base

        COPY lib /usr/src/app/local/lib/perl5

        ENV LAMBDA_MODULE=MyLambda

        docker build --provenance=false -t my-lambda .

    Lambda does not accept an image that has the provenance data that Docker can
    add.

- 3. Put it in ECR

    Use your own account number and region. The repository must be in the same
    region as the function.

        REGISTRY=123456789012.dkr.ecr.us-east-1.amazonaws.com

        aws ecr create-repository --repository-name my-lambda

        aws ecr get-login-password | \
          docker login --username AWS --password-stdin $REGISTRY

        docker tag my-lambda $REGISTRY/my-lambda:latest
        docker push $REGISTRY/my-lambda:latest

- 4. Create the function

    You need a role that Lambda can use, with the
    `AWSLambdaBasicExecutionRole` policy so that it can write its log.

        aws lambda create-function --function-name my-lambda \
          --package-type Image \
          --code ImageUri=$REGISTRY/my-lambda:latest \
          --role arn:aws:iam::123456789012:role/my-lambda-role

    Add `--architectures arm64` if you built the image on an ARM computer, such
    as a Mac with Apple silicon.

- 5. Try it

        aws lambda invoke --function-name my-lambda \
          --cli-binary-format raw-in-base64-out --payload '{"id":1}' response.json

    After you change your code, build and push the image again, and then:

        aws lambda update-function-code --function-name my-lambda \
          --image-uri $REGISTRY/my-lambda:latest

## Deploying

Building, deploying, and configuring a Perl Lambda container image can also
be left to the companion [Amazon::Lambda::Runtime::Builder](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3ABuilder) distribution.
Run `alr-builder install` to scaffold a new project directory, then
`alr-builder check` to verify that your tools and IAM permissions are in
place before your first build. See [Amazon::Lambda::Runtime::Builder](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3ABuilder) for
the complete workflow, Makefile variable reference, and IAM permission
requirements.

# METHODS

## new

    new(%options)

Constructor for the runtime object. You can override this but **must**
call `SUPER::new`. If your initialization fails, `die`. The error is
logged, and Lambda is told that the function could not be initialized. See
["Initialization errors"](#initialization-errors).

- loglevel

    Sets the [Log::Log4perl](https://metacpan.org/pod/Log%3A%3ALog4perl) level: `fatal`, `error`, `warn`, `info`,
    `debug`, `trace`. Defaults to `info` or the value of the `LOG_LEVEL`
    environment variable.

- timeout

    HTTP timeout in seconds for sending a response or an error to the Runtime
    API. Default: 10. There is no timeout when it waits for the next event.

## handler

    handler($event, $context)

The entry point for your business logic. By default uses the event
framework to detect the source and dispatch to a registered class. If no
handler is registered, falls back to the appropriate default event class.

Override this method to bypass the event framework and handle the raw
event hashref directly.

Return values:

- 1. `die` - Lambda reports a function error.
- 2. `undef` - assumes the handler sent its own response.
- 3. A string - sent as the invocation response. It can be UTF-8 bytes,
from `encode_json`, or characters, from `to_json`.
- 4. A coderef - triggers a streaming response via
[Amazon::Lambda::Runtime::Writer](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AWriter).

Any other reference is an error. If you have a hash or an array, return
`encode_json` of it. If Lambda does not accept a response, because it is
too large for example, the reason is logged and the caller gets a function
error.

## register\_event\_handler

    register_event_handler($source, $class)

Registers a handler class for a specific AWS event source.

- $source

    Use the exported constants from `Amazon::Lambda::Runtime::Event qw(:all)`
    \- e.g. `$EVENT_SQS`, `$EVENT_S3`.

- $class

    A class inheriting from the corresponding
    `Amazon::Lambda::Runtime::Event::*` base class.

## get\_logger

Returns the [Log::Log4perl](https://metacpan.org/pod/Log%3A%3ALog4perl) logger instance, initialized to `STDERR`
which Lambda captures and sends to CloudWatch Logs.

Prefer the coderef form to avoid unnecessary computation when the log
level would suppress the message anyway:

    $self->get_logger->debug(sub { Dumper($event) });

## run

    run()

The main event loop. Polls for events and invokes the handler for each.

## send\_invocation\_error

    send_invocation_error($message, $type)

Sends a structured error to the Lambda service. Preferred over throwing
an exception when you want graceful error reporting without aborting the
process. `$message` can be anything that you can throw.

## send\_init\_error

    send_init_error($message, $type)

Reports an initialization error. You don't normally need to call this. If
initialization fails, `die` in your `new()` override. `plambda.pl` will
log the error, report the failure to Lambda and exit without entering the
event loop.

A client of a function URL can get `$message`, so don't put anything
private in it.

## next\_event

    next_event()

Internal. Waits for the next event from the Lambda Runtime API. Dies, after
it logs the reason, if there is an error.

## send\_invocation\_response

    send_invocation_response($response)

Internal. Sends a response string to the Lambda service. If Lambda does not
accept it, logs the reason, makes sure that the caller gets an error, and
returns false.

## send\_streaming\_response

    send_streaming_response($coderef)

Internal. Called automatically when `handler` returns a coderef. Streams
chunks via [Amazon::Lambda::Runtime::Writer](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AWriter). Returns false if there was an
error. It has already been logged, and reported if that was possible.

# NOTES

## Initialization errors

If your module can't be loaded, or its `new()` dies, every caller gets this
error:

    {
      "errorType": "Runtime.InitError",
      "errorMessage": "Could not initialize the function. See its log."
    }

The caller may be anyone who has your function URL, so the message does not
have the reason. Look in the function's CloudWatch log group for
`Could not initialize runtime`. The reason comes after it:

    ERROR: Could not initialize runtime
    Can't locate Some/Module.pm in @INC ...

That one usually means that a module is not in your `cpanfile`, or that
`LAMBDA_MODULE` is not the name of your class.

## Logging

Output to `STDERR` is captured in the CloudWatch log stream. It is encoded
as UTF-8, so log and print characters, not bytes. Log levels
from least to most verbose: `fatal`, `error`, `warn`, `info`,
`debug`, `trace`. Default is `info`.

For each event `info` only logs the request id and the source of the
event. `debug` logs all of the event, the response and the headers, which
may include passwords, cookies or personal information.

Set `LOG_LEVEL` in your Lambda configuration to change the level at
runtime without redeploying:

    aws lambda update-function-configuration \
        --function-name my-function \
        --environment "Variables={LOG_LEVEL=debug}"

## AWS Reference Implementation

For reference, the equivalent AWS shell script custom runtime:

    #!/bin/sh
    set -euo pipefail
    source $LAMBDA_TASK_ROOT/"$(echo $_HANDLER | cut -d. -f1).sh"
    while true
    do
      HEADERS="$(mktemp)"
      EVENT_DATA=$(curl -sS -LD "$HEADERS" -X GET \
        "http://${AWS_LAMBDA_RUNTIME_API}/2018-06-01/runtime/invocation/next")
      REQUEST_ID=$(grep -Fi Lambda-Runtime-Aws-Request-Id "$HEADERS" \
        | tr -d '[:space:]' | cut -d: -f2)
      RESPONSE=$($(echo "$_HANDLER" | cut -d. -f2) "$EVENT_DATA")
      curl -X POST \
        "http://${AWS_LAMBDA_RUNTIME_API}/2018-06-01/runtime/invocation/$REQUEST_ID/response" \
        -d "$RESPONSE"
    done

# SEE ALSO

[Amazon::Lambda::Runtime::Builder](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3ABuilder) - project scaffolding, build workflow,
and IAM permission checker

[Amazon::Lambda::Runtime::Writer](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AWriter) - streaming response writer

[Amazon::Lambda::Runtime::Event](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AEvent) - event dispatch framework

[Amazon::Lambda::Runtime::Event::ALB](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AEvent%3A%3AALB) - event handler class for ALB

[Amazon::Lambda::Runtime::Event::EventBridge](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AEvent%3A%3AEventBridge) - event handler class for EventBridge

[Amazon::Lambda::Runtime::Event::S3](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AEvent%3A%3AS3) - event handler class for S3

[Amazon::Lambda::Runtime::Event::SNS](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AEvent%3A%3ASNS) - event handler class for SNS

[Amazon::Lambda::Runtime::Event::SQS](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AEvent%3A%3ASQS) - event handler class for SQS

[Amazon::Lambda::Runtime::Context](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AContext) - Lambda context object

[Amazon::Lambda::Runtime::Util](https://metacpan.org/pod/Amazon%3A%3ALambda%3A%3ARuntime%3A%3AUtil) - text and exception functions

# AUTHOR

Rob Lauer - <rlauer@treasurersbriefcase.com>

# LICENSE

(c) Copyright 2019-2026 Robert C. Lauer. All rights reserved. This
module is free software. It may be used, redistributed and/or modified
under the same terms as Perl itself.
