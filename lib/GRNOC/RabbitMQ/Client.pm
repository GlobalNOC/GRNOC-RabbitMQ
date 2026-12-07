#--------------------------------------------------------------------
#----- GRNOC RabbitMQ Client Library
#-----
#----- Copyright(C) 2015 The Trustees of Indiana University
#--------------------------------------------------------------------
#----- 
#----- This module wraps much of the common Rabbit related to code
#----- especially for RPC calls to Rabbit RPC servers and makes it
#----- reasonably easy to develop with.
#--------------------------------------------------------------------

use strict;
use warnings;

use lib '/opt/grnoc/venv/perl-GRNOC-RabbitMQ/lib/perl5';

package GRNOC::RabbitMQ::Client;

use AnyEvent 7.07;
use GRNOC::RabbitMQ;
use Data::UUID 1.219;
use GRNOC::Log;
use JSON::XS 3.01;
use Moo 2.003000;
use Time::HiRes 1.9725 qw( gettimeofday tv_interval);
use Data::Dumper 2.145;


=head1 NAME

GRNOC::RabbitMQ::Client - GRNOC RabbitMQ RPC Client handler

=head1 SYNOPSIS

This module provides Rabbit MQ programers and abstraction about the JSON/AMQP 
base service objects.  This module implements a blocking RPC or "fire and forget"
AMQP client.

Please note that currently much work is still to be done on this module, 
specifically with handling errors.

Results from RPC calls will always be perl Objects.

Here is a quick example on how to use this module

use strict;
use warnings;

use GRNOC::RabbitMQ::Client;
use AnyEvent;
use Data::Dumper;

sub main{

    my $client = GRNOC::RabbitMQ::Client->new(topic => "OF.FWDCTL",
                                              exchange => 'OESS',
                                              user => 'guest',
                                              pass => 'guest');

    # synchronous call
    my $res = $client->plus(a => 2, b => 2);
    warn Data::Dumper::Dumper($res);

    # asynchronous call
    my $cv = AnyEvent->condvar;
    $client->plus(a => 2,
                  b => 2,
                  async_callback => sub {
                      my $res = shift;
                      warn Data::Dumper::Dumper($res);
                      $cv->send;
                  });
    $cv->recv;
}

main();

=head2 BUILD

=head2 Constructor Arguments / Attributes
=item port
=item user
=item pass
=item host
=item vhost
=item timeout
=item prefetch_count
=item queue_name
=item topic
=item topic
=item exchange
=item auto_reconnect
=item heartbeat
=item connect_timeout
=item on_success
=item on_failure
=item on_read_failure
=item on_return
=item on_close

=head2 Internal Objects
=item uuid
=item logger
=item pending_responses
=item connected
=item channel
=item queue
=item consuming
=item callback_queue
=item ar

=cut

has port => (is => 'rwp', default => 5672, required => 1);;
has user => (is => 'rwp', default => 'guest', required => 1);
has pass => (is => 'rwp', required => 1);
has host => (is => 'rwp', default => 'localhost', required => 1);
has vhost => (is => 'rwp', default => '/', required => 1);
has timeout => (is => 'rwp', default => 15, required => 1);
has prefetch_count => (is => 'rwp', default => 1, required => 1);
has queue_name => (is => 'rwp');
has topic => (is => 'rw', required => 1);
has exchange => (is => 'rwp', required => 1);
has auto_reconnect => (is => 'rw', default => 0);
has heartbeat => (is => 'rwp');
has connect_timeout => (is => 'rwp', default => 30);
has on_success => (is => 'rwp', default => sub { return \&GRNOC::RabbitMQ::channel_creator }, required => 1);
has on_failure => (is => 'rwp', default => sub { return \&GRNOC::RabbitMQ::on_failure_handler}, required => 1);
has on_read_failure => (is => 'rwp', default => sub { return \&GRNOC::RabbitMQ::on_failure_handler}, required => 1);
has on_return => (is => 'rwp', default => sub { return \&GRNOC::RabbitMQ::on_failure_handler}, required => 1);
has on_close => (is => 'rwp', default => sub { return \&GRNOC::RabbitMQ::on_client_close_handler}), required => 1;

