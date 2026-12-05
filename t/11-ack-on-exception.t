#!/usr/bin/perl

# An exception thrown while handling a message must never leave that
# message unacked.  Both the Client and the Dispatcher use prefetch_count=1
# and no_ack=0, so one skipped ack stops RabbitMQ from delivering anything
# else on that channel.

use strict;
use warnings;

use Test::More tests => 7;
use AnyEvent;

use GRNOC::RabbitMQ::Dispatcher;
use GRNOC::RabbitMQ::Method;
use GRNOC::RabbitMQ::Client;

my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
    queue    => "AckTest",
    exchange => "AckTest",
    topic    => "AckTest.Data",
    user     => "guest",
    pass     => "guest",
    port     => "5672"
);

$dispatcher->register_method(
    GRNOC::RabbitMQ::Method->new(
        name        => "ok",
        description => "always succeeds",
        async       => 1,
        callback    => sub { $_[0]->{'success_callback'}({success => 1}) },
    )
);

$dispatcher->register_method(
    GRNOC::RabbitMQ::Method->new(
        name        => "boom",
        description => "throws while handling the request",
        callback    => sub { die "method exploded\n" },
    )
);

my $client = GRNOC::RabbitMQ::Client->new(
    topic    => "AckTest.Data",
    exchange => "AckTest",
    user     => "guest",
    pass     => "guest",
    timeout  => 4,
);

# Run the event loop until $cv is sent, or give up after $secs.
sub wait_for {
    my ($cv, $secs) = @_;
    my $t = AnyEvent->timer(after => $secs, cb => sub { $cv->send('gave up') });
    return $cv->recv;
}

# ---------------------------------------------------------------
# 1. A client callback that dies must not wedge later replies
# ---------------------------------------------------------------
{
    my $cv = AnyEvent->condvar;
    $client->ok(async_callback => sub { $cv->send('called'); die "callback exploded\n"; });
    is(wait_for($cv, 5), 'called', "first reply reached the (dying) callback");

    my $res;
    my $cv2 = AnyEvent->condvar;
    my $start = time;
    $client->ok(async_callback => sub { $res = shift; $cv2->send('called'); });
    is(wait_for($cv2, 8), 'called', "second request still gets a reply after callback died");
    ok(defined $res && $res->{'results'} && $res->{'results'}{'success'},
       "second reply is a real result, not a timeout")
        or diag(explain($res));
    cmp_ok(time - $start, '<', 4, "second reply was not delayed until the client timeout");
}

# ---------------------------------------------------------------
# 2. A method that dies must produce an error reply and not wedge the dispatcher
# ---------------------------------------------------------------
{
    my $res;
    my $cv = AnyEvent->condvar;
    $client->boom(async_callback => sub { $res = shift; $cv->send('called'); });
    wait_for($cv, 8);
    ok(defined $res && defined $res->{'error'} && $res->{'error'} !~ /Timeout occured/,
       "dying method returns an error reply instead of timing out")
        or diag(explain($res));

    my $res2;
    my $cv2 = AnyEvent->condvar;
    $client->ok(async_callback => sub { $res2 = shift; $cv2->send('called'); });
    wait_for($cv2, 8);
    ok(defined $res2 && $res2->{'results'} && $res2->{'results'}{'success'},
       "dispatcher still serves requests after a method died")
        or diag(explain($res2));
}

# ---------------------------------------------------------------
# 3. A reply that is not valid JSON must not throw out of the consumer
# ---------------------------------------------------------------
{
    my $got;
    $client->pending_responses->{'not-json-corr-id'} = { cb => sub { $got = shift } };
    my $handler = $client->on_response_cb();
    my $lived = eval {
        $handler->({
            body   => { payload => 'this is { not json' },
            header => { correlation_id => 'not-json-corr-id' },
        });
        1;
    };
    ok($lived, "malformed reply body does not die in on_response_cb")
        or diag($@);
}
