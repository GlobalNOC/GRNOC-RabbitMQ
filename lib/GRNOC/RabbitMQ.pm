#--------------------------------------------------------------------
#----- GRNOC RabbitMQ 
#-----
#----- Copyright(C) 2015 The Trustees of Indiana University
#--------------------------------------------------------------------
#-----
#----- This is a base module for all of the other GRNOC RabbitMQ
#----- modules, the goal is to abstract away lots of the boiler plate
#----- RabbitMQ facilities to make it simpler for developers to use
#--------------------------------------------------------------------

package GRNOC::RabbitMQ;

=head1 NAME
GRNOC::RabbitMQ - GRNOC RabbitMQ Library for perl
=head1 SYNOPSIS
    use GRNOC::RabbitMQ;
print "This is version $GRNOC::RabbitMQ::VERSION\n";
=head1 DESCRIPTION
The RabbitMQ collection is a set of perl modules which are used to
provide and interact with GRNOC AMQP services

The main features of the library are:
=over
=item *
Provides easy to use interface for implementing services and service
clients that work with our systems
=item *
Provides an object oriented model for communcation with services
=item *
Consistent base for all services, using proper POD documetation, named
parameters and OO where sensible.
=back
=head1 OVERVIEW OF CLASSES AND PACKAGES
This table should give you a quick overview of the classes provided by the
library. Indentation shows class inheritance.
  GRNOC::RabbitMQ::Method      -- RabbitMQ Method handler object
  GRNOC::RabbitMQ::Dispatcher  -- RabbitMQ Dispatcher object
  GRNOC::RabbitMQ::Client      -- RabbitMQ Client ojbect interface
=head1 AUTHOR
GRNOC System Engineering, C<< <syseng at grnoc.iu.edu> >>
=head1 BUGS
Please report any bugs or feature requests via grnoc bugzilla
=head1 SUPPORT
You can find documentation for this module with the perldoc command.
    perldoc GRNOC::RabbitMQ
=cut

use strict;
use warnings;

use lib '/opt/grnoc/venv/perl-GRNOC-RabbitMQ/lib/perl5';

use AnyEvent::RabbitMQ 1.19;

our $VERSION = '1.3.0';


=head2 connect_to_rabbit

=cut
sub connect_to_rabbit{
    my %args = (
        host => 'localhost',
        port => 5672,
        user => 'guest',
        pass => 'guest',
        vhost => '/',
        timeout => 10,
        on_success => \&GRNOC::RabbitMQ::channel_creator,
        on_failure => \&GRNOC::RabbitMQ::on_failure_handler,
        on_read_failure => \&GRNOC::RabbitMQ::on_failure_handler,
        on_return => \&GRNOC::RabbitMQ::on_failure_handler,
        on_close => \&GRNOC::RabbitMQ::on_close_handler,
        exchange => undef,
        obj => undef,
        queue => undef,
        arguments => {},
        durable => 0,
        exclusive => 0,
        type => undef,
        heartbeat => undef,
        connect_timeout => 0,
        @_
    );

    my $cv = AnyEvent->condvar;

    # Heartbeat interval (seconds) to request from the broker.  If unset, the
    # broker's own proposal is used (which is 0, i.e. none, if the broker is
    # configured that way).
    my %tune;
    $tune{'heartbeat'} = $args{'heartbeat'} if defined $args{'heartbeat'};

    my $ar = AnyEvent::RabbitMQ->new->load_xml_spec()->connect(
        host => $args{'host'},
        port => $args{'port'},
        user => $args{'user'},
        pass => $args{'pass'},
        vhost => $args{'vhost'},
        timeout => $args{'timeout'},
        tls => 0,
        on_success => $args{'on_success'}(cv => $cv, obj => $args{'obj'}, queue => $args{'queue'}, arguments => $args{'arguments'}, durable => $args{'durable'}, exclusive => $args{'exclusive'}, type => $args{'type'}, exchange => $args{'exchange'}),
        on_failure => $args{'on_failure'}(cv => $cv, obj => $args{'obj'}),
        on_read_failure => $args{'on_read_failure'}(cv => $cv, obj => $args{'obj'}),
        on_return  => $args{'on_return'}(cv => $cv, obj => $args{'obj'}),
        on_close   => $args{'on_close'}(obj => $args{'obj'}),
        (%tune ? (tune => \%tune) : ()),
    );

    # AnyEvent::RabbitMQ's timeout only covers the TCP connect.  A peer that
    # accepts the connection but never answers the AMQP handshake (or any later
    # setup step) would otherwise leave us blocked in recv() forever, so put a
    # deadline on the whole setup.
    my $deadline;
    if ($args{'connect_timeout'}) {
        $deadline = AnyEvent->timer(
            after => $args{'connect_timeout'},
            cb    => sub {
                $args{'obj'}->logger->error("Timed out after " . $args{'connect_timeout'}
                                            . "s setting up the RabbitMQ connection");
                $cv->send(0);
            });
    }

    my $status = $cv->recv();
    undef $deadline;
    if (!$status) {
        return;
    }
    return $ar;
}