has uuid => (is => 'rwp');
has logger => (is => 'rwp');
has pending_responses => (is => 'rwp');
has connected => (is => 'rwp');
has channel => (is => 'rwp');
has queue => (is => 'rwp');
has consuming => (is => 'rwp');
has callback_queue => (is => 'rwp');
has ar => (is =>'rwp');


sub BUILD{
    my ($self) = @_;
    
    $self->_set_logger(GRNOC::Log->get_logger('GRNOC.RabbitMQ.Client'));
    $self->_set_uuid(Data::UUID->new);
    $self->_set_pending_responses({});
    $self->_connect();
    return $self;
}

sub _connect{
    my $self = shift;
    
    $self->logger->debug("Connecting to RabbitMQ");

    my $ar = GRNOC::RabbitMQ::connect_to_rabbit(
        host => $self->host,
        port => $self->port,
        user => $self->user,
        pass => $self->pass,
        vhost => $self->vhost,
        timeout => $self->timeout,
        heartbeat => $self->heartbeat,
        connect_timeout => $self->connect_timeout,
        prefetch_count => $self->prefetch_count,
        tls => 0,
        exchange => $self->exchange,
        type => 'topic',
        obj => $self,
        exclusive => 1,
        queue => $self->queue_name,
        on_success => $self->on_success,
        on_failure => $self->on_failure,
        on_read_failure => $self->on_read_failure,
        on_return => $self->on_return,
        on_close => $self->on_close
        );

    if(!defined($ar)){
        $self->logger->error("Unable to connect to RabbitMQ.");
        return;
    }

    $self->_set_ar($ar);

    if(!$self->connected){
        $self->logger->error("Error connecting to RabbitMQ");
        return;
    }

    $self->logger->debug("Connected to Rabbit");

    my $cv = AnyEvent->condvar;

    # Both outcomes must release the wait below, otherwise a failed bind blocks
    # us here forever.
    $self->channel->bind_queue( exchange => $self->exchange,
                                queue => $self->queue,
                                routing_key => $self->queue,
                                on_success => sub {
                                    $cv->send($self->queue);
                                },
                                on_failure => sub {
                                    $self->logger->error("Unable to bind reply queue: "
                                                         . GRNOC::RabbitMQ::failure_text(shift));
                                    $cv->send(undef);
                                });

    my $deadline;
    if ($self->connect_timeout) {
        $deadline = AnyEvent->timer( after => $self->connect_timeout,
                                     cb => sub {
                                         $self->logger->error("Timed out binding reply queue");
                                         $cv->send(undef);
                                     });
    }

    my $cbq = $cv->recv();
    undef $deadline;

    if (!defined $cbq) {
        # No reply queue means no way to receive responses
        $self->_set_connected(0);
        return;
    }

    $self->_set_callback_queue($self->queue);
    
    $self->_set_consuming(1);
    
    $self->channel->consume(
        no_ack => 0,
        on_consume => $self->on_response_cb()
        );
        

    return 1;
}


=head2 stop_consuming

=cut

sub stop_consuming{
    my $self = shift;
    $self->_set_consuming(0);
}



sub _generate_uuid{
    my $self = shift;
    return $self->uuid->to_string($self->uuid->create());
}

=head2 on_response_cb

=cut
sub on_response_cb {
    my $self = shift;
    return  sub {
        my $var = shift;

        # The delivery must be acked no matter what happens while handling it.
        # This channel uses prefetch_count=1 and no_ack=0, so a single skipped
        # ack stops RabbitMQ from delivering any further responses and every
        # later request on this client times out.
        eval { $self->_handle_response($var); 1 } or do {
            my $err = $@ || 'unknown error';
            $self->logger->error("Error handling RabbitMQ response: $err");
        };

        $self->channel->ack();
    };
}

