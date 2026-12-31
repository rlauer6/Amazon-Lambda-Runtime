#!/usr/bin/env perl

use strict;
use warnings;

use Test::More;

use Amazon::Lambda::Runtime::Event::ALB;
use Amazon::Lambda::Runtime::Util qw(exception_message from_utf8 s3_object_key to_utf8);

########################################################################
package My::Overload;
########################################################################
use overload q{""} => sub { return 'from overload'; }, fallback => 1;

sub message { return 'from message'; }

########################################################################
package My::Message;
########################################################################
sub message { return $_[0]->{message}; }

########################################################################
package My::Broken;
########################################################################
use overload q{""} => sub { die "broken\n"; };

sub message { die "broken too\n"; }

########################################################################
package main;
########################################################################

my $bytes      = "\xe2\x98\xba";
my $characters = "\x{263a}";

########################################################################
subtest 'text' => sub {
########################################################################
  foreach my $text ( $bytes, $characters ) {
    is( to_utf8($text),   $bytes,      'to_utf8' );
    is( from_utf8($text), $characters, 'from_utf8' );
  }

  is( to_utf8("\xe9"),   "\xc3\xa9", 'to_utf8: latin1' );
  is( from_utf8("\xe9"), "\xe9",     'from_utf8: latin1' );

  # Perl may store the same bytes differently
  my $upgraded = $bytes;
  utf8::upgrade($upgraded);
  is( to_utf8($upgraded), $bytes, 'to_utf8: how it is stored does not matter' );

  is( to_utf8('abc'), 'abc', 'ASCII' );
  is( to_utf8(q{}),   q{},   'empty' );

  my $original = $characters;
  to_utf8($original);
  is( $original, $characters, 'the argument is not changed' );
};

########################################################################
subtest 'exception_message' => sub {
########################################################################
  my $circular = {};
  $circular->{self} = $circular;

  my @tests = (
    [ 'string',           "failed\n",                                    qr/\Afailed\n\z/xsm ],
    [ 'bytes',            $bytes,                                        qr/\A\x{263a}\z/xsm ],
    [ 'undef',            undef,                                         qr/\Aunknown\serror\z/xsm ],
    [ 'hash',             { b => 1, a => $characters },                  qr/\A[{]"a":"\x{263a}","b":1[}]\z/xsm ],
    [ 'array',            [ 1, 2 ],                                      qr/\A\[1,2\]\z/xsm ],
    [ 'circular',         $circular,                                     qr/\AHASH[(]0x/xsm ],
    [ 'coderef',          sub { },                                       qr/\ACODE[(]0x/xsm ],
    [ 'overload',         bless( {}, 'My::Overload' ),                   qr/\Afrom\soverload\z/xsm ],
    [ 'message()',        bless( { message => 'oops' }, 'My::Message' ), qr/\Aoops\z/xsm ],
    [ 'nothing to say',   bless( {}, 'My::Message' ),                    qr/\AMy::Message=HASH/xsm ],
    [ 'broken message()', bless( { message => bless {}, 'My::Broken' }, 'My::Message' ), qr/\AMy::Message=HASH/xsm ],
    [ 'broken',           bless( {}, 'My::Broken' ),                                     qr/\AMy::Broken=HASH/xsm ],
  );

  foreach my $test (@tests) {
    my ( $name, $err, $expected ) = @{$test};
    my $message = exception_message($err);
    like( $message, $expected, $name );
    ok( !ref $message, "$name: is a string" );
  }

  undef $circular->{self};
};

########################################################################
subtest 's3_object_key' => sub {
########################################################################
  my %keys = (
    'incoming/a-b_c.pdf'       => 'incoming/a-b_c.pdf',
    'my+report.pdf'            => 'my report.pdf',
    'a%2Bb+100%25.pdf'         => 'a+b 100%.pdf',
    '%252B'                    => '%2B',
    'in%2Fcaf%C3%A9+%E2%98%BA' => "in/caf\x{e9} \x{263a}",
    '%E9'                      => "\xe9",
    q{0}                       => q{0},
  );

  foreach my $key ( sort keys %keys ) {
    my $record = { s3 => { object => { key => $key } } };
    is( s3_object_key($record), $keys{$key}, $key );
    is( $record->{s3}->{object}->{key}, $key, 'the record is not changed' );
  }

  is( s3_object_key( {} ), undef, 'no key' );
};

########################################################################
subtest 'ALB error body' => sub {
########################################################################
  is( Amazon::Lambda::Runtime::Event::ALB::_error_body( bless { message => 'oops' }, 'My::Message' ),
    '{"errorMessage":"oops"}', 'uses the exception message' );
};

done_testing;

1;
