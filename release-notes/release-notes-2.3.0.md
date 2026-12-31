# Release Notes - Amazon-Lambda-Runtime 2.3.0

This release fixes how the runtime handles errors, text and streaming
responses. It also adds a way to set the HTTP status and headers of a
stream.

Most handlers will work without changes. Read
[Incompatible changes](#incompatible-changes) before you upgrade.

## Security

**If a handler could not be loaded, 2.2.3 and earlier logged the function's
entire environment.** That includes its temporary AWS credentials and any
secrets that you put in environment variables.

1. Search your CloudWatch log groups for `Could not initialize runtime`.
2. If you find it, replace any passwords or keys that were in the function's
   environment.

Two other things are more private now:

- Events are not logged by default. They were logged in full, including
  cookies, `Authorization` headers and message bodies.
- If a handler dies, a client of an ALB, a function URL or API Gateway gets a
  request id instead of the text of the exception. The log has both.
- If a handler can't be loaded, the caller is told only that. The reason is in
  the log, after `Could not initialize runtime`.

## Incompatible changes

| If your handler... | Then... |
|---|---|
| uses `decode_json` on a string in an event, such as `$record->{body}` | use `from_json`. Strings in an event are characters now, not bytes. |
| returns a hash or an array | return `encode_json` of it. It is an error now. Lambda used to get the text `HASH(0x...)`. |
| streams text with wide characters | write bytes, such as the output of `encode_json`. `write` dies if it gets a wide character. |
| logs or prints the output of `encode_json` | log the characters instead. `STDERR` is encoded as UTF-8, so bytes that are not ASCII are encoded twice. |
| checks the remaining time | the check works now, so your handler may stop when it did not before. |

Other changes that you may notice:

- **Logs:** `info` has one line for each event, with the request id and the
  source. Set `LOG_LEVEL=debug` to see the event.
- **ALB:** the body of a 500 response has `error` and `request_id`. It no
  longer has `message`.
- **ALB:** a `+` in a form parameter is a space, and parameters are decoded
  as UTF-8.
- **Perl 5.16** or later is required.

## New

### A Dockerfile

The distribution now includes the `Dockerfile` for a base image that has Perl
and the runtime. "Building an Image" in the documentation shows how to use it
to build and deploy a function without `Amazon::Lambda::Runtime::Builder`.

### HTTP status, headers and cookies for streams

```perl
return sub {
  my ($writer) = @_;

  $writer->http_response(
    status  => 200,
    headers => { 'Content-Type' => 'text/html; charset=utf-8' },
    cookies => ['theme=dark; Path=/'],
  );

  $writer->write($html);
};
```

It is optional for a Function URL. API Gateway requires it. Streams that do
not use it are still sent as `application/octet-stream`. See
`Amazon::Lambda::Runtime::Writer`.

### Amazon::Lambda::Runtime::Util

`exception_message` gets a string from anything that can be thrown.
`from_utf8` and `to_utf8` convert between bytes and characters.

`s3_object_key` gets the name of the file from an S3 event record. S3 encodes
the name, so `my report.pdf` is `my+report.pdf` in the event. If your handler
uses `$record->{s3}{object}{key}` as it is, it can't find files with a space
or other special characters in the name. Use this instead:

```perl
use Amazon::Lambda::Runtime::Util qw(s3_object_key);

my $key = s3_object_key($record);
```

## Fixed

### Errors

- If a handler can't be loaded, or its `new` dies, the reason is logged and
  the caller gets a `Runtime.InitError`. If your initialization fails, just
  `die`.
- Exceptions can be objects or references. An object used to end the process.
- If Lambda does not accept a response, the reason is logged and the caller
  gets an error.

### Text

- Text that is not ASCII was encoded twice, in responses and in anything that
  a handler saved or sent.
- Responses and errors with wide characters were never sent.

### Streams

- If a handler died, the process exited and the response looked complete.
  - Before the first write, it is now an invocation error. If the event is an
    HTTP request, the client gets a 500 response. Lambda counts that as a
    success, so it is not in the function's `Errors` metric.
  - After that, the error is logged and sent to Lambda in trailers, and the
    process continues. A client of a function URL does not get the trailers,
    so it can't tell that the response is not complete.
- Writing an empty string ended the stream.
- A lost connection ended the process.

### Events

- **SQS:** a message that was JSON but not an object, such as `[1,2]` or
  `123`, was an error. Objects and arrays are decoded, and any other message
  is passed to your handler as it was sent.
- **SQS:** `s3:TestEvent` was an error if `LOG_LEVEL` was `debug`.
- **ALB:** the body of a response was encoded twice.

### Runtime

- The process exited if there was no event for 10 seconds. There is no
  timeout now when it waits for an event.
- `get_remaining_time_in_millis` was always more than a trillion.
- `get_memoryLimitInMB` and `get_deadlineMS` always returned `undef`.
- Requests for events were sent to a proxy if `http_proxy` or `all_proxy` was
  set. A handler's own requests still use the proxy.

## Packaging

- Added a `LICENSE` file, tests that run the runtime against a mock of the
  Lambda Runtime API, and a GitHub workflow.
- `Date::Format` is no longer required.

## Upgrading

1. Check your handlers against [Incompatible changes](#incompatible-changes).
2. Rebuild your base image, then your handler images.
3. Test with an event that has text that is not ASCII, such as `é ☺`.