sub _handle_response {
    my $self = shift;
    my $var  = shift;

    my $body = $var->{body}->{payload};

    my $end = [gettimeofday];

    # Perl evaluates the argument before debug() can look at the log level, so
    # building these strings has to be guarded explicitly.  Dumping a reply
    # payload (which can be megabytes) and the table of all in-flight requests
    # for every reply makes the reply consumer a bottleneck.
    my $debug = $self->logger->is_debug;

    if ($debug) {
        $self->logger->debug("on_response_cb callback args: " . Data::Dumper::Dumper($var));
        $self->logger->debug("Pending Responses: " . Data::Dumper::Dumper($self->pending_responses));
    }

    my $corr_id = $var->{header}->{correlation_id};
    if (defined $corr_id && defined $self->{'pending_responses'}->{$corr_id}) {
        if ($debug) {
            $self->logger->debug("on_response_db callback result: " . $body);
            $self->logger->debug("total time: " . tv_interval( $self->pending_responses->{$corr_id}->{'start'}, $end));
        }

        my $cb = $self->pending_responses->{$corr_id}{'cb'};

        delete $self->pending_responses->{$corr_id}->{'cb'};
        delete $self->pending_responses->{$corr_id}->{'timeout'};
        delete $self->pending_responses->{$corr_id};

        my $decoded_body;
        eval {
            $decoded_body = decode_json($body);
        };

        if(!defined($decoded_body)){
            warn "Unable to decode JSON String: " . $body . "\n";
            warn "JSON Parser error: " . $@ . "\n";
            $self->logger->error("Unable to decode JSON String: " . $body);
            $self->logger->error("JSON Parser error: " . $@);
            $decoded_body = { error => "unable to decode JSON string: " . $body};
        }

        &$cb($decoded_body);
        #if the callback takes a long time to update the timers may get screwed up
        #we update the now_update to update it
        AnyEvent->now_update;
    } else {
        $self->logger->debug("I don't know what to do with corr_id: " . (defined $corr_id ? $corr_id : 'undef'));
    }
}

sub AUTOLOAD{
    my $self = shift;

    my $name = our $AUTOLOAD;

    # Don't need to do anything for the destructor
    return if ($name =~ /DESTROY$/);

    $self->logger->debug("Calling: " . $name);

    if(!$self->connected){
        $self->logger->debug("Not connected to rabbit.");

        my $reconnected = 0;
        if($self->auto_reconnect()){
            $self->logger->debug("Attempting to reconnect to Rabbit.");

            #--- try to reconnect, error out if we can't
            $reconnected = $self->_connect();
        }
        else{
            $self->logger->debug('Auto Reconnect disabled.');
        }

        if(!$reconnected){
            return $self->_fail_call($name, @_);
        }
    }
    
    
    my @stuff = split('::', $name);
    $name = pop(@stuff);
    $self->logger->debug("Running name: " . $name . "\n");
    $self->logger->debug("Params: " . Data::Dumper::Dumper(@_)) if $self->logger->is_debug;
    my $params = {
        @_
    };
    
    $self->logger->debug("Topic: " . $self->topic . "." . $name);

    if(defined($params->{'no_reply'}) && $params->{'no_reply'} == 1){
        delete $params->{'no_reply'};
        my $sent = 1;
        $self->channel->publish(
            exchange => $self->exchange,
            routing_key => $self->topic . "." . $name,
            header => {
                no_reply => 1,
            },
            body => encode_json($params),
            on_inactive => sub { $sent = 0 },
            );
        if (!$sent) {
            $self->logger->warn("RabbitMQ channel is flow-controlled, unable to send $name");
            return;
        }
        return 1;
    }else{
        delete $params->{'no_reply'};
        my $do_async = 0;
        my $cv = AnyEvent->condvar;
        
        my $callback = sub { my $results = shift; $cv->send($results)};
        if(defined($params->{'async_callback'})){
            $callback = $params->{'async_callback'};
            delete $params->{'async_callback'};
            $do_async = 1;
        }
        
        my $corr_id = $self->_generate_uuid();
        $self->pending_responses->{$corr_id}{'cb'} = $callback;
        $self->pending_responses->{$corr_id}{'start'} = [gettimeofday];
        
        $self->logger->debug("Correlation ID: " . $corr_id);
        
        # publish() croaks on a flow-controlled channel unless told what to do
        # instead.  Fail this call rather than throwing into the caller.
        my $inactive = 0;
        $self->channel->publish(
            exchange => $self->exchange,
            routing_key => $self->topic . "." . $name,
            header => {
                reply_to => $self->callback_queue,
                correlation_id => $corr_id,
            },
            body => encode_json($params),
            on_inactive => sub { $inactive = 1 },
            );

        if ($inactive) {
            delete $self->pending_responses->{$corr_id};
            $self->logger->warn("RabbitMQ channel is flow-controlled, unable to send $name");
            my $err = {error => "RabbitMQ channel is flow-controlled"};
            if ($do_async) {
                $self->_call_later($callback, $err);
                return;
            }
            return $err;
        }

	# Make sure AnyEvent knows where now is before we make a timer, anything
	# calling this might have been doing sleeps or other event control
	AnyEvent->now_update;
        
        $self->pending_responses->{$corr_id}->{'timeout'} = AnyEvent->timer( after => $self->timeout,
                                                                             cb => sub{
                                                                                 if (!defined $self->pending_responses->{$corr_id}) {
                                                                                     return;
                                                                                 }

                                                                                 my $cb = $self->pending_responses->{$corr_id}{'cb'};

                                                                                 delete $self->pending_responses->{$corr_id}->{'cb'};
                                                                                 delete $self->pending_responses->{$corr_id}->{'timeout'};
                                                                                 delete $self->pending_responses->{$corr_id};

                                                                                 my $err = {error => "Timeout occured waiting for response"};
                                                                                 if ($do_async) {
                                                                                     &$cb($err);
                                                                                 } else {
                                                                                     $cv->send($err);
                                                                                 }
                                                                             });
        
        if (!$do_async) {
            my $res = $cv->recv();
            return $res;
        }
        
        $self->logger->debug("Moving on...")
    }
}

