#!/usr/bin/perl

# AnyEvent::RabbitMQ's publish() croaks if the channel has been flow-controlled
# by the broker (channel.flow active=false) unless an on_inactive callback is
# supplied.  That exception used to escape from Client calls and from
# Method replies.  Client calls must instead fail cleanly, and a reply that
# cannot be sent must not stop the request being acked.

use strict;
use warnings;

use Test::More tests => 8;
use AnyEvent;

use GRNOC::RabbitMQ::Dispatcher;
use GRNOC::RabbitMQ::Method;
use GRNOC::RabbitMQ::Client;

my %conn = (user => "guest", pass => "guest", port => 5672);

my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
    queue => "FlowTest", exchange => "FlowTest", topic => "FlowTest.Data", %conn);
my $handled = 0;
$dispatcher->register_method(GRNOC::RabbitMQ::Method->new(
    name => "ok", description => "ok",
    callback => sub { $handled++; return {success => 1} }));

my $client = GRNOC::RabbitMQ::Client->new(
    topic => "FlowTest.Data", exchange => "FlowTest", timeout => 3, %conn);

sub wait_for {
    my ($cv, $secs) = @_;
    my $t = AnyEvent->timer(after => $secs, cb => sub { $cv->send('gave up') });
    return $cv->recv;
}

# ---------------------------------------------------------------
# Client side
# ---------------------------------------------------------------
$client->channel->{'_is_active'} = 0;

my $cv = AnyEvent->condvar;
my $res;
my $lived = eval {
    $client->ok(async_callback => sub { $res = shift; $cv->send('called') });
    1;
};
ok($lived, "async call on a flow-controlled channel does not throw") or diag($@);
is(wait_for($cv, 2), 'called', "...and its callback is called promptly") if $lived;
ok($res && $res->{'error'} && $res->{'error'} !~ /Timeout occured/, "...with an error, not a timeout") if $lived;
SKIP: {
    skip "async call threw", 2 unless $lived;
    is(scalar(keys %{$client->pending_responses}), 0, "...and leaves nothing pending");
    my $ret = eval { $client->ok() };
    ok(!$@ && ref($ret) eq 'HASH' && $ret->{'error'}, "sync call returns an error instead of throwing") or diag($@);
}

my $ret = eval { $client->ok(no_reply => 1) };
ok(!$@ && !$ret, "fire-and-forget call returns false instead of throwing") or diag($@);

$client->channel->{'_is_active'} = 1;

# ---------------------------------------------------------------
# Dispatcher side: the reply cannot be published, but handling still completes
# ---------------------------------------------------------------
$dispatcher->channel->{'_is_active'} = 0;

my $cv2 = AnyEvent->condvar;
my $res2;
$client->ok(async_callback => sub { $res2 = shift; $cv2->send('called') });
wait_for($cv2, 6);   # no reply can be sent, so the client times out
is($handled, 1, "dispatcher still ran the method while its channel was flow-controlled");

$dispatcher->channel->{'_is_active'} = 1;

my $cv3 = AnyEvent->condvar;
my $res3;
$client->ok(async_callback => sub { $res3 = shift; $cv3->send('called') });
wait_for($cv3, 6);
ok($res3 && $res3->{'results'} && $res3->{'results'}{'success'}, "dispatcher keeps serving requests afterwards")
    or diag(explain($res3));
