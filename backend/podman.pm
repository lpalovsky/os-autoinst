# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

# Backend running the SUT as a podman container.
# Talks to the podman service API directly

package backend::podman;
use Mojo::Base 'backend::baseclass', -signatures;
use Mojo::UserAgent;
use Mojo::Util 'url_escape';
use Data::Dumper;
use Carp 'croak';

my $agent = Mojo::UserAgent->new;
# HTTP header. Ignored by podman, but required
$agent->on(start => sub ($ua, $tx) { $tx->req->headers->host('localhost') });

=head2 new

  backend::podman->new();

Creates the backend object and builds the podman API base URL from the socket path.
Returns the backend object, for example C<< $self->{api} >> holds the API base URL.
Dies when a mandatory openQA setting is missing.

=over

=item * B<PODMAN_SOCKET>: Path to the unix socket of the podman service. Test variable, not an argument. String.
    Example: PODMAN_SOCKET='/run/user/477/podman/podman.sock'

=item * B<PODMAN_IMAGE>: Name of the image to run. Test variable, not an argument. String.
    Example: PODMAN_IMAGE='registry.opensuse.org/opensuse/tumbleweed:latest'

=back

=cut

sub new ($class) {
    my $self = $class->SUPER::new;
    my @required_vars = ('PODMAN_SOCKET', 'PODMAN_IMAGE');
    $self->{lc($_)} = $bmwqemu::vars{$_} // die "Missing mandatory openQA setting: $_" foreach @required_vars;
    $self->{podman_apiver} = $bmwqemu::vars{PODMAN_APIVER} // 'v5.0.0';
    $self->{podman_conn_base} = 'http+unix://' . url_escape($self->{podman_socket});
    $self->{api} = "$self->{podman_conn_base}/$self->{podman_apiver}/libpod";
    return $self;
}

=head2 do_start_vm

  do_start_vm();

Checks the connection to the podman service, pulls the image if it is not local, creates the container and starts it.
Stores the container id in C<< $self->{container_id} >>.
Returns the container id on success.
Dies when the service is not reachable, when the image pull fails or when the container cannot be created or started.
Called by the backend base class, takes no arguments.

=cut

sub do_start_vm ($self, @) {
    bmwqemu::diag("\nChecking connection to podman service using socket: $self->{podman_conn_base}\n");
    my $ping_res = $self->podman_get('/info');
    die 'Podman connection failed' unless $ping_res->is_success;

    my $exists = $self->podman_get("/images/$self->{podman_image}/exists");
    unless ($exists->is_success) {
        bmwqemu::diag("Pulling image $self->{podman_image}");
        $agent->request_timeout(600);
        my $pull = $self->podman_post('/images/pull?reference=' . url_escape($self->{podman_image}));
        $agent->request_timeout(0);
        die join(' ', "Failed to pull image '$self->{podman_image}':", $pull->code, $pull->body)
          unless $pull->is_success;
    }

    my $create = $self->podman_post('/containers/create', {
            image => $bmwqemu::vars{PODMAN_IMAGE},
            name => 'openqa-' . $bmwqemu::vars{JOBTOKEN},
            command => ['sleep', 'infinity'],
    });
    die join(' ', 'Failed to create podman SUT:', $create->code, $create->body)
      unless $create->is_success;
    $self->{container_id} = $create->json->{Id};
    bmwqemu::diag("Podman container created: $self->{container_id}");
    $self->start_container;
    return ($self->{container_id});
}

=head2 do_stop_vm

  do_stop_vm();

Stops and removes the container, if one was created.
Returns nothing. Does nothing when no container exists.
Does not die when the removal fails, it logs a warning instead.

=cut

sub do_stop_vm ($self, @) {
    bmwqemu::diag("Stopping container");
    return unless $self->{container_id};
    my $delete = $self->podman_delete("/containers/$self->{container_id}?force=true");
    bmwqemu::fctwarn("Failed to delete container $self->{container_id}: " . $delete->code . ' ' . $delete->body) unless $delete->is_success;
}

=head2 podman_get

  podman_get('/containers/openqa-1/json');

Sends a GET request to the podman API.
Returns the response object (Mojo::Message::Response), for example C<< $res->json->{State}{Status} >>.
Croaks when the endpoint is missing.
Dies on connection errors. A non-2xx answer is returned and not treated as an error.

=over

=item * B<endpoint>: Path relative to the API base URL, starting with a slash. String.

=back

=cut

sub podman_get ($self, $endpoint) {
    croak "Missing mandatory argument: 'endpoint'" unless $endpoint;
    my $res = $agent->get("$self->{api}$endpoint")->result;
    bmwqemu::diag("\nGET $endpoint\nCODE: " . $res->code . "\nMESSAGE: " . $res->message . "\n");
    return $res;
}

=head2 podman_post

  podman_post('/containers/create' [, {image => 'name'}]);

Sends a POST request to the podman API, with an optional JSON body.
Returns the response object (Mojo::Message::Response), for example C<< $res->json->{Id} >>.
Croaks when the endpoint is missing.
Dies on connection errors. A non-2xx answer is returned and not treated as an error.

=over

=item * B<endpoint>: Path relative to the API base URL, starting with a slash. String.

=item * B<json>: Request body, sent as JSON. Hash reference. Default: no body.

=back

=cut

sub podman_post ($self, $endpoint, $json = undef) {
    croak "Missing mandatory argument: 'endpoint'" unless $endpoint;
    my %options;
    $options{json} = $json if $json;
    my $res = $agent->post("$self->{api}$endpoint" => %options)->result;
    bmwqemu::diag("\nPOST $endpoint\nCODE: " . $res->code . "\nMESSAGE: " . $res->message . "\n");
    return $res;
}

=head2 podman_delete

  podman_delete('/containers/openqa-1?force=true');

Sends a DELETE request to the podman API.
Returns the response object (Mojo::Message::Response), for example C<< $res->is_success >>.
Croaks when the endpoint is missing.
Dies on connection errors. A non-2xx answer is returned and not treated as an error.

=over

=item * B<endpoint>: Path relative to the API base URL, starting with a slash. String.

=back

=cut

sub podman_delete ($self, $endpoint) {
    croak "Missing mandatory argument: 'endpoint'" unless $endpoint;
    my $res = $agent->delete("$self->{api}$endpoint")->result;
    bmwqemu::diag("\nDELETE $endpoint\nCODE: " . $res->code . "\nMESSAGE: " . $res->message . "\n");
    return $res;
}

=head2 start_container

  start_container();

Starts the container that was created by L</do_start_vm>.
Returns a true value when the container is running. An already running container is not an error.
Dies when no container was created or when the start request fails.

=cut

sub start_container ($self) {
    my $id = $self->{container_id} or die 'No podman container to start';
    my $start = $self->podman_post("/containers/$id/start");
    # 304: container is already running
    die "Failed to start podman container $id: " . $start->code . ' ' . $start->body unless $start->is_success || $start->code == 304;
    bmwqemu::diag("Podman container started: $id");
    return 1;
}
1;