=head2 failure_text

Turns whatever an AnyEvent::RabbitMQ failure callback was given (a string, or a
Net::AMQP close frame) into something readable for a log line.

=cut
sub failure_text{
    my $why = shift;

    return 'unknown reason' if !defined $why;

    if (ref($why) && eval { $why->can('method_frame') } && $why->method_frame) {
        my $frame = $why->method_frame;
        my $text  = eval { $frame->reply_text };
        return $text if defined $text && length $text;
    }

    return "$why";
}

=head2 on_read_failure

=cut
sub on_read_failure{
    return sub {
	
    };
}


=head2 on_close_handler

=cut

sub on_close_handler{
    my %params = @_;

    return sub {
        my $obj = $params{'obj'};
        $obj->logger->error("Connection to RabbitMQ Closed");

        # Without a channel the object cannot send or receive anything, even if
        # the underlying connection is still open, so report it as disconnected.
        $obj->_set_connected(0);
        $obj->_fail_all_pending("Channel to RabbitMQ closed") if $obj->can('_fail_all_pending');

        if($obj->consuming){
            $obj->stop_consuming();
        }
    };

}

=head2 on_client_close_handler

=cut
sub on_client_close_handler{
    my %params = @_;

    return sub {
        my $obj = $params{'obj'};
        $obj->logger->error("Connection to RabbitMQ Closed");
        $obj->_set_connected(0);
        $obj->_fail_all_pending("Connection to RabbitMQ closed") if $obj->can('_fail_all_pending');
    };

}

=head2 on_failure_handler

=cut

sub on_failure_handler{
    my %params = @_;

    return sub {
        $params{'obj'}->logger->error("Error connecting");
	$params{'cv'}->send(0);
    };

}

=head2 channel_creator

=cut

sub channel_creator{
    my %params = @_;
    
    return sub{
        my $r = shift;
        $params{'obj'}->logger->info("Successfully connected to RabbitMQ! Creating Channel...");
        $r->open_channel(
            on_success => GRNOC::RabbitMQ::exchange_creator( %params ),
            on_failure => GRNOC::RabbitMQ::on_failure_handler( %params ),
            on_close   => GRNOC::RabbitMQ::on_close_handler( %params)
        );
    };
}

=head2 exchange_creator

=cut

sub exchange_creator{
    my %params = @_;

    return sub {
        my $channel = shift;
        $params{'obj'}->logger->info("Successfully created RabbitMQ Channel! Creating Exchange...");

        # Apply QoS to the channel to ensure only the desired message rate
        if (defined $params{'obj'}{'prefetch_count'}) {
            $params{'obj'}->logger->info("Applying QoS to channel");
            $channel->qos(
                prefetch_count => $params{'obj'}{'prefetch_count'},
                on_success => sub { $params{'obj'}->logger->info("QoS applied successfully"); },
                on_failure => GRNOC::RabbitMQ::on_failure_handler( %params )
            );
        }

        $params{'obj'}->_set_channel($channel);
        $channel->declare_exchange(
            exchange => $params{'exchange'},
            type => $params{'type'},
            on_success => GRNOC::RabbitMQ::queue_declare( %params ),
            on_failure => GRNOC::RabbitMQ::on_failure_handler( %params )
        );
    };
}

=head2 queue_declare

=cut

sub queue_declare{
    my %params = @_;
    
    return sub {
        $params{'obj'}->logger->info("Successfully created RabbitMQ Exchange! Creating Queue...");

        $params{'obj'}->channel->declare_queue(
            arguments => $params{'arguments'},
            durable => $params{'durable'},
            exclusive => $params{'exclusive'},
            queue => $params{'queue'},
            on_success => sub {
                my $method = shift;
                $params{'obj'}->logger->info("Successfully created RabbitMQ Queue!");

                $params{'obj'}->_set_queue($method->method_frame->queue);
                $params{'obj'}->_set_connected(1);
                $params{'cv'}->send(1);
            },
            on_failure => sub {
                my $msg = shift;
                $params{'obj'}->logger->error("Unable to create RabbitMQ Queue! $msg");
                $params{'cv'}->send(0);
            }
        );
    };
}

1;
