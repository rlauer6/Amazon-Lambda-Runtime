#!/usr/bin/env perl

# The Dockerfile in share is for people who build their own image. It must
# not need any other file, or a CPAN mirror that is not public.

use strict;
use warnings;

use Cwd qw(abs_path);
use English qw(-no_match_vars);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use Test::More;

my $root = abs_path( dirname(__FILE__) . '/..' );
my $dir  = tempdir( CLEANUP => 1 );

########################################################################
sub read_file {
########################################################################
  my ($file) = @_;

  open my $fh, '<', $file
    or die "could not read $file: $OS_ERROR\n";

  local $RS = undef;

  return scalar <$fh>;
}

my $dockerfile = read_file("$root/share/Dockerfile");

# one instruction per line, without comments
( my $instructions = $dockerfile ) =~ s/^[#][^\n]*\n//xsmg;
$instructions =~ s/\\\n\s*/ /xsmg;

########################################################################
subtest 'needs no other files' => sub {
########################################################################
  my @copy = $instructions =~ /^((?:COPY|ADD)\s[^\n]+)/xsmg;

  ok( scalar @copy, 'has COPY instructions' );
  is_deeply( [ grep { !/^COPY\s--from=builder\s/xsm } @copy ], [], 'but only from the builder' );

  my %args = $instructions =~ /^ARG\s(\w+)="([^"\n]*)"/xsmg;
  is( $args{RESOLVER}, q{}, 'uses CPAN unless you set RESOLVER' );

  foreach my $script (qw(bootstrap plambda.pl)) {
    ok( -e "$root/bin/$script", "bin/$script is installed" );
    like(
      $instructions,
      qr{^COPY\s--from=builder\s\S+/bin/\Q$script\E\s+/usr/local/bin/\Q$script\E$}xsm,
      "and $script is copied"
    );
  }

  done_testing;
};

########################################################################
subtest 'installs Amazon::Lambda::Runtime' => sub {
########################################################################
  my ($cpanfile) = $instructions =~ /^RUN\s(echo\s[^\n]+>\scpanfile)$/xsm;
  my ($install)  = $instructions =~ /^RUN\s--mount=\S+\s+(cpm\sinstall[^\n]+)$/xsm;

  ok( $cpanfile && $install, 'found the steps' )
    or return;

  open my $fh, '>', "$dir/steps"
    or die "could not write steps: $OS_ERROR\n";

  print {$fh} qq{cd "$dir"\ncpm() { for arg in "\$@"; do echo "[\$arg]"; done; }\n$cpanfile\n$install\n};

  close $fh
    or die "could not write steps: $OS_ERROR\n";

  my @tests = (
    [ 'the defaults', { ALR_VERSION => '0', RESOLVER => q{} }, undef ],
    [ 'a version and a mirror',
      { ALR_VERSION => '2.3.0', RESOLVER => '02packages,https://cpan.example.com' },
      '02packages,https://cpan.example.com'
    ],
  );

  foreach my $test (@tests) {
    my ( $name, $args, $resolver ) = @{$test};

    local @ENV{ keys %{$args} } = values %{$args};

    my $output = qx{sh "$dir/steps" 2>&1};
    is( $CHILD_ERROR, 0, $name ) or diag $output;

    is( read_file("$dir/cpanfile"), "requires 'Amazon::Lambda::Runtime', '$args->{ALR_VERSION}';\n", 'cpanfile' );

    my ($got) = $output =~ /^\[--resolver\]\n\[([^\n]+)\]$/xsm;
    is( $got, $resolver, '--resolver' );
    unlike( $output, qr/^\[\]$/xsm, 'no empty argument' );
  }

  done_testing;
};

done_testing;

1;
