#!/usr/bin/perl

# bind_queue is waited on synchronously while a Client or Dispatcher is being
# set up.  It used to pass only an on_success callback, so if the bind failed
# (the channel closed, the exchange vanished, ...) nothing ever released the
# wait and the constructor / register_method blocked forever.

use strict;
use warnings;

use Test::More tests => 6;
use POSIX qw(WNOHANG);
use Time::HiRes qw(sleep time);
use AnyEvent;

use GRNOC::RabbitMQ::Dispatcher;
use GRNOC::RabbitMQ::Method;
use GRNOC::RabbitMQ::Client;
use AnyEvent::RabbitMQ::Channel;

# Run $code in a child so a hang can be detected and abandoned.
# Returns (exit status or undef if it hung, seconds taken).
sub in_child {
    my $code = shift;
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) { exit($code->()); }
    my $start = time;
    my $status;
    while (time - $start < 15) {
        my $r = waitpid($pid, WNOHANG);
        if ($r == $pid) { $status = $? >> 8; last; }
        sleep 0.1;
    }
    my $elapsed = time - $start;
    if (!defined $status) { kill 'KILL', $pid; waitpid($pid, 0); }
    return ($status, $elapsed);
}

# Make every bind_queue fail, the way a broker-side failure would
sub break_bind_queue {
    no warnings 'redefine';
    *AnyEvent::RabbitMQ::Channel::bind_queue = sub {
        my ($self, %args) = @_;
        my $failure = $args{'on_failure'};
        my $t; $t = AnyEvent->timer(after => 0.05, cb => sub {
            undef $t;
            $failure->("simulated bind failure") if $failure;
        });
        return $self;
    };
}

my %conn = (host => 'localhost', port => 5672, user => 'guest', pass => 'guest', connect_timeout => 3);

# Dispatcher: register_method must return false, not hang, and not keep the method
my ($status, $elapsed) = in_child(sub {
    my $d = GRNOC::RabbitMQ::Dispatcher->new(queue => "BindTest", exchange => "BindTest", topic => "BindTest.Data", %conn);
    break_bind_queue();
    my $m = GRNOC::RabbitMQ::Method->new(name => "thing", description => "x", callback => sub { 1 });
    my $ret = $d->register_method($m);
    return 10 if $ret;
    return 11 if $d->get_method("BindTest.Data.thing");
    return 0;
});
ok(defined $status, "register_method returns instead of hanging when the bind fails");
is($status, 0, "...returns false and does not keep the method registered");

# Dispatcher construction (registers the built-in help method)
($status, $elapsed) = in_child(sub {
    break_bind_queue();
    GRNOC::RabbitMQ::Dispatcher->new(queue => "BindTest", exchange => "BindTest", topic => "BindTest.Data", %conn);
    return 0;
});
is($status, 0, "Dispatcher construction survives a failed bind");

# Client: setup must not hang, and must leave the client disconnected
($status, $elapsed) = in_child(sub {
    break_bind_queue();
    my $c = GRNOC::RabbitMQ::Client->new(exchange => "BindTest", topic => "BindTest.Data", %conn);
    return $c->connected ? 10 : 0;
});
ok(defined $status, "Client construction returns instead of hanging when the bind fails");
is($status, 0, "...and the client reports itself disconnected");

# Sanity: nothing is broken when binds work
($status, $elapsed) = in_child(sub {
    my $d = GRNOC::RabbitMQ::Dispatcher->new(queue => "BindTest", exchange => "BindTest", topic => "BindTest.Data", %conn);
    my $m = GRNOC::RabbitMQ::Method->new(name => "thing", description => "x", callback => sub { 1 });
    return $d->register_method($m) && $d->get_method("BindTest.Data.thing") ? 0 : 10;
});
is($status, 0, "register_method still works normally");
