#!/usr/bin/perl

# Building debug log text must not cost anything when debug logging is off.
# The Client used to run Data::Dumper over every reply payload, and over
# the table of every in-flight request, whatever the log level.  With large
# replies and many concurrent requests that made the reply consumer the
# bottleneck, so the client's reply queue grew without bound.

use strict;
use warnings;

use Test::More tests => 3;
use AnyEvent;
use Data::Dumper ();

use GRNOC::RabbitMQ::Dispatcher;
use GRNOC::RabbitMQ::Method;
use GRNOC::RabbitMQ::Client;

my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
    queue    => "DumperTest",
    exchange => "DumperTest",
    topic    => "DumperTest.Data",
    user     => "guest",
    pass     => "guest",
    port     => "5672"
);

$dispatcher->register_method(
    GRNOC::RabbitMQ::Method->new(
        name        => "ok",
        description => "returns a payload",
        async       => 1,
        callback    => sub { $_[0]->{'success_callback'}({success => 1, payload => [1 .. 50]}) },
    )
);

my $client = GRNOC::RabbitMQ::Client->new(
    topic    => "DumperTest.Data",
    exchange => "DumperTest",
    user     => "guest",
    pass     => "guest",
    timeout  => 5,
);

ok(!$client->logger->is_debug, "debug logging is off for this test");

my $dumper_calls = 0;
my $res;
{
    no warnings 'redefine';
    my $orig = \&Data::Dumper::Dumper;
    local *Data::Dumper::Dumper = sub { $dumper_calls++; return $orig->(@_) };

    my $cv = AnyEvent->condvar;
    my $t = AnyEvent->timer(after => 8, cb => sub { $cv->send });
    $client->ok(some => 'param', async_callback => sub { $res = shift; $cv->send });
    $cv->recv;
}

ok($res && $res->{'results'} && $res->{'results'}{'success'}, "request/response round trip works")
    or diag(explain($res));
is($dumper_calls, 0, "no Data::Dumper work done while debug logging is off");
