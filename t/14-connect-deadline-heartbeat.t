#!/usr/bin/perl

# 1. Connecting must give up if the peer accepts the TCP connection but never
#    completes the AMQP handshake (a dead broker behind a load balancer, a
#    stuck proxy, ...).  AnyEvent::RabbitMQ's timeout only covers the TCP
#    connect, so construction used to block forever.
# 2. A heartbeat interval can be requested so half-open connections get noticed.

use strict;
use warnings;

use Test::More;
use IO::Socket::INET;
use POSIX qw(WNOHANG);
use Time::HiRes qw(sleep time);

use GRNOC::RabbitMQ::Dispatcher;
use GRNOC::RabbitMQ::Method;
use GRNOC::RabbitMQ::Client;

plan tests => 7;

# A listener that accepts connections (the kernel does that for us) and never says a word
my $silent = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 0, ReuseAddr => 1)
    or die "can't listen: $!";
my $silent_port = $silent->sockport;

# Construction is blocking, so run it in a child we can give up on
sub construct_in_child {
    my ($class, %args) = @_;
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) {
        my $obj = $class->new(%args);
        exit($obj->connected ? 0 : 3);
    }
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

my %dispatcher_args = (queue => "DeadlineTest", exchange => "DeadlineTest", topic => "DeadlineTest.Data");
my %client_args     = (exchange => "DeadlineTest", topic => "DeadlineTest.Data");
my %silent_peer     = (host => '127.0.0.1', port => $silent_port, user => 'guest', pass => 'guest', connect_timeout => 2);

my ($status, $elapsed) = construct_in_child('GRNOC::RabbitMQ::Dispatcher', %dispatcher_args, %silent_peer);
is($status, 3, "Dispatcher gives up (and reports disconnected) when the handshake stalls");
cmp_ok($elapsed, '<', 8, "...after about connect_timeout seconds") or diag("took $elapsed");

($status, $elapsed) = construct_in_child('GRNOC::RabbitMQ::Client', %client_args, %silent_peer);
is($status, 3, "Client gives up (and reports disconnected) when the handshake stalls");
cmp_ok($elapsed, '<', 8, "...after about connect_timeout seconds") or diag("took $elapsed");

# A normal connection with the deadline set is unaffected
my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
    %dispatcher_args, host => 'localhost', port => 5672, user => 'guest', pass => 'guest', connect_timeout => 5);
ok($dispatcher->connected, "connects normally with connect_timeout set");

# Heartbeat: the negotiated interval (as seen by the broker) is the one we asked for
SKIP: {
    skip "rabbitmqctl not available", 2 unless system("rabbitmqctl -q list_users >/dev/null 2>&1") == 0;

    my $client = GRNOC::RabbitMQ::Client->new(
        %client_args, host => 'localhost', port => 5672, user => 'guest', pass => 'guest', heartbeat => 7);
    ok($client->connected, "client connects with a heartbeat requested");

    use Socket qw(sockaddr_in);
    my ($port) = sockaddr_in(getsockname($client->ar->{'_handle'}{'fh'}));
    my $timeout;
    for my $line (split /\n/, `rabbitmqctl -q list_connections peer_port timeout 2>/dev/null`) {
        my ($p, $t) = split /\t/, $line;
        $timeout = $t if defined $p && $p eq $port;
    }
    is($timeout, 7, "broker sees the requested heartbeat interval");
}
