#!/usr/bin/perl

# What happens when the broker closes a connection from underneath us.
# Needs a local broker and rabbitmqctl (to close one specific connection).

use strict;
use warnings;

use Test::More;
use AnyEvent;
use Socket qw(sockaddr_in);

use GRNOC::RabbitMQ::Dispatcher;
use GRNOC::RabbitMQ::Method;
use GRNOC::RabbitMQ::Client;

plan skip_all => "rabbitmqctl not available" unless system("rabbitmqctl -q list_users >/dev/null 2>&1") == 0;
plan tests => 12;

# Close, on the broker side, the connection whose client-side port is $port.
sub close_rabbit_connection {
    my $port = shift;
    my $out  = `rabbitmqctl -q list_connections pid peer_port 2>/dev/null`;
    for my $line (split /\n/, $out) {
        my ($pid, $peer_port) = split /\t/, $line;
        next unless defined $peer_port && $peer_port eq $port;
        system("rabbitmqctl", "-q", "close_connection", $pid, "test closed it");
        return 1;
    }
    return 0;
}

sub local_port {
    my ($port) = sockaddr_in(getsockname($_[0]->ar->{'_handle'}{'fh'}));
    return $port;
}

sub wait_for {
    my ($cv, $secs) = @_;
    my $t = AnyEvent->timer(after => $secs, cb => sub { $cv->send('gave up') });
    return $cv->recv;
}

my %conn = (user => "guest", pass => "guest", port => 5672);

# ---------------------------------------------------------------
# Dispatcher: losing the connection must end start_consuming
# ---------------------------------------------------------------
{
    my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
        queue => "LossTestA", exchange => "LossTestA", topic => "LossTestA.Data", %conn);
    ok($dispatcher->connected, "dispatcher connected");

    my $port = local_port($dispatcher);
    my $kill = AnyEvent->timer(after => 1, cb => sub { close_rabbit_connection($port) });
    my $guard = AnyEvent->timer(after => 20, cb => sub { $dispatcher->stop_consuming });
    my $start = time;
    $dispatcher->start_consuming();
    cmp_ok(time - $start, '<', 15, "start_consuming returned when the connection was closed");
    ok(!$dispatcher->connected, "dispatcher reports itself disconnected");
}

# ---------------------------------------------------------------
# Client: calls on a lost connection must still complete their callback
# ---------------------------------------------------------------
{
    my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
        queue => "LossTestB", exchange => "LossTestB", topic => "LossTestB.Data", %conn);
    $dispatcher->register_method(GRNOC::RabbitMQ::Method->new(
        name => "ok", description => "ok", async => 1,
        callback => sub { $_[0]->{'success_callback'}({success => 1}) }));

    my $client = GRNOC::RabbitMQ::Client->new(
        topic => "LossTestB.Data", exchange => "LossTestB", timeout => 5, %conn);

    my $cv = AnyEvent->condvar;
    my $res;
    $client->ok(async_callback => sub { $res = shift; $cv->send('called') });
    wait_for($cv, 8);
    ok($res && $res->{'results'}, "client works before the connection is lost");

    close_rabbit_connection(local_port($client));
    my $settle = AnyEvent->condvar;
    my $t = AnyEvent->timer(after => 1, cb => sub { $settle->send });
    $settle->recv;
    ok(!$client->connected, "client reports itself disconnected");

    my $start = time;
    my $res2;
    my $cv2 = AnyEvent->condvar;
    $client->ok(async_callback => sub { $res2 = shift; $cv2->send('called') });
    is(wait_for($cv2, 8), 'called', "async callback is still invoked when the client is disconnected");
    ok($res2 && $res2->{'error'}, "...with an error") or diag(explain($res2));
}

# ---------------------------------------------------------------
# Client with auto_reconnect: recovers on the next call
# ---------------------------------------------------------------
{
    my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
        queue => "LossTestC", exchange => "LossTestC", topic => "LossTestC.Data", %conn);
    $dispatcher->register_method(GRNOC::RabbitMQ::Method->new(
        name => "ok", description => "ok", async => 1,
        callback => sub { $_[0]->{'success_callback'}({success => 1}) }));

    my $client = GRNOC::RabbitMQ::Client->new(
        topic => "LossTestC.Data", exchange => "LossTestC", timeout => 5, auto_reconnect => 1, %conn);

    close_rabbit_connection(local_port($client));
    my $settle = AnyEvent->condvar;
    my $t = AnyEvent->timer(after => 1, cb => sub { $settle->send });
    $settle->recv;

    my $res;
    my $cv = AnyEvent->condvar;
    $client->ok(async_callback => sub { $res = shift; $cv->send('called') });
    wait_for($cv, 10);
    ok($res && $res->{'results'} && $res->{'results'}{'success'}, "auto_reconnect client recovers after connection loss")
        or diag(explain($res));
}

# ---------------------------------------------------------------
# In-flight requests are failed straight away when the connection drops,
# instead of each waiting out its own timeout
# ---------------------------------------------------------------
{
    my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
        queue => "LossTestD", exchange => "LossTestD", topic => "LossTestD.Data", %conn);
    $dispatcher->register_method(GRNOC::RabbitMQ::Method->new(
        name => "hang", description => "never replies", async => 1,
        callback => sub { return }));

    my $client = GRNOC::RabbitMQ::Client->new(
        topic => "LossTestD.Data", exchange => "LossTestD", timeout => 12, %conn);

    my ($res, $when);
    my $start = time;
    my $cv = AnyEvent->condvar;
    $client->hang(async_callback => sub { $res = shift; $when = time - $start; $cv->send('called') });

    my $port = local_port($client);
    my $kill = AnyEvent->timer(after => 1, cb => sub { close_rabbit_connection($port) });
    is(wait_for($cv, 10), 'called', "in-flight request is completed when the connection drops");
    ok(defined $when && $when < 8 && $res && $res->{'error'} && $res->{'error'} !~ /Timeout occured/,
       "...promptly, with a connection error rather than a timeout") or diag(explain([$when, $res]));
}

# ---------------------------------------------------------------
# A channel closed by the broker (here: publishing to an exchange that does
# not exist) leaves the connection open but the client unusable.  It must say
# so rather than keep reporting itself connected.
# ---------------------------------------------------------------
{
    my $dispatcher = GRNOC::RabbitMQ::Dispatcher->new(
        queue => "LossTestE", exchange => "LossTestE", topic => "LossTestE.Data", %conn);

    my $client = GRNOC::RabbitMQ::Client->new(
        topic => "LossTestE.Data", exchange => "LossTestE", timeout => 5, %conn);

    $client->channel->publish(exchange => 'no.such.exchange.for.test', routing_key => 'x', body => 'x');
    my $settle = AnyEvent->condvar;
    my $t = AnyEvent->timer(after => 2, cb => sub { $settle->send });
    $settle->recv;
    ok(!$client->connected, "client reports itself disconnected after its channel was closed");

    my $res;
    my $cv = AnyEvent->condvar;
    $client->ok(async_callback => sub { $res = shift; $cv->send('called') });
    wait_for($cv, 8);
    ok($res && $res->{'error'} && $res->{'error'} !~ /Timeout occured/, "calls fail fast instead of timing out")
        or diag(explain($res));
}