=head2 _fail_call

Called when an RPC is attempted while the client is not connected.  A caller
that passed an async_callback is always called back (with an error), so it
is never left waiting for a reply that cannot come.  Previously the call was
dropped silently and the callback never ran.

=cut
sub _fail_call {
    my $self = shift;
    my $name = shift;
    my %params = @_;

    $self->logger->warn("Not connected to RabbitMQ, unable to call $name");

    my $cb = $params{'async_callback'};
    if (ref($cb) eq 'CODE') {
        $self->_call_later($cb, {error => "Not connected to RabbitMQ"});
    }

    return;
}

=head2 _call_later

Calls $cb with $result from the event loop rather than from the current call
stack, so async callers see the same ordering whether or not a call could be
made, and an exception in the callback is logged rather than propagated.

=cut
sub _call_later {
    my $self   = shift;
    my $cb     = shift;
    my $result = shift;

    my $t;
    $t = AnyEvent->timer( after => 0,
                          cb => sub {
                              undef $t;
                              eval { &$cb($result); 1 } or do {
                                  $self->logger->error("Error in callback for failed call: " . ($@ || 'unknown error'));
                              };
                          });
    return;
}

=head2 _fail_all_pending

Completes every in-flight request with an error.  Used when the connection or
channel is lost: no reply can arrive any more, so waiting out each request's
timeout only delays the caller.

=cut
sub _fail_all_pending {
    my $self = shift;
    my $reason = shift || "Connection to RabbitMQ lost";

    my $pending = $self->pending_responses;
    return if !$pending;

    my @cbs;
    foreach my $corr_id (keys %$pending) {
        my $entry = delete $pending->{$corr_id};
        push(@cbs, $entry->{'cb'}) if ($entry && $entry->{'cb'});
    }
    return if !@cbs;

    my $t;
    $t = AnyEvent->timer( after => 0,
                          cb => sub {
                              undef $t;
                              foreach my $cb (@cbs) {
                                  eval { &$cb({error => $reason}); 1 } or do {
                                      $self->logger->error("Error in callback for failed request: " . ($@ || 'unknown error'));
                                  };
                              }
                          });
}

# Defined to prevent AUTOLOAD from trying to do this
sub DESTROY { }

1;
