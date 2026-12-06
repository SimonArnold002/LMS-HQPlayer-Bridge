package Plugins::HQPlayerBridge::Player;

# A virtual LMS player that drives HQPlayer over its XML control API.
#
# This module adds no audio stage of its own.  Both LMS and HQPlayer are pull
# engines: LMS hands a player a URL and the player fetches the bytes itself,
# and HQPlayer does exactly the same.  So the bridge only ever moves control
# messages, and hands HQPlayer a URL pointing back at LMS's own HTTP server.
#
# That is NOT the same as "LMS never touches the audio", and the difference
# matters: tier 3 is a LMS TRANSCODE of a format HQPlayer cannot decode, and
# tier 4's bytes run through LMS's streaming machinery.  Only tiers 1 and 5 are
# genuinely untouched.  See _resolveURL.
#
# We subclass Slim::Player::Player rather than Slim::Player::Squeezebox
# deliberately: everything that assumes a live SlimProto socket ($client->
# tcpsock) lives in Squeezebox and below, so starting from Player sidesteps
# all of it.  The same trick is what makes philippe44's LMS-Groups work.

use strict;
use warnings;

use base qw(Slim::Player::Player);

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Music::Info;
use Slim::Player::ProtocolHandlers;
use Slim::Player::ReplayGain;
use Slim::Utils::Network;
use Slim::Web::HTTP;          # forgetClient, for closeStream below
use Time::HiRes ();

use Plugins::HQPlayerBridge::Control;
use Plugins::HQPlayerBridge::Stream;

# Slim::Player::Client objects are BLESSED ARRAYS - Slim::Utils::Accessor
# stores each field in a numbered slot ($_[0]->[$n]), not a hash key.  So
# $client->{anything} is a fatal "Not a HASH reference", and every piece of
# per-player state has to be a declared accessor.  ('rw' switches on argument
# count, @_ == 2, so storing 0 and undef both work correctly.)
__PACKAGE__->mk_accessor( 'rw', qw(
    hqControl
    hqTier hqRate hqBits hqMime hqPathData hqTransport
    hqStarted hqExpectStop hqPosition hqLastStatus hqSeekOffset
    hqWanted hqReconcile hqForeign hqVolDb hqVolMin hqVolMax
    hqVolSent hqVolSentAt
    hqGen hqPlayAck hqURL hqPrevURL
    hqNext hqArmNext hqTrackNo hqTrackSerial hqStaleRun hqStartedAt hqFailRun
    hqItems hqSkipPending hqUnstopped
    hqArt
) );

my $log        = logger('plugin.hqplayerbridge');
my $serverPrefs = preferences('server');

# <Status/> is a SUBSCRIBE, not a poll: one is enough, after which HQPlayer
# streams status at roughly 1/s on its own.  So we never poll - we only keep a
# slow watchdog to re-subscribe if the stream ever dries up.
use constant STATUS_WATCHDOG => 10;

# How long a stop is held before it is reported as the end of the playlist, and
# ONLY while a hand-over is queued.  A gapless track boundary shows up as a
# transient state 0 that is byte-identical to a real one - see the end-of-track
# branch in _onStatus.  Observed at ~2s on engine 6.0.4: HQPlayer's own
# `Idle for tail` (2 s on the rig) then `Engine reinit` at a rate change,
# 2.07-2.31 s measured 2026-12-06.
#
# 10 s, NOT 3 (Simon 2026-12-06, "can we just up the timer"): HQPlayer looks
# after the DAC, and its own DAC resync can add to that pause. Expiry reloads
# the held track with Stop/PlaylistClear/PlaylistAdd/Play, so a wait shorter
# than HQPlayer's pause CUTS THE RESYNC OFF and restarts the track. A normal
# boundary is no slower: the wait ends at the PLAYING push that starts B.
#
# NEVER ABOVE STATUS_WATCHDOG (pinned in t_player.pl). Every <Status/>, the
# watchdog's own reply included, reaches _onStatus, and a stopped push re-arms
# this wait. The watchdog asks only after STATUS_WATCHDOG seconds of silence
# counted from the stop push itself, so at or below it this wait's FIRST
# expiry always comes first; above it, a stopped HQPlayer answering the
# watchdog would put the expiry off again and again. (Not a re-armed wait:
# see the paused case in _endOfStream.)
use constant END_GRACE => 10;

# How long after a track is confirmed playing a state 0 is treated as start-up
# noise rather than the end.  A tier 4 stream goes through LMS's transcoder, so
# HQPlayer reports PLAYING and then briefly STOPPED while the first bytes are
# still coming: measured at 0.33s live, which read as end-of-playlist and
# skipped the track outright.  A track cannot meaningfully end this fast, and
# one that did would simply be reported a push or two later.
use constant START_GRACE => 2;

# How long after HQPlayer ACKNOWLEDGES <Play/> it has to actually report playing
# before the load is called failed.
#
# THE HOLE THIS CLOSES. The ack means HQPlayer accepted the command, and
# `hqPlayAck` is set on the strength of it; `hqStarted` only latches when a
# <Status/> push reports state 2. Everything downstream is gated on hqStarted -
# `_endOfStream` opens `return unless $self->hqStarted` - so an ack that never
# becomes playback tells LMS NOTHING, for ever. It sits in `mode=play` with a
# frozen clock and the Eversolo's screen stays lit. That is the state every
# tier 4 bug fixed in 0.2.27 produced: the causes are gone, the gap was not.
#
# The <Play/> retry loop covers the ack never ARRIVING (~17s over 8 attempts).
# This covers the ack arriving and nothing happening after it.
#
# 10s is roughly 4x the worst legitimate delay: a track normally reports
# playing in ~0.33s, and the slowest known real case is a sample-rate change
# forcing an engine reinit at ~2.3s.
use constant START_DEADLINE => 10;

# How many CONSECUTIVE failed loads before the bridge stops the player instead
# of handing LMS another failure to skip past.
#
# THE HARM THIS BOUNDS. Every failed load is reported as PROBLEM_OPENING, LMS
# skips to the next track, and against a sick daemon that load fails the same
# way: measured live against an hqplayerd whose control thread had wedged, FIVE
# full Stop/Stop/PlaylistClear/PlaylistAdd cycles in UNDER ONE SECOND. The
# bridge does not CAUSE the wedge - the daemon throws on a bare <VolumeRange/>
# from an uninvolved host - but it hammers a daemon that is already sick, and
# turns one bad track into a race through the whole album.
#
# 3 is deliberately low. One failure is an ordinary bad track and LMS skipping
# it is right; three in a row with nothing playing in between is not a track
# problem, it is a link or a daemon problem, and skipping cannot fix either.
use constant FAIL_LIMIT => 3;

# HQPlayer reports state as an INTEGER, not a word - verified live 2026-08-26
# by driving a real track through Play/Pause/Stop and watching <Status/>.
use constant HQP_STOPPED => 0;
use constant HQP_PAUSED  => 1;
use constant HQP_PLAYING => 2;

# HQPlayer picks its decoder from the HTTP Content-Type, NOT from the filename
# - verified live: it refused a track with "clPlaylist::AddURI(): unknown mime
# type: audio/m4a" even though the URL ended in a sensible extension.  Its mime
# table (extracted from the binary) covers flac, wav, aiff, dsf/dff, wavpack,
# mpeg/mp3 and ogg, and contains NO m4a, mp4, aac or alac entry at all.
#
# So tier 1 is only usable for formats HQPlayer will actually accept; anything
# else has to go through LMS's transcoder on tier 3.  Keyed by LMS content_type.
my %HQP_PLAYS = map { $_ => 1 } qw(
    flc flac wav aif aiff dsf dff wvp wv mp3 mp2 ogg ogf
);

# LMS's internal content-type codes are not all valid filename extensions.  The
# extension still matters to LMS itself: downloadMusicFile only transcodes when
# the resolved type differs from the track's own, so a truthful extension keeps
# it a byte-for-byte passthrough.
#
# There is no MIME table any more.  It existed to fill the DIDL's
# <res protocolInfo>, and the load no longer goes over UPnP; HQPlayer decides
# by Content-Type and reports what it found back on the playlist item's own
# `mime` attribute (audio/x-flac, confirmed live).
my %EXT_FOR_TYPE = (
    flc => 'flac',
    aif => 'aiff',
    wvp => 'wv',
    ogf => 'ogg',
);

# ---------------------------------------------------------------------------
# Identity
# ---------------------------------------------------------------------------
sub new {
    my $class = shift;

    my $client = $class->SUPER::new(@_);

    $client->init_accessor(
        hqStarted    => 0,
        hqExpectStop => 0,
        hqPosition   => undef,
        hqTier       => undef,
        hqLastStatus => 0,
        hqSeekOffset => 0,
        hqWanted     => 'stop',
        hqReconcile  => 0,
        hqForeign    => 0,
        hqGen        => 0,
        hqPlayAck    => 0,
        hqNext       => undef,
        hqArmNext    => 0,
        hqTrackNo    => undef,
        hqTrackSerial=> undef,
        hqStaleRun   => 0,
        hqStartedAt  => 0,
        hqFailRun    => 0,
        hqArt        => undef,
        hqItems      => undef,
        hqSkipPending=> 0,
        hqUnstopped  => undef,
    );

    return $client;
}

sub model     { 'hqplayer' }
sub modelName { 'HQPlayer' }
sub formats   { qw(flc pcm aif mp3) }   # order is LMS's preference order

sub maxSupportedSamplerate { 768000 }

# TRAP: declaring flc first is NOT enough to be sent FLAC.
#
# Slim::Utils::Prefs::maxRate applies a bitrate cap when the maxBitrate client
# pref has never been set, and its default is by player family: wired
# Squeezeboxen and all SB2s get 0 (no limit), and EVERY OTHER PLAYER gets
# 320kbps.  This player is deliberately a Slim::Player::Player subclass rather
# than a Squeezebox (see the note on that choice above), so it lands in "every
# other player" and LMS transcodes to MP3 to fit the cap - a 750kbps Qobuz FLAC
# arrives at HQPlayer as MP3 320, and any tag the original carried, replaygain
# included, is gone with it.  VERIFIED against the live server 2026-08-28: with
# the pref unset the stream is MP3, and with it 0 the same endpoint answers
# Content-Type: audio/x-flac and a body starting `fLaC` + STREAMINFO.
#
# This is invisible in tier 1, which is a plain file download and never goes
# near the cap - which is why local playback always sounded right and only
# streaming was quietly downgraded.
#
# philippe_44's bridges do not need this: their players connect over slimproto,
# so LMS builds them as Squeezebox2 subclasses and the default gives them no
# limit for free.  We have to ask.
#
# Only when the pref has never been set.  A user who has deliberately chosen a
# limit owns that choice, and undef is exactly LMS's own "not been set yet".
sub initBitrateLimit {
    my $self = shift;

    my $cprefs = $serverPrefs->client($self);

    return if defined $cprefs->get('maxBitrate');

    $cprefs->set( 'maxBitrate', 0 );

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ': no bitrate limit was set - defaulting to unlimited, so LMS streams FLAC rather than transcoding to MP3' );

    return 1;
}

sub isPlayer          { 1 }
# Volume is shared with HQPlayer rather than owned by either side - see the
# volume() block below for the mapping and for both directions of the sync.
sub hasVolumeControl  { 1 }
sub hasDigitalOut     { 1 }
# DIRECT STREAMING - hand HQPlayer the SERVICE'S OWN final URL (tier 5).
#
# This used to be a flat 0, on the belief that HQPlayer could not fetch a URL
# containing a query string. THAT BELIEF WAS WRONG - disproven on the wire
# 2026-08-28; HQPlayer transmits query strings verbatim and plays the track,
# and merely STRIPS them from everything it reports. See CLAUDE.md.
#
# With that gone there is no reason to proxy a streaming service through LMS's
# player stream. LMS's own hook hands us the resolved, signed CDN URL, exactly
# as it does for a Squeezebox - Slim::Player::Squeezebox2::canDirectStream is
# these same few lines. Returning a URL makes Song::open set directstream(1)
# and open NO socket, so tier 4's one-stream-per-player limit does not apply
# and a streaming track can be pre-queued like a local one.
#
# THE GATING HAS TO BE HERE, NOT IN _resolveURL. Once Song::open has taken the
# direct branch there is no source socket to fall back to, so anything we
# cannot serve directly must be refused HERE and left to tier 4.
sub canDirectStream {
    my ( $client, $url, $song ) = @_;

    return 0 unless $song;

    my $handler = eval { $song->currentTrackHandler } or return 0;

    # A handler that parses the response headers itself (radio, ICY metadata)
    # expects the player to call back into directHeaders with what the server
    # said. A Squeezebox can: it makes the HTTP request. WE DO NOT - HQPlayer
    # fetches the URL and never tells us anything about the response. So those
    # stay on tier 4, where LMS opens the socket and sees the headers itself.
    return 0 if $handler->can('handlesStreamHeaders');

    # A SEEK OF THE TRACK ALREADY PLAYING DIRECT STAYS DIRECT (Simon,
    # 2026-12-04: "If the initial stream is 5 it should seek to 5 nothing
    # changes it got direct stream to start"). HQPlayer holds the whole file's
    # url and seeks inside it (<Seek>, _queueTrack), so the header LMS's own
    # policy wants for a byte seek is never needed here. The plugin is not
    # asked again: it already said direct for this stream. Asking it was how
    # a seek fell to tier 4 - Qobuz refused for the header, and TIDAL 1.11.0's
    # own canDirectStreamSong (for DASH) hid the HTTPS policy the old
    # bypass looked for. Only the SAME stream (its url is what HQPlayer was
    # given) and only while tier 5 is playing; anything else is decided below.
    my $seekUrl = eval { $song->seekdata ? $song->streamUrl : undef };
    if ( $seekUrl && ( $client->hqTier || 0 ) == 5 && $seekUrl eq ( $client->hqURL || '' ) ) {
        main::INFOLOG && $log->is_info && $log->info(
            $client->name . ": seek of the tier 5 stream - it stays direct ($url)" );
        return $seekUrl;
    }

    my $direct;
    my $checked = eval {
        $direct = $handler->can('canDirectStreamSong') ? $handler->canDirectStreamSong( $client, $song )
                : $handler->can('canDirectStream')     ? $handler->canDirectStream( $client, $url )
                :                                        undef;
        1;
    };
    if ( !$checked ) {
        $log->error( $client->name . ": could not evaluate direct streaming eligibility: $@" );
        return 0;
    }

    return 0 unless $direct && !ref $direct;

    # HQPlayer DOES NOT FOLLOW A 302 - the one half of the old rule that
    # survived. The url we hand over has to be the final one, so anything that
    # is not a plain http(s) address goes back to tier 4 rather than being
    # handed over and silently never fetched.
    return 0 unless $direct =~ m{^https?://};

    main::INFOLOG && $log->is_info && $log->info(
        $client->name . ": direct streaming - $url -> $direct" );

    return $direct;
}

# Qobuz and Tidal are HTTPS. HQPlayer does TLS: pointed at
# https://www.signalyst.com it returned a real 404 over the wire, not a
# connection error. LMS only consults this when the url redirects, but the
# answer is still yes.
sub canHTTPS         { 1 }
sub canDoReplayGain   { 0 }
sub needsWeightedPlayPoint { 0 }
# CONNECTED IS THE CONTROL LINK, as a Lyrion player's is its SlimProto socket.
# It used to be `tcpsock`, a literal 1, so a dead HQPlayer stayed listed as
# connected until it was forgotten 300s later - and Material lists ONLY
# connected players (server.js: `1==parseInt(i.connected)`), so a Lyrion
# player vanishes the moment its socket goes and this one did not. The
# disconnect/reconnect bookkeeping that goes with it is in Plugin::_onLinkState
# and Plugin::_onLinkProven.
#
# PROVEN, NOT MERELY ACCEPTED: hqplayerd accepts and then drops the socket
# whenever its endpoint is missing, on every retry. Counting the accept would
# blink the player in and out of the list each cycle - and restart a playing
# sync group each time, via playerActive. See Control::proven.
#
# `tcpsock` stays a literal 1: it is not a socket and nothing should treat it
# as one.
sub connected {
    my $ctl = $_[0]->hqControl;
    return $ctl && $ctl->proven ? 1 : 0;
}

# TRAP: BEFORE LMS 9.1, forgetClient DIES ON OUR tcpsock. It ends with
# `slimproto_close($client->tcpsock()) if defined $client->tcpsock()`
# (Client.pm, public/9.0 and 8.5), whose first call is
# Select::removeRead(1) -> IO::Select::_remove -> `${*$fh}{$slot}`: under
# `use strict` that is "Can't use string ("1") as a symbol ref" - AFTER the
# client has left %clientHash. 9.1 guards it
# (`ref $client->tcpsock eq "IO::Socket::INET"`); install.xml allows 8.0+.
# A forgotten player has no use for it, so clear it first.
#
# AND CLOSE THE CONTROL LINK HERE, not only in _teardown: the bridge's own
# _onForget only runs at the next notification pass, and until then the link's
# backoff reconnect is still scheduled - a forgotten player must not be proven
# again. (`client forget` runs playerInactive before this, whose <Stop/> used
# to start a connect at once on a dead link; Control::send now fails a command
# on a down link instead.)
sub forgetClient {
    my $self = shift;
    if ( my $ctl = $self->hqControl ) { $ctl->close }
    $self->tcpsock(undef);
    return $self->SUPER::forgetClient(@_);
}
sub opened            { undef }
sub signalStrength    { 100 }

# TRAP: A NON-SQUEEZEBOX PLAYER NEVER LETS GO OF ITS STREAMING SOCKET.
#
# Slim::Player::Client::closeStream is an EMPTY STUB, and the two places that
# would otherwise tidy up are both gated on the class:
# Slim::Player::Squeezebox has its own closeStream (which calls forgetClient),
# and sendStreamingResponse's stale-socket guard is written
# `$client->isa("Slim::Player::Squeezebox") && $httpClient != $client->streamingsocket`.
# We are deliberately neither, so BOTH pass us by.
#
# The result on tier 4: every re-load - a seek, a skip, the load at end of a
# held track - has HQPlayer open a SECOND connection while the first is still
# in LMS's write-select list pulling $client->nextChunk.  Two consumers draw
# from one chunk queue, each gets half the bytes, and what reaches HQPlayer is
# not a FLAC stream.  LIVE 2026-08-28: a seek mid-track played on for a moment
# and then stopped dead with an empty HQPlayer playlist, LMS still reporting
# `play` at a frozen position - no error anywhere, because nothing had failed.
#
# Same fix Squeezebox uses: drop the old socket and flush what was queued for
# it, so the new connection starts on a clean stream.
sub closeStream {
    my $self = shift;

    Slim::Web::HTTP::forgetClient($self);

    # A sized tier 4 stream is served by OUR writer, not LMS's (Stream.pm):
    # its connections go here too.
    Plugins::HQPlayerBridge::Stream->dropFor($self);

    @{ $self->chunks } = ();

    return;
}

# An empty chunk is LMS's end-of-stream marker, and sendStreamingResponse acts
# on it by dropping the connection WITHOUT logging an error - so a stream that
# ends before it starts leaves no trace on either side.  It cost a long
# afternoon to find; say so when it happens.
#
# This is not a hot path in disguise: an empty chunk is by definition the last
# one of a stream, so this logs at most once per track.
sub nextChunk {
    my $self = shift;

    my $ref = $self->SUPER::nextChunk(@_);

    if ( defined $ref && !length($$ref) ) {
        main::INFOLOG && $log->is_info && $log->info( $self->name
            . ': end-of-stream marker read from the chunk queue - LMS will now drop the connection' );
    }

    return $ref;
}

# HQPlayer owns the real buffer, so we can never report a true fill level.
#
# TRAP: this is NOT a free-choice constant.  usage() is bufferFullness /
# bufferSize, and _CheckPaused stops the source stream outright when a paused
# remote track sits on a buffer over 98% full (LMS bug 10645 - the point is to
# release a remote connection LMS no longer needs).  HQPlayer keeps pulling
# from us the whole time it is paused, so for this player the answer to "is it
# safe to close the stream" is always no.  Report a buffer that is healthy but
# never full.
sub bufferSize     { 128 * 1024 }
sub bufferFullness { 96 * 1024 }
sub bytesReceived  { 0 }

# Sync with hardware players is out of scope - we do not own the clock.
sub playPoint     { undef }
sub startAt       { 1 }
sub resumeAt      { 1 }
sub skipAhead     { 1 }
sub pauseForInterval { 1 }

# flush() is NOT a stub any more - see the gapless section below.  It was one
# for as long as HQPlayer's playlist only ever held the track that was
# playing; now that a second one can be sitting behind it, LMS discarding the
# track it handed us early has to reach HQPlayer's playlist too.

# ---------------------------------------------------------------------------
# The control link, wired up by Plugin.pm
# ---------------------------------------------------------------------------

sub _send {
    my ( $self, $cmd, $cb, $opts ) = @_;

    my $ctl = $self->hqControl;

    if ( !$ctl ) {
        $log->warn( $self->name . ': no control link, dropping ' . $cmd );
        $cb->( undef, undef ) if $cb;
        return;
    }

    $ctl->send( $cmd, $cb, $opts );

    return;
}

# ---------------------------------------------------------------------------
# Track resolution - two URL tiers.  Never a filesystem path: HQPlayer's view
# of the library mount will not match LMS's, and reconciling the two would
# need exactly the per-install configuration this plugin exists to avoid.
# ---------------------------------------------------------------------------
sub _serverBase {
    my $self = shift;

    my $host = Slim::Utils::Network::serverAddr();
    my $port = $serverPrefs->get('httpport') || 9000;

    return "http://$host:$port";
}

sub _resolveURL {
    my ( $self, $song ) = @_;

    my $base = $self->_serverBase;

    my $track = eval { $song->currentTrack() };

    if ( $track && !Slim::Music::Info::isRemoteURL( $track->url ) ) {
        my $id = eval { $track->id };
        my $ct = eval { $track->content_type } || '';

        if ($id) {
            if ( $HQP_PLAYS{$ct} ) {
                my $ext = $EXT_FOR_TYPE{$ct} || $ct;

                # Tier 1 - original file bytes straight from LMS, tags and
                # embedded artwork intact, range-seekable, native DSD included.
                # The extension resolves back to the track's own type, so LMS
                # compares equal and streams it through without transcoding.
                $self->hqTier( 1 );

                my $url = $base . '/music/' . $id . '/download' . ( $ext ? ".$ext" : '' );

                main::INFOLOG && $log->is_info && $log->info(
                    $self->name . ": tier 1 (native passthrough) $url" );

                return $url;
            }

            # TIER 3 - a local file in a format HQPlayer cannot decode, asked
            # for AS FLAC so LMS transcodes it on the way out.
            #
            # IT CANNOT GO STRAIGHT TO /music/<id>/download.flac, AND THE
            # REASON IS HTTP, NOT AUDIO.  A transcode has no known length, so
            # LMS frames it `Transfer-Encoding: chunked` for an HTTP/1.1
            # client - and HQPLAYER DOES NOT DE-CHUNK.  It reads the chunk-size
            # lines as audio and its FLAC decoder tears itself apart on them:
            #
            #   ReadFLACErrorCB(): lost sync
            #   ReadFLACErrorCB(): unparseable stream
            #   ReadFLACErrorCB(): CRC error
            #
            # Reported as garbled mp4 playback 2026-08-28.  A native file gets
            # `Content-Length` and no chunking, which is why tier 1 was fine.
            #
            # THE FILE ITSELF IS PERFECT - that is what makes this so easy to
            # get wrong.  Downloaded with curl (which de-chunks silently) the
            # transcode is a valid FLAC: right rate, right duration, and a
            # 0.9998 loudness-envelope correlation against the original m4a.
            # Nothing about the audio is wrong; only the framing is.
            #
            # AND `state`, `process_speed` AND `input_fill` ALL LOOK HEALTHY
            # WHILE IT HAPPENS.  This tier was once called "verified" on the
            # strength of exactly those three numbers.  They do not tell you
            # the decoder is failing - only hqplayerd's own log does.
            #
            # 0.2.31 fixed the framing by routing this tier through the tier 4
            # player-stream endpoint, and that cost it gapless: there is one
            # player stream per player, so a pre-queued track would fight the
            # one playing.  It is served on its own route instead, which is
            # LMS's OWN download path with the request declared HTTP/1.0 so
            # that single `if` does not chunk it.  Correct audio AND a seamless
            # join - see the tier 3 section of Stream.pm.
            $self->hqTier( 3 );

            my $url = Plugins::HQPlayerBridge::Stream->downloadUrlFor( $base, $id, 'flac' );

            main::INFOLOG && $log->is_info && $log->info( $self->name
                . ": tier 3 ('$ct' is not in HQPlayer's mime table - LMS transcodes to FLAC,"
                . " served unchunked on the plugin's own download route) $url" );

            return $url;
        }
    }

    # TIER 5 - DIRECT. LMS has taken the direct-streaming branch for this song,
    # which means canDirectStream above returned the service's own final URL and
    # Song::open stored it on the song and opened NO socket. Hand that straight
    # to HQPlayer: no proxy hop, no transcode, and every track has a url of its
    # own, so it can be pre-queued for a real gapless hand-over.
    #
    # Read it off the SONG rather than asking the handler again - LMS may have
    # adjusted it (Song::open replaces streamUrl on a redirect retry), and the
    # song is what LMS believes it is streaming.
    if ( eval { $song->directstream } ) {

        my $url = eval { $song->streamUrl } || '';

        if ( $url =~ m{^https?://} ) {
            $self->hqTier( 5 );

            main::INFOLOG && $log->is_info && $log->info(
                $self->name . ": tier 5 (direct from the service) $url" );

            return $url;
        }

        # Should not happen - canDirectStream refused anything else - but a
        # direct song with no usable url has no socket to fall back to either,
        # so say so loudly rather than handing over an empty uri.
        $log->error( $self->name
            . ": direct streaming was accepted but the song has no usable url ('$url')" );
    }

    # TIER 4 - anything genuinely remote (Qobuz, Tidal, Deezer, radio), which
    # has no local file to serve, so the bytes have to come off LMS's own
    # player stream.
    #
    # The plugin serves the player stream on a path of its own and hands the
    # socket to the same machinery /stream.mp3 uses - see Stream.pm. The path
    # gives every track a unique identity and avoids inheriting the player
    # endpoint's URL shape. HQPlayer DOES support query strings; that older
    # explanation was disproved on the wire when tier 5 sent signed service
    # URLs verbatim. It still does not follow a 302, so any URL handed to it
    # must be final.
    #
    # GAPLESS ON THIS TIER WAITS FOR THE STREAM TO BE WHOLE: a client has one
    # streaming socket, and arming a hand-over moves LMS on to the next song's
    # source. A sized FLAC stream (Stream.pm) is read to its end long before it
    # plays out (freewheel), and from then _armNextTrack arms it as tier 5.
    $self->hqTier( 4 );

    my $url = Plugins::HQPlayerBridge::Stream->urlFor( $self, $base, $song );

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ": tier 4 (plugin stream endpoint) $url" );

    return $url;
}

# WRITE EVERY ATTRIBUTE, THE WAY SIGNALYST'S OWN CLIENT DOES.
#
# `clControlInterface::playlistAdd` takes six parameters and writes ALL of them
# every time, defaults included:
#
#   playlistAdd(uri, queued=false, clear=false, metadata={}, startStream=false,
#               freeWheel=false)
#   -> <PlaylistAdd uri=".." queued="0" clear="0" start="0" freewheel="0">
#
# We were sending `uri` and `queued` (append) or `uri queued clear` (load) and
# leaving `start` and `freewheel` off entirely, so HQPlayer applied whatever its
# own defaults are. THIS REPO HAS BEEN BITTEN BY AN OMITTED ATTRIBUTE BEFORE -
# the `<Status/>` subscribe flag - so match the vendor and say what we mean.
#
# `start` is deliberately 0: the load sends a separate <Play/> afterwards, and
# the four-command ordering is what stopped the daemon crashing (see the
# mixed-channel note). Making the append start playback is a behaviour change,
# not an explicitness fix, so it is not made here.
#
# FREEWHEEL IS ON. It makes the reader fetch a track as fast as it can rather
# than at playback rate, and it is Signalyst's default on new installations -
# Simon's install predates that, so it is off on every surface here
# (`<upnp freewheel="0"/>`, no HQPLAYER_STREAM_FREEWHEEL, and we never sent the
# attribute). The point of it is riding out network trouble, which matters for
# tiers 4 and 5.
#
# It also has to be watched against the early-advance problem: fetch-fast is the
# condition tier 1 already runs under, and tier 1 is the tier that reports
# `End of track` 2-7s before the audio ends. If freewheel spreads that to the
# other tiers, this is where to look first.
use constant HQP_FREEWHEEL => 1;

sub _addAttrs {
    my ( $self, $url, $queued ) = @_;

    my $e = \&Plugins::HQPlayerBridge::Control::escape;

    return join ' ',
        'uri="'       . $e->($url) . '"',
        'queued="'    . ( $queued ? 1 : 0 ) . '"',
        # clear IS IGNORED by HQPlayer (it answers OK and appends anyway), which
        # is why the load sends an explicit <PlaylistClear/>. Written as 0 to
        # match the vendor rather than as a request we know is not honoured.
        'clear="0"',
        'start="0"',
        'freewheel="' . HQP_FREEWHEEL . '"';
}

# Build the <metadata/> child that rides along with PlaylistAdd.
#
# PlaylistAdd is written as an open/close pair rather than self-closing because
# it HAS a body, and that body is where metadata goes.  This was missed for a
# long time: probing the attributes of PlaylistAdd itself found nothing, so the
# load was routed over UPnP for months on the belief that DIDL was the only
# channel that could carry a cover.  It is not.
#
# ARTWORK IS CAPPED AT ART_SIZE ON BOTH ROUTES - see _coverURL and _remoteArt.
# The endpoint's display is the consumer, and it has to hold whatever is sent;
# Simon's read on the Eversolo is that it does not like anything larger.  A
# LOCAL cover is LMS's own resize; a REMOTE one goes through LMS's image proxy,
# so the endpoint fetches every cover from LMS on the LAN.
use constant ART_SIZE => '600x600';

# THE ARTWORK FIELD IS `cover`, AND IT TAKES A PLAIN URL.  Verified against the
# live daemon (engine 6.0.4) on 2026-08-28 by writing an item both ways and
# reading it back with <PlaylistGet picture="1"/>.  The two are byte-identical:
#
#   <metadata cover="http://.../cover.jpg"/>   -> cover="http://.../cover.jpg"
#   SetAVTransportURI + <upnp:albumArtURI>     -> cover="http://.../cover.jpg"
#
#   both -> picture="aHR0cDovLzE5Mi4xNjguMS4yMzQ6OTAwMC9tdXNpYy81MTQ0NjFjZS9jb3Zlci5qcGc="
#
# HQPlayer base64-encodes the URL into `picture` ITSELF.  Handing it base64
# gets that base64 encoded a second time (68 chars in, 92 chars back), so pass
# the URL exactly as it is.
#
# These were all tested and DO NOT work - do not re-test them:
#
#   picture="<url>"  picture="<base64 url>"  albumArtURI="..."  art="..."
#   a <picture> child element inside <metadata>
#
# song/artist/album are merged with, not overridden by, HQPlayer's own tag
# decode: it fills in albumartist, date, bitrate and bits from the file while
# keeping the three fields set here.  The item also carries album_artist, date,
# genre, composer and performer if there is ever a reason to set them.
sub _metadata {
    my ( $self, $song, $item ) = @_;

    my $track = eval { $song->currentTrack() } or return '<metadata/>';
    my $e = \&Plugins::HQPlayerBridge::Control::escape;

    # Deliberately the same four fields the DIDL carried, and no more: this is
    # the set that was proven equivalent end to end.
    # `length` IS ACCEPTED, IN SECONDS, AND IT IS WHY HQPLAYER'S UI SHOWED NO
    # DURATION.  HQPlayer does NOT probe an http:// item for its duration when
    # it accepts it - a bridge-added track came back from <PlaylistGet/> with
    # length="0" (and rate/bits/channels/bitrate all 0 too).  The old UPnP path
    # filled it in because DIDL carries <res duration="">; the XML path has to
    # be told.  Verified live 2026-08-28: length="12.7" reads back as
    # length="13" on the playlist item and length="12.699" on <Status/>.
    my $secs = eval { $track->secs };

    # A REMOTE TRACK CARRIES ALMOST NOTHING ON THE TRACK ROW ITSELF.
    #
    # `artistName` and `albumname` are populated for a library track, but for
    # Tidal/Qobuz/Deezer they come back EMPTY - that metadata lives with the
    # protocol handler, which is where LMS's own displays get it from. The
    # result was a Tidal track reaching HQPlayer as song + cover + length and
    # nothing else: no artist, no album, on the endpoint's screen.
    #
    # `_coverURL` already asked the handler, which is exactly why the artwork
    # was right while the text beside it was blank. Ask once, here, and let
    # both use it.
    #
    # THE HANDLER WINS, IT IS NOT A FALLBACK. On RADIO the track row DOES have
    # a title and it is the wrong one - it is the STATION. Reported live
    # 2026-08-28 on Radio Paradise:
    #
    #   track row      title = 'Main Mix - FLAC Interactive'   <- the station
    #   handler        title = 'Road to Joy'                   <- the track
    #
    # Artist and album looked fine there only because the row had neither and
    # fell through. Preferring the row is wrong for every remote track; it just
    # takes a stream whose row title is populated to show it. _handlerMeta
    # returns {} for a local track, so the library path is untouched.
    my $meta = $self->_handlerMeta($track);
    my $gain = $self->_replayGain( $song, $track );

    my $title  = $meta->{title}  || eval { $track->title }      || '';
    my $artist = $meta->{artist} || eval { $track->artistName } || '';
    my $album  = $meta->{album}  || eval { $track->albumname }  || '';
    my $cover  = $self->_coverURL( $track, $meta ) || '';

    # Service handlers populate their metadata caches asynchronously. A
    # pre-queued track can therefore have a perfectly good album identity but
    # briefly no artwork, and PlaylistAdd is the only chance to give HQPlayer
    # a cover. Keep the last confirmed cover only when this item is the SAME
    # ALBUM. Never carry it into a different album (or across an unknown one),
    # which would replace a short blank with the wrong artwork.
    #
    # THE KEY IS THE ALBUM, NOT THE ARTIST.  Keying on the artist as well would
    # look stricter and would in fact break the case the feature is for: on a
    # compilation the track artist changes from one track to the next while the
    # album does not, so every hand-over inside a Various Artists album would
    # decline its own cover.  What tells two same-named albums apart is the
    # album id, which _handlerMeta carries wherever the service publishes one.
    # AN ALBUM ID IS NOT A GLOBAL IDENTIFIER, AND NEITHER IS A TITLE.
    #
    # Qobuz's `albumId` and Tidal's `album_id` are drawn from SEPARATE
    # identifier spaces, so two services may legitimately publish the same
    # value for unrelated albums - and the id test in _artMatch short-circuits
    # AHEAD of the album name, so a collision overrides even a different title.
    # The name half collides far more easily: Deezer and Spotty publish no id
    # at all, so any album title shared across two services matched on the name
    # alone and one service's cover landed on another's album.
    #
    # The url scheme is what tells the spaces apart. It costs nothing, it is
    # already on the track, and it is stable across an album because an album
    # is served by ONE service - so this cannot break the compilation case the
    # album key exists for. See _artMatch, where a difference is a veto.
    my ($svc) = ( eval { $track->url } || '' ) =~ m{^([A-Za-z][\w.+-]*)://};

    my $art = {
        svc   => defined $svc ? lc $svc : undef,
        id    => $meta->{albumId},
        album => $album,
        cover => $cover,
    };

    if ( $cover eq '' ) {
        my $reuse = $self->_reusableArt($art);

        if ( defined $reuse ) {
            $cover = $art->{cover} = $reuse;

            main::DEBUGLOG && $log->is_debug && $log->debug(
                $self->name . ": reusing confirmed artwork for album '$album'" );
        }
    }

    # ONE value out, not two loose ones: the caller cannot half-copy a triple
    # it never takes apart.  See _rememberArt.
    $item->{art} = $art if ref $item eq 'HASH';

    my @f = (
        song   => $title,
        artist => $artist,
        album  => $album,
        cover  => $cover,
        # Guarded rather than defaulted: a zero length is worse than none - it
        # is what the UI was already showing.
        ( $secs && $secs > 0 ? ( length => $secs ) : () ),
        # `album_gain` IS THE ONE, AND IT IS THE ONLY ONE.  Isolated against
        # the live daemon 2026-08-30 by playing ONE local FLAC whose own tag
        # is -8.61 dB and watching what HQPlayer actually applied:
        #
        #   album_gain="-15"                 -> -15 dB   (OVERRODE the tag)
        #   track_gain="-11"                 -> -8.61 dB (ignored, tag won)
        #   album_gain="-15" track_gain="-11"-> -15 dB   (album_gain wins)
        #   gain="-4.07"                     -> ignored  (0.2.36, on the wire)
        #   adaptive_volume="-20", both as a metadata attribute AND as a
        #     PlaylistAdd attribute          -> ignored
        #
        # So `gain` is a REPORT, not an input: <Status/> echoes back whatever
        # HQPlayer read out of the file, which is why it looked settable.
        # <SetAdaptiveVolume> cannot carry a figure either - it answered
        # `clString::ToUInt(): not an integer '-4.07'`.
        #
        # AND THE REASON track_gain IS IGNORED IS NOT AN API QUIRK: album gain
        # is HQPlayer's ONLY replaygain mode.  See assertRepeatOff below -
        # `playlist_album_gain` in ~/.hqplayer/hqplayerd.xml is the single
        # switch, and `clPlaylist::GetAlbumGain()` is the only reader.  There
        # is no track-gain path for a track_gain attribute to feed.
        #
        # IT THEREFORE DEPENDS ON THAT SWITCH BEING ON.  It is on by default and
        # a user wanting replaygain has it on, but if album_gain is ever
        # observed doing nothing, check `playlist_album_gain="1"` before
        # looking anywhere else.
        #
        # LMS has already decided album vs track (Smart Gain compares playlist
        # neighbours; a service handler's trackGain does its own equivalent),
        # so whichever kind of figure it settled on goes in album_gain - that
        # is simply the channel HQPlayer listens to, not a claim about which
        # kind of gain it is.
        #
        # THIS OVERRIDES THE FILE'S OWN TAGS, which is why the attribute is
        # omitted entirely rather than defaulted when LMS has no figure - see
        # _replayGain. Sending 0.00 to mean "nothing to apply" would replace a
        # local file's own correct tag with unity.
        ( defined $gain ? ( album_gain => sprintf( '%.2f', $gain ) ) : () ),
    );

    # $xml, not $meta: $meta above is the handler's metadata HASH and is still
    # in scope. Reusing the name shadowed it and warned on every load, which
    # is noise that can hide a real warning.
    my $xml = '<metadata';

    while ( my ( $k, $v ) = splice( @f, 0, 2 ) ) {
        next if $v eq '';
        $xml .= ' ' . $k . '="' . $e->($v) . '"';
    }

    return $xml . '/>';
}

# The ReplayGain figure to hand HQPlayer, or undef to send nothing.
#
# WHAT LMS SAYS IS WHAT HQPLAYER GETS. The figure goes out verbatim - no
# headroom compensation, no clipping ceiling, no boost trimming, and no unity
# assertion when there is nothing to send. LMS has already done the work: it
# picked album vs track gain (Smart Gain compares playlist neighbours; a service
# handler's trackGain does its own equivalent) and it has already applied its own
# clip prevention where it applies one. Second-guessing that figure is what
# 0.2.39-0.2.48 did, and every attempt landed somewhere other than the target the
# user asked for.
#
# EVERY TIER BEHAVES IDENTICALLY - local and streaming alike. A figure from LMS
# is sent; no figure from LMS means no album_gain attribute at all, so HQPlayer
# is left to read a local file's own REPLAYGAIN tags exactly as it would without
# this plugin. That is the rule Simon set 2026-08-31: "all tiers operate the
# same, no replay gain provided by LMS no Adaptive Gain added".
#
# NOTHING IS READ FROM HQPLAYER TO SCALE THIS. The convolution gain compensation
# was scraped from hqplayerd's log for 0.2.44-0.2.48 and added back on the
# reasoning that HQPlayer applies its headroom on top of ours. That whole
# mechanism is gone as of 0.2.49 - do not reintroduce it, and do not reach for
# the peak either. If normalised playback comes out quieter than expected, that
# is HQPlayer's own headroom doing its job and it is the user's setting to
# adjust, not ours to cancel out.
#
# WHY THE VALUE IS READ PER QUEUE EVENT AND NEVER CACHED AGAINST THE TRACK: the
# figure is context-sensitive. The same track is legitimately -4.07 inside its
# album and something else in a mixed playlist. $song->replayGain for the track
# being started - StreamingController computes it and stores it just before
# calling play() - and fetchGainMode directly for one being PRE-QUEUED, which
# has not reached that point yet.
sub _replayGain {
    my ( $self, $song, $track ) = @_;

    my $url = eval { $track->url } || '';

    return undef unless $url;

    my $raw  = eval { $song->replayGain };
    my $gain = $raw;

    $gain = eval { Slim::Player::ReplayGain->fetchGainMode( $self, $song ) }
        if !defined $gain;

    # NO FIGURE MEANS NO ATTRIBUTE, on every tier. LMS hands back nothing when
    # the user has replay gain switched OFF (`fetchGainMode` returns undef for
    # `replayGainMode = 0`) or when the track simply has no data, and in both
    # cases the honest answer is to say nothing at all. Asserting 0.00 here
    # would override a local file's perfectly good REPLAYGAIN tag with unity,
    # silently disabling HQPlayer's own `playlist_album_gain` for a user who
    # never asked LMS to do this.
    return undef if !defined $gain || $gain !~ /^\s*-?[0-9]*\.?[0-9]+\s*$/;

    main::INFOLOG && $log->is_info && $log->info( $self->name
        . sprintf( ': replay gain %s -> %.2f dB for %s',
            ( defined $raw ? $raw : 'none' ), $gain, $url ) );

    return $gain;
}

# What the protocol handler knows about a remote track, normalised.
#
# This is the ONLY source for a streaming track's artist and album: the track
# row has neither. Returns {} for a local track, so callers can read it
# unconditionally and let the track's own accessors win.
#
# The value of a field is usually a plain string, but a handler is free to hand
# back an object or a hash for artist/album, so unwrap the obvious shapes
# rather than stringifying a reference into the metadata HQPlayer displays.
sub _handlerMeta {
    my ( $self, $track ) = @_;

    my $url = eval { $track->url } || '';

    return {} unless $url && Slim::Music::Info::isRemoteURL($url);

    my $handler = Slim::Player::ProtocolHandlers->handlerForURL($url);

    return {} unless $handler && $handler->can('getMetadataFor');

    my $meta = eval { $handler->getMetadataFor( $self, $url ) } || {};

    return {} unless ref $meta eq 'HASH';

    my %out;

    for my $k (qw( title artist album )) {
        my $v = $meta->{$k};

        # radio puts the whole "Artist - Title" line here
        $v = $meta->{remote_title} if !defined $v && $k eq 'title';

        if ( ref $v eq 'HASH' )  { $v = $v->{name} }
        elsif ( ref $v )         { $v = eval { $v->name } }

        $out{$k} = $v if defined $v && !ref $v && $v ne '';
    }

    # the artwork keys, left exactly as _coverURL expects them
    $out{$_} = $meta->{$_} for grep { defined $meta->{$_} } qw( cover coverart icon artwork_url );

    # THE ALBUM ID, WHERE THE SERVICE PUBLISHES ONE.  This is read straight off
    # the hash getMetadataFor already returned - it is not a reach into any
    # plugin's internals, and a service that does not publish it simply has
    # none here.  Verified 2026-07-25 by reading each plugin's source:
    #
    #   Qobuz   `albumId`   - API/Common.pm precacheTrack, cached during play
    #   Tidal   `album_id`  - API.pm cacheTrackMetadata
    #   Deezer  none        - getMetadataFor flattens album to its title first
    #   Spotty  none        - album is built as a plain string
    #
    # It is the exact half of the artwork key (see _artMatch): where BOTH
    # sides have one, two albums of the same NAME are still told apart.
    for my $k (qw( albumId album_id albumid )) {
        my $v = $meta->{$k};
        next if !defined $v || ref $v || $v eq '';
        $out{albumId} = $v;
        last;
    }

    return \%out;
}

sub _coverURL {
    my ( $self, $track, $meta ) = @_;

    my $url = eval { $track->url } || '';

    # Remote tracks (Qobuz, Tidal, radio...) have a NEGATIVE track id and no
    # coverid, so /music/<id>/cover.jpg cannot resolve them - it returns the
    # "no artwork" placeholder.  Their artwork comes from the protocol handler,
    # and it is usually already an /imageproxy/ path, which is exactly what the
    # image proxy is for.
    if ( $url && Slim::Music::Info::isRemoteURL($url) ) {

        # _metadata has usually asked already; only pay for it again if not.
        $meta ||= $self->_handlerMeta($track);

        my $art = $meta->{cover} || $meta->{coverart} || $meta->{icon} || $meta->{artwork_url};

        return $art ? $self->_remoteArt($art) : undef;
    }

    # Local track: the direct route serves the real file.
    #
    # NOTE: do NOT wrap this in Slim::Web::ImageProxy::proxiedImage.  The image
    # proxy is for REMOTE artwork; handed a local LMS path it returns the
    # placeholder instead of the cover, which is the blank icon that showed up
    # on the endpoint.
    my $id = eval { $track->coverid } || eval { $track->id } or return undef;

    # ASK FOR A BOUNDED SIZE.  A bare `cover.jpg` serves the STORED ORIGINAL,
    # whatever that happens to be - measured on Simon's library 2026-09-11, the
    # largest is 3000x3000 / 8.33 MB, and the endpoint has to hold it.  The
    # same cover at ART_SIZE is 36 KB.  Nothing downstream asked for the
    # original: HQPlayer hands the URL to the endpoint's display.
    #
    # THE MODE LETTER IS NOT DECORATION, and the two obvious ones are wrong:
    #   _o  fit inside the box, aspect preserved   <- this
    #   _m/_p  pad to a forced square with black bars, and the padding made
    #          the file SIX TIMES larger in the measurement
    #   a bare `cover_600` (no `x<height>`) silently serves the original -
    #          it looks like it works and caps nothing
    #
    # LMS resizes on demand and caches the result, so this costs one resize per
    # album, once.
    return $self->_serverBase . '/music/' . $id . '/cover_' . ART_SIZE . '_o.jpg';
}

# A remote track's cover, served by LMS's image proxy at ART_SIZE.
#
# THE ENDPOINT FETCHES FROM LMS ON THE LAN, NOT FROM THE SERVICE.  Handed the
# service's own URL, the endpoint had to resolve and open HTTPS to a CDN on the
# internet at every track change; a local cover is one plain-HTTP request to
# LMS.  Reported 2026-09-14: artwork gaps on the Eversolo are more common on
# streaming, and the cover itself is not the difference - measured, Qobuz's is a
# 600x600 baseline JPEG of 21 KB, smaller than the local one.  The route is.
#
# It also caps every service at ART_SIZE, which the local route already was.
# Qobuz serves 600, but Tidal hands out 1280x1280 and the others are unchecked.
#
# proxiedImage is LMS's own: `/imageproxy/<uri_escape_utf8(url)>/image<ext>`,
# ext taken from the source URL.  The size goes in before the ext, the same
# spec Material uses.  Verified live 2026-09-14 on a Qobuz cover: 200,
# image/jpeg, 600x600 / 26 KB in 16-70 ms.  With an EXTERNAL image proxy
# configured LMS still fetches server-side and answers 200 itself - it does not
# redirect, which matters because HQPlayer does not follow a 302.
#
# Required at call time and never assumed: a server without the web stack has no
# proxy, and then the cover goes out as the service URL, exactly as before.
#
# A DEAD COVER COMES BACK AS LMS's radio.png, NOT AS AN ERROR - accepted
# 2026-09-17, Simon's call.  The proxy answers a failed fetch with 200 and its
# own placeholder (9.1 has the status line commented out), so the endpoint shows
# a radio icon where it used to show nothing, and nothing here sees the miss.
sub _remoteArt {
    my ( $self, $art ) = @_;

    my $base = $self->_serverBase;
    my $path = $art;

    if ( $art =~ m{^https?://} ) {
        if ( index( $art, "$base/" ) == 0 ) {
            # already on this server - work on its path, never proxy LMS itself
            $path = substr( $art, length $base );
        }
        else {
            my $proxied = eval {
                require Slim::Web::ImageProxy;
                Slim::Web::ImageProxy::proxiedImage($art);
            };

            return $art unless defined $proxied && $proxied =~ m{^/imageproxy/};

            $path = $proxied;
        }
    }

    $path = "/$path" unless $path =~ m{^/};

    # Only a proxy path takes a size spec.  Any spec already there is REPLACED,
    # not stacked: `image_300x300_f.jpg` becomes `image_600x600_o.jpg`.  `_o`
    # for the same reason as the local route - fit, no padding.
    #
    # THE EXT IS THE OUTPUT FORMAT, AND `.png` MAY BE A GUESS.  proxiedImage
    # falls back to `.png` when the source URL names no image type, and the
    # proxy then re-encodes to whatever the ext says.  Spotify's covers have no
    # ext: measured live 2026-09-17, an 8 KB 300x300 JPEG came back as a 26 KB
    # PNG, and as a 7 KB JPEG when asked for `.jpg`.  So a guessed `.png` asks
    # for `.jpg`, the same as the local route.  The test is LMS's own, on the
    # escaped URL (`.` is never escaped); a source that IS a png stays one.
    if ( $path =~ m{^(/imageproxy/([^/]+)/image)(?:_[^/.]*)?(\.[A-Za-z]+)$} ) {
        # copied out first: the ext test below is a match, and resets $1..$3
        my ( $head, $src, $ext ) = ( $1, $2, $3 );

        $ext = '.jpg' if $ext eq '.png' && $src !~ /\.(?:jpg|jpeg|png|gif)/;

        $path = $head . '_' . ART_SIZE . '_o' . $ext;
    }

    return $base . $path;
}

# --- artwork continuity -----------------------------------------------------
#
# ONE CONCEPT, ONE CARRIER.  "The artwork of the last item HQPlayer confirmed,
# and the album identity it belongs to" lives in `hqArt` and nowhere else, and
# it is written ONLY through _rememberArt and read ONLY through _reusableArt.
# This was first written as two parallel accessors written at three sites with
# the storage rule repeated at none of them, and the two ways that went wrong -
# storing an empty pair, and matching on a bare album name - are exactly what
# these two subs exist to make unrepeatable.
#
# The shape is { id => ..., album => ..., cover => ... }, or undef.

# A usable field, or undef.  Everything here arrives from a service handler,
# so an undef, a blank and a stray reference all have to read the same way.
sub _artField {
    my ( $self, $art, $k ) = @_;

    return undef unless ref $art eq 'HASH';

    my $v = $art->{$k};

    return ( defined $v && !ref $v && $v ne '' ) ? $v : undef;
}

# What identifies an album, most exact first.  Returns undef when there is
# nothing trustworthy to key on at all - which is what stops radio, and any
# item whose handler has not answered yet, from anchoring or inheriting art.
sub _artKey {
    my ( $self, $art ) = @_;

    # Namespaced, so the key READS as the identity _artMatch actually enforces.
    my $svc = $self->_artField( $art, 'svc' );
    my $ns  = defined $svc ? "$svc:" : '';

    my $id = $self->_artField( $art, 'id' );
    return "${ns}id:$id" if defined $id;

    my $album = $self->_artField( $art, 'album' );
    return "${ns}album:$album" if defined $album;

    return undef;
}

# Are these the same album?
#
# THE ID WINS ONLY WHEN BOTH SIDES HAVE ONE.  Qobuz and Tidal publish the album
# id and the album name out of the SAME cached entry, so within one service the
# two are warm or cold together and the id path is the one that runs.  Falling
# back to the name when either side lacks an id is therefore not a hole in the
# id check - it is the only rule available for Deezer, Spotty and anything else
# that flattens its album to a title before we ever see it.
#
# The residual risk is stated rather than hidden: on an id-less service, two
# ADJACENT items sharing an album title inherit each other's art.
sub _artMatch {
    my ( $self, $have, $want ) = @_;

    # A DIFFERENT SERVICE IS A VETO, AHEAD OF BOTH TESTS BELOW.  See _metadata:
    # ids from two services say nothing about each other and album titles are
    # shared freely, so neither test can be trusted across a service boundary.
    #
    # Vetoed only when BOTH sides name a service - the same shape as the id
    # rule, and for the same reason: an anchor that has no service recorded is
    # not evidence of a DIFFERENT one, so it must keep falling through to the
    # tests that follow rather than silently matching nothing.
    my $haveSvc = $self->_artField( $have, 'svc' );
    my $wantSvc = $self->_artField( $want, 'svc' );

    return 0 if defined $haveSvc && defined $wantSvc && $haveSvc ne $wantSvc;

    my $haveId = $self->_artField( $have, 'id' );
    my $wantId = $self->_artField( $want, 'id' );

    return $haveId eq $wantId if defined $haveId && defined $wantId;

    my $haveAlbum = $self->_artField( $have, 'album' );
    my $wantAlbum = $self->_artField( $want, 'album' );

    return 0 unless defined $haveAlbum && defined $wantAlbum;

    return $haveAlbum eq $wantAlbum;
}

# THE ONLY WRITER.  A pair is stored only when it is usable as an anchor: a
# non-empty cover AND an identity to key it on.  Anything less LEAVES THE
# EXISTING ANCHOR ALONE - it does not clear it.
#
# That is the whole of the first fix.  A pre-queued item whose handler cache
# was still cold carries album='' and cover='', and the first cut wrote that
# straight over the anchor; the NEXT cold append had nothing to fall back on and
# sent no cover, which is the blank the feature exists to prevent.  A stale
# anchor cannot cause the opposite fault, because _reusableArt only ever hands
# it back for the same album.
sub _rememberArt {
    my ( $self, $art ) = @_;

    return unless ref $art eq 'HASH';

    my $cover = $art->{cover};
    return unless defined $cover && !ref $cover && $cover ne '';

    my $key = $self->_artKey($art) or return;

    # FIELD BY FIELD, so carry every part of the identity: a field dropped here
    # is a field _artMatch can never veto on.
    $self->hqArt( {
        svc   => $art->{svc},
        id    => $art->{id},
        album => $art->{album},
        cover => $cover,
    } );

    main::DEBUGLOG && $log->is_debug && $log->debug(
        $self->name . ": confirmed artwork anchored to $key" );

    return 1;
}

# THE ONLY READER.  Hands back the anchor's cover when the candidate is the
# same album, and undef otherwise.
sub _reusableArt {
    my ( $self, $art ) = @_;

    my $have = $self->hqArt                  or return undef;

    # Both sides have to be identifiable before they can be compared at all.
    defined $self->_artKey($art)             or return undef;
    defined $self->_artKey($have)            or return undef;

    $self->_artMatch( $have, $art )          or return undef;

    return $have->{cover};
}

# ---------------------------------------------------------------------------
# Transport
# ---------------------------------------------------------------------------

# Everything that loads a track is asynchronous, so a transport command has to
# invalidate whatever the previous one left in flight.  Bumping the generation
# makes every outstanding callback recognise itself as superseded.
sub _newGeneration {
    my $self = shift;

    # Stamp the new generation BEFORE cancelling callbacks. cancelQueued()
    # preserves the ordinary failed-callback contract; the stamp is what lets
    # those callbacks identify their old work and retire quietly.
    my $gen = ( $self->hqGen || 0 ) + 1;
    $self->hqGen($gen);

    my $ctl = $self->hqControl;
    $ctl->cancelQueued('track') if $ctl && $ctl->can('cancelQueued');

    # Anything handed over early belonged to the run that is ending.  Nothing
    # extra has to be sent to HQPlayer: the four-command load opens with
    # <PlaylistClear/>, which drops a pre-queued item along with everything
    # else that is not playing.
    $self->hqNext( undef );
    $self->hqArmNext( 0 );

    # HQPlayer numbers its playlist from 1 and starts again after a clear, so
    # the index we last saw means nothing across a load - and leaving it set
    # would make the first status of the new track look like an advance.
    $self->hqTrackNo( undef );

    # ...and so does the playlist-cursor counter it is read alongside. HQPlayer
    # restarts `track_serial` at 0 for a new process, and a load clears the
    # playlist it counts, so a value carried across is not comparable.
    $self->hqTrackSerial( undef );

    # ...and a pending end-of-stream belongs to the run that is ending.
    $self->_cancelEndOfStream;

    # As does a load still waiting to be told it started.
    $self->_cancelStartDeadline;

    # What sits in HQPlayer's playlist is unknown until a load rebuilds it -
    # see hqItems in _startTrack. A stop (a link drop's included) turns the
    # skip-back follow off; a restart may have cleared HQPlayer's list.
    $self->hqItems(undef);

    # ...and a follow already decided belongs to the run that is ending: its
    # _jumpTo is superseded by this generation and will not clear it.
    $self->hqSkipPending(0);

    return $gen;
}

# True when a callback belongs to a track that has since been superseded.
sub _superseded {
    my ( $self, $gen, $what ) = @_;

    return 0 if ( $self->hqGen || 0 ) == $gen;

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ": $what completed for a superseded track - dropping" );

    return 1;
}

# play() is called for TWO different things, and telling them apart is the
# whole of gapless.
#
#   1. Start playing THIS track, now.  Replaces whatever HQPlayer is doing:
#      the four-command load in _queueTrack.  Every play() was this before.
#
#   2. Here is the NEXT track, while the current one is still playing.  LMS
#      only ever sends this because we asked for it (_armNextTrack), so the
#      request is recognised by our own flag rather than guessed at from the
#      controller's state - a guess would misread the first play() after a
#      pause, a jump or a sync change.
#
# The second one must NOT touch the track that is playing.  A <Stop/> or a
# <PlaylistClear/> there kills it; the whole point is that HQPlayer makes the
# transition itself, out of its own playlist, with no gap.
sub play {
    my ( $self, $params ) = @_;

    my $controller = $params->{controller};
    my $song       = eval { $controller->song } or do {
        $log->error( $self->name . ': play() with no song' );
        return 0;
    };

    my $seek = $params->{seekdata} ? $params->{seekdata}->{timeOffset} : undef;

    # Consume the flag either way.  One left armed would make an ordinary
    # play() later on think it was a hand-over and never start anything.
    my $armed = $self->hqArmNext ? 1 : 0;
    $self->hqArmNext( 0 );

    return $self->_handOver( $song, $seek )
        if $armed && $self->_canHandOver($seek);

    return $self->_startTrack( $song, $seek );
}

# Case 1: replace whatever HQPlayer is playing with this track.
sub _startTrack {
    my ( $self, $song, $seek ) = @_;

    my $url = $self->_resolveURL($song);

    # What HQPlayer may still be playing until this load's <Stop/> is answered
    # - read BEFORE the generation clears hqNext and hqURL moves on. See
    # _keepUnstopped.
    $self->_keepUnstopped;

    # A new track generation.  Loading a track is several async round trips
    # (Stop, PlaylistClear, PlaylistAdd, then Play), and a stop or a skip during
    # that window must not let the PREVIOUS track's completion callback land on
    # this one - it would re-assert bufferReady and apply the old track's seek.
    # Every callback below is stamped with the generation it started in.
    $self->_newGeneration;

    # What we have asked HQPlayer to play, and what it was playing before.  A
    # status push carries the uri on its <metadata/> child, which is how a
    # push describing the OLD track is recognised in _onStatus.
    $self->hqPrevURL( $self->hqURL );
    $self->hqURL( $url );

    # WHAT IS IN HQPLAYER'S PLAYLIST, position by position (index 0 = its
    # item 1). Every load here starts with <PlaylistClear/>, so HQPlayer
    # numbers from 1 again and this is its only item; each hand-over it
    # accepts is appended (_appendTrack). Read by _skippedBack, which needs to
    # know WHICH LMS track HQPlayer went back to - its numbers are its own and
    # never line up with LMS's. undef = unknown (a stop, a flush): no follow.
    $self->hqItems( [ $self->_itemFor( $url, $song ) ] );

    $self->hqStarted( 0 );
    $self->hqPlayAck( 0 );

    # ARMED, not cleared.  Between here and HQPlayer confirming the new track,
    # any stop it reports is the one WE sent to end the previous track - and
    # reading that as end-of-track makes LMS advance past the track it has just
    # started.  _onStatus clears this only when the new track is confirmed
    # playing.
    $self->hqExpectStop( 1 );

    $self->hqPosition( 0 );
    $self->hqSeekOffset( 0 );
    $self->hqWanted( 'play' );

    # A new load ends HQPlayer playing something of its own (see hqForeign).
    #
    # NOT hqReconcile: a load pressed while the link is still down fails in
    # _queueTrack, and clearing here threw away the uris the link-back <Stop/>
    # needed - HQPlayer played LMS's old track on under a stopped LMS. It is
    # cleared when a load's first reply arrives (PlaylistAdd, below), by which
    # time this load's own <Stop/> has reached HQPlayer.
    $self->hqForeign(0);

    # HQPlayer owns the buffer, so LMS can never learn about it from a STAT.
    # We assert it ourselves once HQPlayer has the URI and is playing - see
    # _queueTrack.  Until then it must read false, or a stale 1 from the
    # previous track would let the controller start before HQPlayer has the
    # new one.
    $self->bufferReady( 0 );

    $self->_queueTrack( $url, $song, $seek );

    # The controller counts the player as started from here; actual playback
    # is confirmed by the status poll below.
    return 1;
}

# ---------------------------------------------------------------------------
# Gapless: hand the next track to HQPlayer's own playlist
#
# HQPlayer is gapless between the items of its OWN playlist - it is the whole
# reason people run it - but this bridge fed it exactly one item at a time, so
# every track end was an end of playlist and the next track only started after
# LMS had noticed the stop and run a fresh four-command load.  That round trip
# is the gap.
#
# The fix is to be a two-deep player, which is what a real Squeezebox is: ask
# LMS for the next track while the current one plays, append it behind the
# playing item, and let HQPlayer make the transition.  Nothing about the LMS
# side is unusual - ReadyToStream while PLAYING is exactly the signal a
# Squeezebox's decoder sends when it can take another stream.
#
# TWO THINGS CHANGE ON THE STATUS SIDE, and both are handled in _onStatus:
#
#   * There is NO state 0 between tracks any more, because HQPlayer never
#     stops.  The hand-over is observed instead as the playlist index on
#     <Status/> moving on - `track="1"` to `track="2"`.
#   * state 0 now means end of PLAYLIST rather than end of track, which is
#     what the existing end-of-stream path always wanted it to mean.
# ---------------------------------------------------------------------------

# Is a hand-over possible at this instant?
sub _canHandOver {
    my ( $self, $seek ) = @_;

    # Only while a track is genuinely running under our own control.  hqStarted
    # alone is not enough: hqPlayAck says the Play that is running is the one
    # WE sent for the track we think is playing.
    return 0 unless $self->hqStarted && $self->hqPlayAck;
    return 0 unless ( $self->hqWanted || '' ) eq 'play';
    return 0 unless $self->hqControl;

    # A hand-over has nowhere to put a seek - <Seek> acts on what is playing
    # now, not on a queued item.  The full load does have somewhere, so let it
    # take this one.
    return 0 if $seek && $seek > 0;

    return 1;
}

# Case 2: LMS has handed us the next track early.
sub _handOver {
    my ( $self, $song, $seek ) = @_;

    # _resolveURL sets hqTier as a side effect, so remember the playing
    # track's tier: the answer below may not be for the same tier at all, and
    # until the hand-over actually happens hqTier still describes what is
    # playing.
    my $tier = $self->hqTier;

    # The PLAYING track's stream (hqURL), read before _resolveURL moves on.
    my $whole = Plugins::HQPlayerBridge::Stream->isWhole( $self, $self->hqURL );

    my $url  = $self->_resolveURL($song);

    my $newTier = $self->hqTier || 0;

    # A tier 4 next track rides HQPlayer's playlist like the rest once LMS's
    # ONE stream is no longer needed by what is playing: a tier 1, 3 or 5 track
    # never used it, and a tier 4 one has been read whole (see _armNextTrack).
    # And only a stream our writer sizes (FLAC with a duration): an unsized one
    # - a live station - would be opened by HQPlayer long before it plays.
    my $streamFree = ( ( $tier || 0 ) != 4 ) || $whole;

    if ( $newTier == 1 || $newTier == 3 || $newTier == 5
        || ( $newTier == 4 && $streamFree && Plugins::HQPlayerBridge::Stream->canSize($song) ) ) {
        # Resolving the queued item must not change facts about the item still
        # playing. This matters when a playlist edit flushes the append before
        # hand-over: the replacement decision must still use the current
        # track's tier, not the discarded next one's.
        $self->hqTier($tier);
        return $self->_appendTrack( $url, $song, $newTier );
    }

    # A TIER 4 TRACK WHILE A TIER 4 STREAM IS STILL BEING READ CANNOT RIDE
    # HQPLAYER'S PLAYLIST, even though its urls ARE unique.
    # A client has ONE streamingsocket and one songStreamController.  Appending
    # would have LMS resolve and OPEN the next song's source now, replacing the
    # controller that is currently feeding bytes down the socket HQPlayer is
    # still pulling - so the rest of the playing track would arrive as the
    # beginning of the next one.  A real Squeezebox survives this because it
    # buffers a whole track ahead of itself; HQPlayer pulls progressively.
    #
    # So hold the track and load it the ordinary way when the current one ends.
    # That is exactly the pre-gapless behaviour, minus the time LMS used to
    # spend resolving the track after the gap had already started.
    $self->hqTier($tier);

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ': the next track is tier 4 - holding it for a normal load at end of track' );

    # The cursor as it stands at the hold, as _appendTrack stamps it: the stop
    # at the end of THIS track is measured from it (see $fromSerial in
    # _onStatus), so a step that lands one push early is still a step.
    $self->hqNext( { mode => 'load', song => $song, seek => $seek, serial => $self->hqTrackSerial } );

    return 1;
}

# Append behind the playing item.  NO <Stop/> and NO <PlaylistClear/>: those
# are what the four-command load uses to REPLACE a track, and either one here
# would kill the track that is playing.
sub _appendTrack {
    my ( $self, $url, $song, $tier ) = @_;

    my %item;
    my $meta = $self->_metadata( $song, \%item );

    # Deliberately NOT a new generation.  hqGen belongs to the track that is
    # playing and its callbacks must keep running; bumping it here would make
    # the running track supersede itself.
    my $gen = $self->hqGen || 0;

    # THE CURSOR AS IT STANDS AT THE APPEND, so the end-of-track path can ask
    # whether HQPlayer ever ENTERED this item.  See _endOfStream: one advance
    # since this moment is the item being stepped over at the end of the list,
    # two is the item having been entered and played through.  And the stop at
    # the end of the PLAYING track is measured from it ($fromSerial in
    # _onStatus), because the step can land in the push before that stop.
    $self->hqNext( {
        mode  => 'queue', url => $url, song => $song, acked => 0,
        tier  => $tier, art => $item{art}, serial => $self->hqTrackSerial,
    } );

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ": pre-queuing the next track for a gapless hand-over - $url" );

    # queued="0", NOT queued="1".  THIS ATTRIBUTE CRASHES HQPLAYERD.
    #
    # Isolated live 2026-08-28 on engine 6.0.4, four controlled runs:
    #
    #   both items added before Play, queued="0"   -> plays through, SURVIVES
    #   append mid-playback, queued="0"            -> plays through, SURVIVES
    #   append mid-playback, queued="1"            -> end of playlist, DAEMON EXITS
    #   ...and again, with the playlist trimmed
    #      back to one item before the end         -> DAEMON EXITS anyway
    #
    # `queued="1"` puts the item somewhere that leaves HQPlayer's own track
    # index inconsistent, and at the end of the LAST item the engine walks past
    # it - `clPlaylist::GetAlbumGain(): trackn > last`, unhandled out of
    # clPlayerDaemon::Main(), process gone.  Trimming the playlist first does
    # not undo it, so the damage is done at append time, not at the end.
    #
    # queued="0" appends just the same - CLAUDE.md's note that PlaylistAdd
    # APPENDS regardless of its attributes is exactly why this works - and the
    # gapless advance is identical: tracks_total goes 1 -> 2, track goes 1 -> 2
    # with no state 0 between the tracks.  We get the whole feature and the
    # daemon lives.
    $self->_send(
        '<PlaylistAdd ' . $self->_addAttrs( $url, 0 ) . '>' . $meta . '</PlaylistAdd>',
        sub {
            # TRAP: ($attrs, $raw), not ($res, $err) - see _queueTrack.
            my ( $res, $raw ) = @_;

            return if $self->_superseded( $gen, 'PlaylistAdd (hand-over)' );

            my $next = $self->hqNext;
            return unless $next && ( $next->{url} || '' ) eq $url;

            if ( !$res ) {
                # DO NOT report this as a failed load.  StreamingFailed here
                # leads to _SyncStopNext -> _getNextTrack -> play(), and that
                # play() is not a hand-over - it is a full load, which would
                # stop the track that is still playing perfectly well.  A
                # refused pre-queue is not a reason to interrupt anything.
                #
                # Demote it to a held track instead: the ordinary load runs at
                # end of track, in the state the error handling was written
                # for, and reports the failure properly then if it is real.
                $log->warn( $self->name . ': HQPlayer would not pre-queue the next track ('
                    . ( defined $raw ? $raw : 'no reply' )
                    . ') - falling back to a normal load at end of track' );

                $next->{mode} = 'load';
                delete $next->{url};

                return;
            }

            $next->{acked} = 1;

            # HQPlayer has appended it: it is the last item of its playlist.
            push @{ $self->hqItems }, $self->_itemFor( $url, $song )
                if ref $self->hqItems eq 'ARRAY';

            main::INFOLOG && $log->is_info && $log->info(
                $self->name . ': the next track is queued behind the playing one' );
        },
        { scope => 'track' } );

    return 1;
}

# Ask LMS for the next track.  Called when a track has just been confirmed
# playing - at the start of a run, and again after each hand-over.
# THE LATE ARM (2026-12-04, Simon: "we need to have contingency for this as
# users will pause"). Asking LMS for the next track makes it OPEN that track's
# source - and HQPlayer fetches a queued item only at the END of the one before
# (MEASURED live 2026-12-04: tier 4 next items GET 4.5-5 min after queueing).
# Opened at the start, the source sat unread for the rest of the track PLUS any
# pause, and a source that drops an idle connection (Qobuz does - StreamDirect's
# `A LONG PAUSE CUTS A QOBUZ TRACK`) would cut the next track short. So the next
# track is asked for only once the playing one is within ARM_LEAD s of its end
# (_secsLeft), checked on every PLAYING push (_onStatus): a pause before that
# opens nothing, and the source waits ~ARM_LEAD s, not minutes. Where the
# length is not known (radio, a controller with no playing song) it is asked
# for at once, as before.
use constant ARM_LEAD => 30;

# Seconds left of the song LMS says is playing, or undef where that is not known.
sub _secsLeft {
    my $self = shift;

    my $c = $self->controller or return undef;
    return undef unless $c->can('playingSong') && $c->can('playingSongElapsed');

    my $song = eval { $c->playingSong } or return undef;
    my $dur  = eval { $song->duration } || 0;
    return undef unless $dur > 0;

    my $el = eval { $c->playingSongElapsed };
    return undef unless defined $el;

    my $left = $dur - $el;
    return $left > 0 ? $left : 0;
}

sub _armNextTrack {
    my $self = shift;

    # One hand-over at a time.  _NextIfMore makes the same check on its side
    # (it will not fetch a third song while two are queued), but the flag has
    # to be right here too or a second arm would consume the first's play().
    return if $self->hqNext || $self->hqArmNext;

    return unless $self->hqControl;

    # Not yet: see ARM_LEAD. The PLAYING pushes call this again.
    my $left = $self->_secsLeft;
    return if defined $left && $left > ARM_LEAD;

    # TIERS 1, 3 AND 5 can be pre-queued.  All three leave LMS out of the byte
    # path - tier 1 the original bytes, tier 3 an LMS transcode on the plugin's
    # own download route, tier 5 the service's own CDN url - so a second url
    # can be handed over while the first is still being read.
    #
    # Tier 4 IS the byte path.  A client has one streamingsocket and one
    # songStreamController, so arming moves LMS on to the next song's source -
    # which is right only once HQPlayer has read THIS one to its end. A sized
    # tier 4 stream (Stream.pm) gets there long before it plays out, in
    # freewheel; Stream tells us (tier4StreamWhole) and we arm then, exactly as
    # tier 5. Until then - and for an unsized stream, never - nothing is asked.
    my $tier = $self->hqTier || 0;
    return unless $tier == 1 || $tier == 3 || $tier == 5
        || ( $tier == 4 && Plugins::HQPlayerBridge::Stream->isWhole( $self, $self->hqURL ) );

    my $c = $self->controller or return;

    # ReadyToStream in PLAYING/STREAMING is _NextIfMore: LMS resolves the next
    # playlist entry and calls play() again with it, leaving the track that is
    # playing alone.  At the end of the playlist it does nothing at all, which
    # is why nothing here has to know how long the playlist is - hqArmNext is
    # just consumed by whatever the next play() turns out to be.
    #
    # Set the flag BEFORE the call: for a local track LMS resolves the next
    # song synchronously and play() is re-entered before this returns.
    $self->hqArmNext( 1 );

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ': asking LMS for the next track' . _ctlState($c) );

    $c->playerReadyToStream($self);

    return;
}

# Stream.pm: every byte of tier 4 track $seq has been read from LMS. If that is
# the track playing under our control, LMS may now move on: arm the next one
# (one turn after the end, from Stream::_sourceEnded). A track not playing yet
# is armed by _onStatus's start, which calls _armNextTrack too.
sub tier4StreamWhole {
    my ( $self, $seq ) = @_;

    return unless ( $self->hqTier || 0 ) == 4;

    # The PLAYING url's own number, parsed as Stream parses it - never a
    # substring search, which `/5.` also finds in `http://5.1.2.3/...`.
    my $playing = Plugins::HQPlayerBridge::Stream->seqOf( $self->hqURL );
    return unless defined $playing && $playing == $seq;
    return unless $self->hqStarted && $self->hqPlayAck && ( $self->hqWanted || '' ) eq 'play';

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ": tier 4 track $seq is whole - arming the next track" );

    $self->_armNextTrack;

    return;
}

# LMS is discarding the track it handed us early: the playlist was edited, or
# the user jumped.  _FlushGetNext drops it from the song queue, calls this, and
# then asks for a replacement - which arrives as an ordinary play() with
# hqArmNext clear, so it takes the full load path and starts cleanly.
#
# <PlaylistClear/> is exactly the right command here: verified live, it keeps
# the item that is PLAYING and drops the rest.  If the append is still in
# flight the clear queues behind it on the same socket, so it cannot overtake
# the item it is meant to remove.
sub flush {
    my $self = shift;

    my $next = $self->hqNext;

    $self->hqNext( undef );

    # RE-ARM, DO NOT CLEAR.  _FlushGetNext drops the streaming song, calls
    # this, and then immediately asks for a REPLACEMENT - so the very next
    # play() is another hand-over, not a play-now.
    #
    # Clearing the flag here made that play() run the full four-command load
    # over the top of a track that was still playing: observed live, deleting
    # the pre-queued track six seconds into a twelve-second one cut it off and
    # jumped forward.  Editing the queue is not supposed to touch what is
    # playing.
    #
    # Safe if no replacement arrives (the end of the playlist): _canHandOver
    # still requires a track to be playing and acknowledged, and stop() clears
    # the flag through _newGeneration.
    $self->hqArmNext( 1 );

    return 1 unless $next && $next->{mode} eq 'queue';

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ': flush - dropping the pre-queued track' );

    # What a clear leaves in HQPlayer's playlist while a track plays is not
    # measured, so the skip-back follow is off until the next full load.
    $self->hqItems(undef);

    $self->_send( '<PlaylistClear/>', undef, { scope => 'track' } );

    return 1;
}

# The whole load runs on the XML control socket.  Nothing here touches UPnP.
#
# THE ORDER IS THE POINT.  Four commands, one socket, each queued behind the
# last: Stop, PlaylistClear, PlaylistAdd, Play.  The load used to be split
# across two channels - <Stop/> on the control socket while
# SetAVTransportURI/Play went over UPnP - and they could not be ordered against
# each other.  A control command answers in ~9-150ms and a UPnP round trip in
# 300-550ms, so a Stop meant for the OLD track could land after the Play for
# the new one and kill it, and HQPlayer's AVTransport never saw a Stop at all:
# from the renderer's side the transport went straight from PLAYING into
# SetAVTransportURI while the XML Stop emptied the engine's playlist underneath
# it.  That is the shape of `clPlaylist::GetAlbumGain(): trackn > last`, the
# fatal that took hqplayerd down whenever an album was loaded over a playing
# one.  On one socket the reordering is not possible.
#
# Verified against the live daemon (engine 6.0.4) on 2026-08-28: this exact
# sequence run five times in rapid succession over a playing track swapped
# cleanly every time, with the right metadata, and the daemon survived.
#
# TRAP: `clear="1"` ON PlaylistAdd IS IGNORED.  It is in the documented
# attribute set and PlaylistAdd answers result="OK", but the item is APPENDED -
# a swap over a playing track left a two-item playlist with the engine still on
# item 1.  The explicit <PlaylistClear/> is what actually empties it, and it is
# safe during playback: HQPlayer keeps the currently playing item and drops the
# rest.  The attribute is still sent, because it is the documented spelling and
# costs nothing if a later engine starts honouring it.
#
# TRAP: <Stop/> IS REQUIRED FIRST.  PlaylistClear leaves the current track
# playing, so a following Play is a no-op on an already-playing engine and the
# new track never starts.
sub _queueTrack {
    my ( $self, $url, $song, $seek ) = @_;

    # THE LINK, NOT THE OBJECT.  hqControl is set once in _create and cleared
    # only at teardown, so it is true straight through a drop.  Control::send no
    # longer connects on demand: on a down link it fails the command, so all
    # three sends below would fail and the PlaylistAdd callback would report
    # `PlaylistAdd refused` - one PROBLEM_OPENING per track as LMS walks the
    # playlist.  Fail the load ONCE here instead.  `up` is deliberately true
    # while a reconnect is in flight, because send() queues on that link.
    #
    # AND FAIL IT AS A STOP, NOT A SKIP.  A skip is the right answer to a bad
    # TRACK; this is a missing LINK, which every next track would meet in the
    # same way - one skip per load until FAIL_LIMIT trips, the playlist two
    # tracks on and nothing played.  _loadFailed's link-down form goes straight
    # to the trip, so the stop comes first and the playlist stays where it was.
    my $ctl = $self->hqControl;

    if ( !$ctl || !$ctl->up ) {
        # One line, from _loadFailed: "load failed (no control link) - stopping".
        $self->_loadFailed( 'no control link', 1 );
        return;
    }

    my %item;
    my $meta = $self->_metadata( $song, \%item );

    # The generation this load belongs to - see _newGeneration.
    my $gen = $self->hqGen || 0;

    # Clear the decks.  Both are fire-and-forget: they carry no information
    # back, and holding the chain up for their replies would only widen the
    # window in which a skip can arrive.  Ordering is guaranteed by the socket,
    # not by the callbacks.
    $self->_send( '<Stop/>',          undef, { scope => 'track' } );
    $self->_send( '<PlaylistClear/>', undef, { scope => 'track' } );

    $self->_send(
        '<PlaylistAdd ' . $self->_addAttrs( $url, 0 ) . '>'
      . $meta
      . '</PlaylistAdd>',
        sub {
            # TRAP: Control::send's callback is ($attrs, $raw) - the SECOND
            # argument is the raw reply on success AND on failure, never an
            # error string.  Failure is the FIRST argument being undef.  Read
            # it the SimpleAsyncHTTP way, as ($res, $err), and every successful
            # PlaylistAdd is reported as a failure: 0.2.13 shipped with exactly
            # that and LMS raced the whole playlist, one PROBLEM_OPENING per
            # track, playing nothing.
            my ( $res, $raw ) = @_;

            return if $self->_superseded( $gen, 'PlaylistAdd' );

            # NO REPLY IS NOT A REFUSAL.  HQPlayer refusing the track answers
            # result="Error", so $raw is set.  $raw undef means nothing answered:
            # Control::_dropLink failed the command because the link went (a
            # restart, a config save, a connect in flight that then failed, a
            # reply timeout).  _queueTrack's `up` test cannot see that coming -
            # `up` is true while a reconnect is connecting - so the same missing
            # link is met here, and it is a stop, not a skip.
            if ( !$res && !defined $raw ) {
                $self->_loadFailed( 'no reply to PlaylistAdd - control link lost', 1 );
                return;
            }

            # A REPLY - even a refusal - means this load's <Stop/> and
            # <PlaylistClear/> reached HQPlayer ahead of it (one socket, in
            # order), so whatever it played through a link drop is stopped: the
            # link-back reconcile has nothing left to do. Clearing it here, not
            # in _startTrack, keeps it across a load that failed on a down link.
            # And it must go before the Play ack: the reconcile clears
            # hqPlayAck, and on a link that came back with this load queued the
            # first <Status/> is sent AFTER it (Control fires link-up before it
            # pumps, and a fresh socket streams nothing until <Status/>).
            $self->hqReconcile(0);

            # For the same reason, what HQPlayer played before this load is
            # stopped: nothing is left for a link drop to keep (_keepUnstopped).
            $self->hqUnstopped(undef);

            if ( !$res ) {
                $log->error( $self->name . ": HQPlayer would not accept the track URI: $raw" );
                $self->_loadFailed('PlaylistAdd refused');
                return;
            }

            # This is now a confirmed playlist item. It is the only safe
            # source for same-album artwork fallback: do not update the cache
            # while merely resolving or before HQPlayer accepts the metadata.
            # _rememberArt ignores an item that has no cover to anchor, which
            # is why a cold pre-queue can no longer erase a good one.
            $self->_rememberArt( $item{art} );

            $self->_send( '<Play/>', sub {
            # ($attrs, $raw) again - see the note on PlaylistAdd above.
            my ( $r2, $raw2 ) = @_;

            # A stop or a skip during the load window supersedes this track.
            # Without this the old track's completion still re-asserts
            # bufferReady, restarts polling and applies ITS seek offset to
            # whatever is playing now.
            return if $self->_superseded( $gen, 'Play' );

            # No reply at all is the link, not the track - see PlaylistAdd above.
            if ( !$r2 && !defined $raw2 ) {
                $self->_loadFailed( 'no reply to Play - control link lost', 1 );
                return;
            }

            if ( !$r2 ) {
                $log->error( $self->name . ": HQPlayer would not start the track: $raw2" );
                $self->_loadFailed('Play refused');
                return;
            }

            # Seek, but ONLY on tier 1.
            #
            # The tiers put the offset in three different places.  Tier 1 hands
            # HQPlayer a plain file URL, so LMS is not in the byte path at all
            # and HQPlayer has to do the seeking itself.  Tier 4 goes through
            # the plugin's own stream endpoint, and since we canDirectStream(0)
            # it is LMS that opens the source - so those bytes ALREADY start at
            # the offset, and seeking again would land at 2x it.  Tier 3 cannot
            # seek at all: a transcode has no known length, so LMS answers
            # Accept-Ranges: none and there is no offset to apply.
            #
            # Tier 5 seeks inside HQPlayer too: LMS is not in the byte path
            # (a direct seek, see canDirectStream). Verified on a Qobuz CDN
            # 2026-11-30 (sought to 58 of 71s).
            #
            # THE CLOCK OFFSET DIFFERS. Tier 1 remembers what HQPlayer was told
            # to skip and songElapsedSeconds subtracts it. Tier 5 keeps 0:
            # HQPlayer reports the absolute position and LMS adds nothing, as
            # Song::open sets startOffset only for a transcoder seek
            # (canSeek == 2), never on a direct stream (LMS 9.2 source).
            #
            # A REFUSED SEEK IS NOT A FAILED LOAD. Play has been accepted and
            # the track is playing; reporting it to LMS would skip a playable
            # track (and three in a row stop the player). Only NO reply - the
            # link - goes to _loadFailed.
            my $seekTier = $self->hqTier || 0;

            if ( $seek && $seek > 0 && ( $seekTier == 1 || $seekTier == 5 ) ) {
                $self->_send( '<Seek position="' . int($seek) . '"/>',
                    sub {
                        my ( $result, $raw ) = @_;
                        return if $self->_superseded( $gen, 'Seek' );
                        return if $result;
                        if ( defined $raw ) {
                            $log->error( $self->name . ": HQPlayer refused Seek - the track plays on: $raw" );

                            # FROM ITS START, SO THE CLOCK MUST SAY SO (review
                            # 2026-12-04). LMS shows startOffset + our elapsed
                            # (playingSongElapsed), and on tier 1 its File
                            # handler set startOffset to the seek when it opened
                            # the source: with our offset kept LMS showed the
                            # seek point, frozen, for that many seconds; with
                            # only ours cleared it would run that far ahead all
                            # track. Both go to 0. Tier 5's are 0 already.
                            $self->hqSeekOffset(0);
                            eval { $song->startOffset(0) if $song && $song->can('startOffset'); 1 }
                                or $log->warn( $self->name . ": could not reset the song's start offset: $@" );
                            return;
                        }
                        $self->_loadFailed( 'no reply to Seek - control link lost', 1 );
                    }, { scope => 'track' } );
                $self->hqSeekOffset( $seekTier == 5 ? 0 : int($seek) );
            }

            # HQPlayer has accepted Play for THIS track, so any PLAYING it
            # reports from here on is the new track rather than a push left
            # over from the previous one.  _onStatus will not latch a start
            # until this is set.
            $self->hqPlayAck( 1 );

            # TRAP: playerBufferReady alone is not enough.  It routes to
            # _WaitToSync -> _StartIfReady, which polls *every* player's
            # isBufferReady() - i.e. the client's own bufferReady flag, which
            # only Squeezebox's STAT handler ever sets.  Leave it at 0 and the
            # controller parks in WAITING_TO_SYNC forever, where Pause maps to
            # _NoOp and Started maps to _Invalid.  Set the flag first.
            $self->bufferReady( 1 );

            my $c = $self->controller;

            # ...but only report it while the controller still needs the
            # answer.  BufferReady in the PLAYING row of the state table is
            # _Invalid - a warning and a backtrace - and the controller is
            # already PLAYING when this load is the deferred hand-over of a
            # tier 4 track (see _handOver): the buffer question was settled by
            # the track that has just finished.
            $c->playerBufferReady($self) if $c && !$c->isPlaying(1);

            main::INFOLOG && $log->is_info && $log->info(
                $self->name . ': buffer ready' . _ctlState( $self->controller ) );

            $self->_startPolling;

            # ...and hold the load to a deadline. HQPlayer has said it will
            # play; from here it has START_DEADLINE seconds to actually say it
            # IS playing, or the load is reported failed. See START_DEADLINE.
            $self->_armStartDeadline($gen);
            }, { scope => 'track' } );
        }, { scope => 'track' } );

    return;
}

# The start deadline: arm, cancel, and the expiry itself.
#
# Armed the moment HQPlayer acks <Play/>, cancelled the moment a status push
# latches hqStarted. It exists for the case in between, which reports nothing to
# anybody and used to hang LMS in `mode=play` for ever.
sub _armStartDeadline {
    my ( $self, $gen ) = @_;

    Slim::Utils::Timers::killTimers( $self, \&_startDeadline );
    Slim::Utils::Timers::setTimer( $self,
        Time::HiRes::time() + START_DEADLINE, \&_startDeadline, $gen );

    return;
}

sub _cancelStartDeadline {
    Slim::Utils::Timers::killTimers( $_[0], \&_startDeadline );

    return;
}

# TRAP: setTimer calls back as ($obj, @args), so $gen arrives as the SECOND
# argument, not the first - same shape as _fadeDone.
sub _startDeadline {
    my ( $self, $gen ) = @_;

    # A stop, a skip or a fresh load during the window retired this track. The
    # generation is the authority; the timer is killed on those paths too, and
    # this is the belt to that pair of braces.
    return if $self->_superseded( $gen, 'start deadline' );

    # It started. Normally the latch in _onStatus has already cancelled this,
    # so reaching here with hqStarted set means a cancel was missed - harmless,
    # and not a reason to fail a playing track.
    return if $self->hqStarted;

    # PAUSING OR STOPPING INSIDE THE WINDOW IS NOT A FAILURE. LMS can pause a
    # track that has not started yet, and HQPlayer will then correctly never
    # report playing. Only a load we are still WAITING on has failed.
    my $want = $self->hqWanted || '';

    return if $want ne 'play';

    $log->error( $self->name . sprintf(
        ': HQPlayer acknowledged Play but never started - giving up after %ds', START_DEADLINE ) );

    # Report it ONCE, and leave hqPlayAck alone: this track is over either way,
    # and LMS's next act is a fresh load that will set its own generation. The
    # 0.2.13 lesson is about a failure reported per track in ~100ms racing a
    # whole album; one report per load, a deadline apart, is the opposite.
    $self->hqStarted( 0 );

    $self->_loadFailed('acked but never started');

    return;
}

# ---------------------------------------------------------------------------
# The circuit breaker - see FAIL_LIMIT
# ---------------------------------------------------------------------------

# THE ONE PLACE A FAILED LOAD IS REPORTED. All four routes to a failed load come
# through here - no control link, a refused <PlaylistAdd>, a refused <Play/> and
# a Play that was acked but never started - because the run has to be counted
# across all of them. A breaker wired to one site leaves the other three
# stampeding, and against a wedged daemon they do not fail one at a time.
#
# $linkDown: the load never reached HQPlayer because there is no control link -
# either none at the start (_queueTrack) or it went with a PlaylistAdd or Play
# still unanswered (their callbacks, $raw undef: nothing replied at all).
# That is not a fact about the track, so skipping to the next one only meets the
# same missing link - it trips at once instead. It is still counted and cleared
# here, so the breaker's run stays the one record of failed loads.
sub _loadFailed {
    my ( $self, $why, $linkDown ) = @_;

    my $run = ( $self->hqFailRun || 0 ) + 1;
    $self->hqFailRun($run);

    my $c = $self->controller;

    if ( $run < FAIL_LIMIT && !$linkDown ) {

        main::INFOLOG && $log->is_info && $log->info( $self->name . sprintf(
            ': load failed (%s) - %d of %d', $why, $run, FAIL_LIMIT ) );

        # As before: LMS is told, and LMS gets to skip.
        $c->playerStreamingFailed( $self, 'PROBLEM_OPENING' ) if $c;

        return;
    }

    if ($linkDown) {
        $log->error( $self->name . ": load failed ($why) - stopping the player rather than "
          . 'skipping through the playlist' );
    }
    else {
        $log->error( $self->name . sprintf(
            ': %d consecutive failed loads (%s) - stopping the player rather than '
          . 'skipping through the playlist', $run, $why ) );
    }

    # CLEARED ON THE TRIP, not on the next play. The player must not be left
    # permanently armed: whatever the user asks for next gets a fresh FAIL_LIMIT
    # attempts. Deliberately NOT reset in stop() or play() either - LMS calls
    # both on the skip path this exists to stop, so resetting there would defeat
    # the count entirely.
    $self->hqFailRun(0);

    # DELIBERATELY NOT playerStreamingFailed: that is the skip. LMS is left
    # waiting on this load, so the stop below is what releases it.
    #
    # Deferred by one event-loop turn. Two of the four routes here are inside a
    # call LMS made into us (play() with no link) or inside a control-socket
    # callback, and dispatching a stop command re-entrantly from either is a
    # tangle nobody needs. The generation guard is the same one _startDeadline
    # uses: if anything has superseded this load by the time the turn comes
    # round, there is nothing left to stop.
    Slim::Utils::Timers::killTimers( $self, \&_tripStop );
    Slim::Utils::Timers::setTimer( $self,
        Time::HiRes::time(), \&_tripStop, $self->hqGen || 0 );

    return;
}

# TRAP: setTimer calls back as ($obj, @args) - see _startDeadline.
sub _tripStop {
    my ( $self, $gen ) = @_;

    return if $self->_superseded( $gen, 'load failure trip' );

    # The user's own stop, not ours: it has to reach the CONTROLLER, or LMS
    # sits in mode=play with nothing streaming.
    $self->execute( ['stop'] );

    return;
}

# hqWanted is the last transport state we asked HQPlayer for.  It is what makes
# the link two-way without a feedback loop: _onStatus compares HQPlayer's actual
# state against this, NOT against the controller's, so a change we caused reads
# as agreement and a change somebody else caused reads as a divergence to
# follow.  Keying off the controller instead would race - _Pause sets PAUSED
# about 300ms before it calls pause() on us (it fades the volume first), and a
# status push landing in that window would look like an external resume.
sub pause {
    my $self = shift;

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ': pause' . _ctlState( $self->controller ) );

    # Already paused because HQPlayer is where the pause came from: sending
    # again would be at best redundant and at worst a toggle back to playing.
    $self->_send('<Pause/>') unless ( $self->hqWanted || '' ) eq 'pause';
    $self->hqWanted('pause');

    return 1;
}

sub resume {
    my $self = shift;

    # HQPlayer has played something of its own since LMS paused, so it no
    # longer holds LMS's track and a <Play/> would resume the wrong thing (or
    # nothing). Play in LMS is a fresh load of LMS's track from its start, as
    # after a stop - Simon's call 2026-09-28. See hqForeign in _onStatus.
    if ( $self->hqForeign ) {
        $self->hqForeign(0);

        my $song = eval { $self->controller->playingSong };

        if ($song) {
            Slim::Utils::Timers::killTimers( $self, \&_jumpTo );
            Slim::Utils::Timers::setTimer( $self, Time::HiRes::time(), \&_jumpTo,
                $self->hqGen || 0, $song->index, undef,
                'play after HQPlayer played its own: LMS\'s track loaded again from its start' );
        }

        return 1;
    }

    # PLAY AFTER A PAUSE THAT REACHED HQPLAYER BETWEEN TRACKS: START THE NEXT
    # TRACK, DO NOT RESUME. Captured 2026-12-06 14:26:09 (Qobuz 192k -> 44.1k,
    # LMS's pause landing 25 ms after HQPlayer's `End of track`):
    #
    #   14:26:09.408  state=2 track=1 track_serial=74   <- A finished (stamp 73)
    #   hqplayerd:    Idle for tail, Pause, Play (-1/1)  <- that Play is not ours
    #   14:26:09.618  state=1 track=0 track_serial=75
    #   14:26:09.828  state=1 track=1 track_serial=75 position=0  <- back on A
    #
    # A <Pause/> reaching HQPlayer after it has finished a track sends it BACK
    # to that track's start, paused, and a <Play/> then replays it - heard at
    # 13:59 and 14:26. HQPlayer finishes a track while its own position still
    # shows about 1 s to go, so a pause "2 s before the end" in LMS can land
    # there. With the hand-over marked `ended` (_onStatus), play loads the track
    # LMS handed over instead - the held-load path: LMS is already streaming
    # it, and its playerTrackStarted retires the finished one.
    #
    # ONLY LMS's own play after a pause (hqWanted 'pause'): the "resumed outside
    # LMS" follow sets 'play' BEFORE the controller calls in here, so HQPlayer's
    # own moves are never answered with a load.
    my $held = $self->hqNext;

    if ( $held && $held->{ended} && ( $self->hqWanted || '' ) eq 'pause' ) {
        main::INFOLOG && $log->is_info && $log->info( $self->name
            . ': play after a pause that reached HQPlayer between tracks - starting the next track'
                . _ctlState( $self->controller ) );

        $self->_startTrack( $held->{song}, $held->{seek} );

        return 1;
    }

    $self->_send('<Play/>') unless ( $self->hqWanted || '' ) eq 'play';
    $self->hqWanted('play');

    return 1;
}

sub stop {
    my $self = shift;

    # What HQPlayer may still be playing until the <Stop/> below is answered -
    # read before the generation clears hqNext. See _keepUnstopped.
    $self->_keepUnstopped;

    # Anything still loading belongs to a track we are no longer playing.
    $self->_newGeneration;

    # Mark this as our own stop so the poll does not read it as end-of-track
    # and advance the playlist underneath us.
    $self->hqExpectStop( 1 );
    $self->hqStarted( 0 );
    $self->hqPlayAck( 0 );
    $self->bufferReady( 0 );
    $self->hqWanted('stop');

    # Nothing is waiting to start any more.
    $self->_cancelStartDeadline;

    # What HQPlayer is playing is not LMS's (hqForeign): stopping LMS must not
    # stop it. LMS's own state above is still reset.
    #
    # Any REPLY (a refusal included) means HQPlayer has processed it, so what
    # it was playing is stopped. No reply - the link dropped - leaves it kept
    # for linkDropped, which runs before _dropLink fails this.
    $self->_send( '<Stop/>', sub { $self->hqUnstopped(undef) if defined $_[1] } )
        unless $self->hqForeign;

    # DELIBERATELY NOT stopping the watchdog here.  Its lifetime is the CONTROL
    # LINK's, not the track's - see _statusWatchdog.
    return 1;
}

# A LINK DROP STOPS LMS, AND THE NEXT PLAY IS THE LISTENER'S.
# Simon's rule, 2026-09-28: "do not send any commands until it resumes the
# link, playback should be a user intervention, no resume as that cant be
# supported due to HQPlayer clearing queue"; then "lets make a restart stop and
# not pause". A first cut PAUSED instead, and a paused LMS follows a PLAYING
# HQPlayer as "resumed outside LMS" - so a local file played from HQPlayer's own
# UI after a restart started LMS's track over it, with LMS's stored volume
# (1.0.35 regression, seen live). A STOPPED LMS follows nothing, as the release
# never did.
#
# Called by Plugin::_onLinkState when a PROVEN link goes down. What HQPlayer is
# doing across the gap is unknowable - a settings change can drop the link and
# play on, a restart or config save clears its queue - so:
#
#   now          LMS stops (a track that was playing, or one held paused; a
#                load still in flight is failed by _dropLink and stopped by
#                _loadFailed, as before). The <Stop/> that stop() sends is
#                failed on the dead link - nothing is queued.
#   link back    the first push is not followed - see hqReconcile in _onStatus.
#   play         an ordinary fresh load from LMS, as after any stop. A position
#                is never resumed (CLAUDE.md, `RESUME AFTER AN OUTAGE IS
#                DECLINED`).
sub linkDropped {
    my $self = shift;

    my $controller = $self->controller or return;

    # Only a track HQPlayer was actually playing, or one LMS holds paused.
    # Stopped has nothing to stop.
    #
    # ...or one HQPlayer has ACCEPTED <Play/> for and not yet reported playing
    # (hqPlayAck without hqStarted: ~0.33s, ~2.3s on a rate change). Left out,
    # a drop there stopped nothing and the start deadline 10s later reported
    # it as a bad track - PROBLEM_OPENING, LMS moved one track on and, with the
    # link back, played it by itself. `NO LINK IS NOT A BAD TRACK`.
    my $playing = $self->hqStarted
        || $controller->isPaused
        || ( $self->hqPlayAck && !$controller->isStopped );

    # ...or LMS has already stopped it, or moved on, and HQPlayer has not yet
    # answered that <Stop/> (it can sit queued behind a slow PlaylistAdd for
    # seconds). Every flag above was reset when the stop was SENT, and hqURL
    # may name the new track by now - so what HQPlayer is still playing is only
    # in hqUnstopped. Missed, the drop kept nothing, _dropLink failed the
    # <Stop/>, and the old track played on under a stopped LMS.
    my $unstopped = $self->hqUnstopped;
    $self->hqUnstopped(undef);

    $unstopped = [] unless ref $unstopped eq 'ARRAY';

    return unless $playing || @$unstopped;

    # The uris LMS handed HQPlayer - the playing track and any pre-queued next
    # one, which HQPlayer may advance into during the gap - kept NOW, because
    # the stop below clears hqNext. See hqReconcile in _onStatus.
    $self->hqReconcile( [ grep { defined && length }
        $self->hqURL, ( $self->hqNext || {} )->{url}, @$unstopped ] );

    # LMS has already stopped (or its load is failed by _dropLink, which
    # stops it): the link-back <Stop/> is all that is left to do.
    return unless $playing;

    # Deferred one turn, as _tripStop is: this runs inside Control::_dropLink.
    Slim::Utils::Timers::killTimers( $self, \&_linkStop );
    Slim::Utils::Timers::setTimer( $self,
        Time::HiRes::time(), \&_linkStop, $self->hqGen || 0 );

    return;
}

# TRAP: setTimer calls back as ($obj, @args) - see _startDeadline.
sub _linkStop {
    my ( $self, $gen ) = @_;

    return if $self->_superseded( $gen, 'link-drop stop' );

    my $controller = $self->controller or return;

    return if $controller->isStopped;

    $log->warn( $self->name . ': control link lost - stopping' );

    # The user's own stop, as _tripStop's: it has to reach the CONTROLLER.
    $self->execute( ['stop'] );

    return;
}

# WHAT HQPLAYER MAY STILL BE PLAYING after LMS has told it to stop. stop() and
# _startTrack reset every flag linkDropped reads the moment their <Stop/> is
# QUEUED, but HQPlayer acts on it only when it is SENT - behind a slow
# PlaylistAdd that can be seconds. A drop in that window found nothing to keep,
# and the old track played on under a stopped LMS (review 2026-09-28 round 6,
# finding 1). So the uris HQPlayer was given are kept here until HQPlayer
# answers: stop()'s <Stop/> reply, or a load's PlaylistAdd reply (its own
# <Stop/> went first on the one ordered socket). linkDropped moves them into
# hqReconcile; the link-back reconcile clears them.
#
# Only when HQPlayer had LMS's track: started, or <Play/> accepted. Added to,
# not replaced - a second stop before the first is answered keeps both.
sub _keepUnstopped {
    my $self = shift;

    return unless $self->hqStarted || $self->hqPlayAck;

    my $kept = $self->hqUnstopped;

    $self->hqUnstopped( [ ( ref $kept eq 'ARRAY' ? @$kept : () ),
        grep { defined && length } $self->hqURL, ( $self->hqNext || {} )->{url} ] );

    return;
}

# LOAD LMS'S TRACK AT PLAYLIST INDEX $idx, one turn after the caller decided to.
# `playlist jump N` is controller->play(N), a full load from the track's start:
# an ABSOLUTE index, in shuffled order (Song->new's own index into
# Playlist::track). '+0' would be jumpToTime - a seek, which is not a load.
#
# Two callers, one path (review 2026-09-28 round 6, finding 5):
#   resume()      play pressed after HQPlayer played its own - LMS's playing
#                 song's index; $url undef
#   _skippedBack  LMS following a skip back at HQPlayer - $url is the track
#                 recorded at that index: LMS's playlist may have been edited
#                 since it was handed over, and an index is only a position,
#                 so the jump is made only if it still holds that track
# TRAP: setTimer calls back as ($obj, @args) - see _startDeadline.
sub _jumpTo {
    my ( $self, $gen, $idx, $url, $why ) = @_;

    return if $self->_superseded( $gen, $why );

    # A skip follow is decided now, either way - see _skippedBack.
    $self->hqSkipPending(0);

    $self->controller or return;

    if ( defined $url ) {
        my $at = eval {
            my $t = Slim::Player::Playlist::track( $self, $idx );
            ref $t ? $t->url : $t;
        };

        if ( !defined $at || $at ne $url ) {
            main::INFOLOG && $log->is_info && $log->info( $self->name
                . ": not done ($why) - LMS's playlist no longer has that track at index $idx" );
            return;
        }
    }

    main::INFOLOG && $log->is_info && $log->info( $self->name . ": $why - playlist jump $idx" );

    $self->execute( [ 'playlist', 'jump', $idx ] );

    return;
}

# HQPLAYER SKIPPED BACK to an earlier track LMS put in its playlist (its own
# skip-back, while LMS plays or is paused). Seen live 2026-09-28 on a local
# album: LMS kept playing, showing the wrong track. Simon's rule: "if the
# playlist is from LMS then it should resume LMS" - so LMS FOLLOWS, and the
# only way LMS can be told it is on another track is to load it: `playlist
# jump`, which restarts that track at HQPlayer (it has only just been skipped
# to, so the break is a moment) and puts track, clock and the next hand-over
# back in step.
#
# HQPlayer's numbers are its OWN - counted from 1 after every <PlaylistClear/>,
# never LMS's playlist index - so they are only ever read against hqItems, the
# list of what the bridge itself put there since the last full load. Every
# check below must agree, or nothing is done and LMS is left as it was:
#
#   * HQPlayer PLAYING (a skip made while it is paused is NOT followed - see
#     below), LMS playing or paused, and HQPlayer not detached (hqForeign)
#   * its `track` is BEFORE the position LMS's track holds (hqTrackNo - read
#     before this push updates it; stale pushes and a new load never move it)
#   * its `tracks_total` equals hqItems: anything added, removed or cleared
#     behind the bridge's back (HQPlayer's own UI, a flush) and the list is
#     not trusted. ONE MORE is allowed while a hand-over append is waiting for
#     its reply: HQPlayer may count it already, and it goes on the END, so
#     every earlier position still holds (review 2026-09-28 round 6, finding
#     3 - declined, the pick read as foreign and HQPlayer was detached)
#   * the uri it reports is the one recorded at that position (query stripped
#     both sides: on tier 5 that is every Qobuz track, and the two checks
#     above carry it; on local and TIDAL it pins the track)
#
# Returns 1 when a follow is scheduled - and for EVERY push after it until the
# follow has run (hqSkipPending): the caller then reads nothing more of the
# push. _readable dispatches a whole read's pushes synchronously, so a second
# push of the same skip arrives before the one-turn-later jump, and read
# normally it resumed LMS's OLD track and wrote the new one's position into its
# clock (or, on a local album, detached HQPlayer as foreign) - review
# 2026-09-28 round 6, finding 2. The volume above is still followed.
#
# A SKIP MADE WHILE PAUSED IS NOT FOLLOWED, AND THAT IS THE DECIDED BEHAVIOUR
# (Simon 2026-09-28: "its an edge case and most skips happen during playback").
# Prev on a paused HQPlayer moves it to the earlier item and it STAYS PAUSED at
# position 0 - measured read-only on the live rig with <Status subscribe="0"/>
# and <PlaylistGet picture="0"/> - so the push is PAUSED and declines on the
# first line below. The detach test AFTER this one accepts a PAUSED push, and
# _isOurUri reads only hqURL and hqNext, never hqItems, so the bridge's OWN
# earlier item reads as foreign audio: hqForeign is set and every later push is
# swallowed, which is why LMS never follows and its next play reloads LMS's own
# track. DO NOT FIX HALF OF THIS: holding the paused push here achieves nothing
# unless _isOurUri also reads hqItems, and that was declined in round 6 finding
# 3. The full measurement (21:30:58-21:31:23, 1.0.38) and the two dead ends -
# the "the follow's PlaylistClear collapses HQPlayer's queue" theory, and
# <PlaylistGet/>, which cannot help because HQPlayer does not know LMS's
# playlist indices - are in CLAUDE.md under the greppable phrase
# `A SKIP BACK MADE WHILE PAUSED IS NOT FOLLOWED`.
sub _skippedBack {
    my ( $self, $state, $attrs, $meta ) = @_;

    return 1 if $self->hqSkipPending;

    return 0 unless $state == HQP_PLAYING;

    my $want = $self->hqWanted || '';
    return 0 unless $want eq 'play' || $want eq 'pause';
    return 0 if $self->hqForeign;

    my $items = $self->hqItems;
    return 0 unless ref $items eq 'ARRAY' && @$items > 1;

    my $track = Plugins::HQPlayerBridge::Control::pick( $attrs, 'track' );
    my $total = Plugins::HQPlayerBridge::Control::pick( $attrs, 'tracks_total' );
    my $seen  = $self->hqTrackNo;

    for ( $track, $total, $seen ) {
        return 0 unless defined $_ && /^\d+\z/;
    }

    return 0 unless $track > 0 && $track < $seen;

    my $next     = $self->hqNext;
    my $appendIn = $next && ( $next->{mode} || '' ) eq 'queue' && !$next->{acked} ? 1 : 0;

    return 0 unless $total == @$items || ( $appendIn && $total == @$items + 1 );

    my $item = $items->[ $track - 1 ] or return 0;

    my $uri = $meta ? $meta->{uri} : undef;
    return 0 unless defined $uri && $uri ne '';

    return 0 unless _stripQuery($uri) eq _stripQuery( $item->{url} );

    my ( $idx, $url ) = @$item{qw( idx turl )};
    return 0 unless defined $idx && defined $url;

    main::INFOLOG && $log->is_info && $log->info( $self->name
        . ": HQPlayer skipped back to item $track of $total - LMS follows to playlist index $idx" );

    # Off until the jump's own load rebuilds it, so this one skip cannot
    # schedule a second follow once the first has run.
    $self->hqItems(undef);

    # ...and every push until then is swallowed (top of this sub). Cleared by
    # _jumpTo, or by a new generation (a stop, a load) that supersedes it.
    $self->hqSkipPending(1);

    # HQPlayer is PLAYING, so a stop it reported on the way here (as it
    # switched items) was not the end of anything. The PLAYING branch this
    # return skips is what cancels that end-of-track; without it a follow that
    # _jumpTo then declines would leave it to fire 3s later.
    $self->_cancelEndOfStream;

    Slim::Utils::Timers::killTimers( $self, \&_jumpTo );
    Slim::Utils::Timers::setTimer( $self, Time::HiRes::time(), \&_jumpTo,
        $self->hqGen || 0, $idx, $url, 'HQPlayer\'s skip back followed' );

    return 1;
}

# One hqItems entry: what HQPlayer was given, and where that track sits in
# LMS's playlist (the index `playlist jump` takes, shuffled order - it is
# Song->new's own index into Playlist::track) with its url to re-check it by.
# Plain values, not the Song: the list lives for a whole gapless run.
sub _itemFor {
    my ( $self, $url, $song ) = @_;

    return {
        url  => $url,
        idx  => scalar eval { $song->index },
        turl => scalar eval { $song->track->url },
    };
}

# A uri as HQPlayer REPORTS it: everything from the first `?` dropped. HQPlayer
# fetches a query string verbatim but strips it from every uri it reports
# (measured 2026-08-30), so anything compared with a pushed uri is compared in
# this form - on tier 5 (Qobuz) that makes every track the same `.../file`.
# undef reads as ''. The one place the strip is written: four readers
# (_handedOver, _isOurUri, _skippedBack, the link-back reconcile) had their own.
sub _stripQuery {
    my $u = shift;

    return '' unless defined $u;

    $u =~ s/\?.*\z//s;

    return $u;
}

# FORGET THE TRACK HQPlayer was playing for LMS: nothing started, nothing acked,
# nothing pre-queued or about to be, no end-of-track or start deadline pending.
# The link-back reconcile uses it on its own; _detach adds hqForeign. Written
# once because the copies drifted (review 2026-09-28, finding 8): one cancelled
# the start deadline, one did not clear hqPlayAck.
sub _forgetTrack {
    my $self = shift;

    $self->hqStarted(0);
    $self->hqPlayAck(0);
    $self->hqNext(undef);
    $self->hqArmNext(0);
    $self->_cancelEndOfStream;
    $self->_cancelStartDeadline;

    return;
}

# DETACH from HQPlayer: what it is doing is not LMS's (see hqForeign in
# _onStatus), so LMS's transport stops following it until LMS loads again, and
# stop() sends it no <Stop/>. Set BEFORE any controller call a caller makes -
# that call reaches stop(), which reads hqForeign.
sub _detach {
    my $self = shift;

    $self->hqForeign(1);
    $self->_forgetTrack;

    return;
}

# Is this uri one LMS handed HQPlayer - the current track or the pre-queued one?
# HQPlayer strips the query string from every uri it REPORTS (tier 5, measured
# 2026-08-30 - see _handedOver), so both sides are compared without it.
sub _isOurUri {
    my ( $self, $uri ) = @_;

    return 0 unless defined $uri && $uri ne '';

    my $u = _stripQuery($uri);

    # ...and the ones a link drop kept (hqReconcile): the stop that followed the
    # drop cleared hqNext, but a pre-queued track HQPlayer advanced into during
    # the gap is still LMS's, and must reach the reconcile stop, not read as
    # HQPlayer's own playback.
    my $kept = $self->hqReconcile;

    for my $mine ( $self->hqURL, ( $self->hqNext || {} )->{url},
                   ( ref $kept eq 'ARRAY' ? @$kept : () ) ) {
        next unless defined $mine && $mine ne '';
        return 1 if _stripQuery($mine) eq $u;
    }

    return 0;
}

# Volume is shared, not owned.  HQPlayer holds the real level in dB and splits
# it between the endpoint's hardware attenuator and its own software gain; LMS
# holds an 0-100 slider.  We keep the two in step:
#
#   LMS -> HQPlayer   here, over the XML channel
#   HQPlayer -> LMS   in _onStatus, from the volume="" every <Status/> carries
#
# hqVolDb is where HQPlayer ACTUALLY is - the last level it reported, not the
# last one we sent - and it stops those two directions chasing each other:
# neither side moves the other over a difference smaller than one LMS step is
# worth.  See _volTol, which is the whole answer to the snapping.
#
# The XML channel, not UPnP.  Measured on the live daemon: a command on the
# open control socket answers in ~9ms, while HQPlayer's UPnP RenderingControl
# takes 300-550ms - which was the volume lag.  The command is plain
# <Volume value="-53"/>; SetVolume/SetVolumeDB/GetVolume do not exist.
#
# THE RANGE IS THE USER'S, NOT HQPLAYER'S.  HQPlayer's output range is a
# setting: it defaults to -60...0, this development instance is -100...0, and
# BOTH ends move - a user may cap the top at -20 as well as lift the floor.  So
# nothing here is a constant; the range is read from the renderer at connect
# (refreshVolumeRange), and these two are only the fallback until it answers.
use constant HQP_VOL_MIN_DB => -100;
use constant HQP_VOL_MAX_DB => 0;

# The signal path HQPlayer last reported, as a hash.  Lazily created, because
# Slim::Utils::Accessor hands back undef until something is stored and
# `$self->hqPath->{x} = 1` on an undef would autovivify nothing useful.
sub hqPath {
    my $self = shift;

    my $p = $self->hqPathData;

    $self->hqPathData( $p = {} ) unless ref $p eq 'HASH';

    return $p;
}

sub _volMin  { my $v = $_[0]->hqVolMin; defined $v ? $v : HQP_VOL_MIN_DB }
sub _volMax  { my $v = $_[0]->hqVolMax; defined $v ? $v : HQP_VOL_MAX_DB }
sub _volSpan { my $s = $_[0]->_volMax - $_[0]->_volMin; $s > 0 ? $s : 0 }

# One LMS slider step, in dB.  This is the resolution the LMS side physically
# has: 101 positions across the range, whatever the range is.
sub _volStep { $_[0]->_volSpan / 100 }

# THE RULE THAT STOPS THE SLIDER SNAPPING.  Never move HQPlayer, and never move
# the slider, over a difference smaller than one LMS step is worth.
#
# LMS re-asserts its STORED volume at the start of every track that begins from
# stopped (Slim::Player::StreamingController, "Bug 10310"), and that is the
# whole mechanism behind "LMS changes the volume on the next track to align
# it".  A level set on the endpoint's own remote will not land on LMS's
# 101-step grid, so LMS rounds it to the nearest step - and without this
# tolerance the next track start drags the endpoint back onto that rounded
# value.  Both directions use the SAME tolerance, or they fight: whatever one
# side declines to follow, the other must decline to correct.
sub _volTol { $_[0]->_volStep / 2 }

# VERIFIED against hqplayerd 6.0.4: HQPlayer takes and reports FRACTIONAL dB.
# <Volume value="-39.25"/> comes back from <Status/> as volume="-39.25", and
# from UPnP GetVolumeDB as -10048 (= -39.25 x 256) exactly.  So the device is
# not the limit on resolution: every one of the 101 slider positions can have a
# level of its own, on any range.
#
# But it round-trips through a 32-bit float - -38.6 comes back as
# -38.599998474121094.  So quantise to a binary fraction of a dB, which
# survives both that and HQPlayer's own 1/256 dB units exactly.  The quantum is
# at most HALF an LMS step, which is what guarantees two consecutive steps can
# never land on the same level: no dead increments, on any range.
sub _volQuantum {
    my $step = $_[0]->_volStep;

    return 1 / 256 if $step <= 0;

    my $q = 1;
    $q /= 2 while $q > $step / 2 && $q > 1 / 256;

    return $q;
}

# Perl's int() truncates towards zero, so a bare int($v + 0.5) rounds negative
# values the wrong way - and every dB figure here is negative.
sub _round { my $v = shift; return $v < 0 ? -int( -$v + 0.5 ) : int( $v + 0.5 ) }

sub _quantise {
    my ( $self, $db ) = @_;

    my $q = $self->_volQuantum;

    return _round( $db / $q ) * $q;
}

# Linear in dB across the range, which IS a logarithmic taper on the signal -
# equal dB per step, the way a good analogue pot behaves.  It is also
# HQPlayer's OWN convention: its UPnP RenderingControl reported CurrentVolume
# 61 at -39 dB on this -100...0 instance, i.e. 100 x (1 - 39/100).  Matching it
# means the LMS slider and HQPlayer's own 0-100 scale read the same number, so
# LMS and the endpoint's display never disagree.
#
# A bent taper (a knee, or the sqrt curve denonavpcontrol uses) was considered
# and rejected: it makes a fixed skin increment - Material's volume step is 1,
# 3 or 5, and other skins differ - worth a different number of dB depending on
# where the slider happens to be, and it only pays off for a listener with one
# habitual level.
sub _lmsToDb {
    my ( $self, $v ) = @_;

    $v = 0 unless defined $v;
    $v = 0   if $v < 0;          # mute arrives as a persisted volume(0)
    $v = 100 if $v > 100;

    return $self->_quantise( $self->_volMax - $self->_volSpan * ( 100 - $v ) / 100 );
}

sub _dbToLms {
    my ( $self, $db ) = @_;

    my $span = $self->_volSpan or return 100;

    my $v = _round( 100 * ( $db - $self->_volMin ) / $span );

    $v = 0   if $v < 0;
    $v = 100 if $v > 100;

    return $v;
}

# HQPlayer parses the value as a float, so send the shortest exact text for it:
# "-53" stays "-53", and a quantised fraction keeps only its own digits.
sub _fmtDb {
    my $s = sprintf( '%.8f', shift );

    $s =~ s/0+$//;
    $s =~ s/\.$//;
    $s = '0' if $s eq '-0';

    return $s;
}

# LMS ramps the volume down and back up around every pause and resume, and
# fires the actual pause from the ramp's completion callback ~300ms later.
# Since those steps are temporary volumes we never forward (see volume()), the
# ramp is silent here - all it does is delay the pause by 300ms.  Skip it and
# call the callback straight away.
#
# TRAP: the DURATION still matters.  fade_volume is not only the pause ramp -
# the sleep timer calls it with the full fade-out time (fadeInSecs, up to a
# minute) and STOPS the player from the same completion callback.  Firing that
# immediately ends playback a whole fade early, which reads as the sleep timer
# firing at the wrong time.  So: run short ramps immediately, and give a long
# fade its time back before calling the caller.
#
# The audio does not actually fade.  A real ramp would have to move HQPlayer's
# own level, which is SHARED with LMS (see volume()) - the mirror in _onStatus
# would follow every step straight back into the slider, and a fade interrupted
# by a restart would leave the endpoint turned down for good.  Playing to the
# end of the fade at the set level and then stopping is the honest behaviour
# here; the timing, which is what the user set, is exact.
use constant FADE_IMMEDIATE => 1;   # seconds; at or under this, do not wait

sub fade_volume {
    my ( $self, $fade, $cb, $cbargs ) = @_;

    # _Resume parks a temporary volume of 0 before the fade-in, and
    # Client::volume reports a temporary level in preference to the real one -
    # so leaving it set would show the slider at zero after every resume.
    $self->_tempVolume(undef);

    # A fade already running is superseded by this one - a cancelled sleep
    # timer must not still stop the player when its fade would have ended.
    Slim::Utils::Timers::killTimers( $self, \&_fadeDone );

    return unless $cb;

    my $secs = abs( $fade || 0 );

    return $cb->( @{ $cbargs || [] } ) if $secs <= FADE_IMMEDIATE;

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . sprintf( ': %.0fs fade - deferring its completion', $secs ) );

    Slim::Utils::Timers::setTimer(
        $self, Time::HiRes::time() + $secs, \&_fadeDone, $cb, $cbargs );

    return;
}

sub _fadeDone {
    my ( $self, $cb, $cbargs ) = @_;

    $cb->( @{ $cbargs || [] } ) if $cb;

    return;
}

sub volume {
    my ( $self, $newvolume, $temp ) = @_;

    my $vol = $self->SUPER::volume( $newvolume, $temp );

    return $vol unless defined $newvolume;

    # TRAP: the second argument is $temp, not "force".  LMS fades the volume
    # around every pause and resume, and every step of that ramp comes through
    # here with $temp set - a temporary level that is never persisted.  Those
    # are LMS's own business: sending them on would flood HQPlayer, dip the
    # endpoint's volume on each pause, and race to land out of order.  Only a
    # real, persisted change is ours to forward.  (Mute goes through the
    # persisted path, so it still reaches HQPlayer.)
    return $vol if $temp;

    # The user set this player to fixed volume in LMS's own audio settings, so
    # the level is somebody else's to move.  See _volumeIsFixed.
    return $vol if $self->_volumeIsFixed;

    my $db = $self->_lmsToDb($newvolume);
    my $at = $self->hqVolDb;

    # The track-start re-assert lands here, with LMS's stored volume.  If
    # HQPlayer is already within one slider step of it - which is exactly the
    # case after the user has turned the endpoint's own knob to a level off
    # LMS's grid - then leave it alone.  This is the anti-snap rule.
    return $vol if defined $at && abs( $db - $at ) <= $self->_volTol;

    $self->hqVolDb($db);
    $self->hqVolSent($db);
    $self->hqVolSentAt( Time::HiRes::time() );

    $self->_send( '<Volume value="' . _fmtDb($db) . '"/>' );

    return $vol;
}

# ---------------------------------------------------------------------------
# Fixed volume.  THE ONLY SWITCH IS LMS'S OWN, AND THE PLUGIN NEVER WRITES IT.
#
# The per-player digitalVolumeControl pref is what the status query turns into
#
#     use_volume_control = (digitalVolumeControl || !hasDigitalOut) ? 1 : 0
#
# (Slim::Control::Queries).  Material and the other skins disable the slider on
# that.  LMS only allows the pref to go to 0 on a player whose hasDigitalOut is
# true, which this one is - and the same gate puts LMS's own "Volume Control:
# fixed / variable" radio on the player's Audio settings page.  Setting it to
# fixed means one thing: LMS stops driving HQPlayer's volume.  Nothing else.
#
# EARLIER BUILDS TRIED TO DETECT A FIXED HQPLAYER AND SET THAT PREF THEMSELVES.
# There is no such state to detect.  Measured 2026-09-05 against engine 6.0.4
# with <fixed volume="-3"/> configured and applied:
#
#   <VolumeRange adaptive="1" enabled="1" max="0" min="-100"/>   <- unchanged
#   hqplayerd log:  Volume max: 0 / Volume min: -100
#                   Set volume: -3.000000
#                   Control active volume range: -100 - 0 dB
#
# HQPlayer's "fixed volume" is a STARTUP LEVEL, not a lock: it sets the output
# to that level once (bypassing the startup/default volume) and the volume
# stays changeable afterwards, from HQPlayer's own UI or from the endpoint's
# device volume on an NAA like the Eversolo.  The range does not collapse, no
# flag reports it, and the word "fixed" does not appear once in 10.9MB of
# hqplayerd log.  So the two detectors that used to live here - a zero-width
# range, and three sends that changed nothing - were inferring a state that
# cannot occur, and on that inference they wrote the user's digitalVolumeControl
# pref to 0.  Simon's call 2026-09-05: "we should not be setting anything to 0".
#
# Do not reintroduce them.  See the Review Ledger.
# ---------------------------------------------------------------------------
sub _volumeIsFixed {
    my $self = shift;

    my $dvc = $serverPrefs->client($self)->get('digitalVolumeControl');

    return ( defined $dvc && !$dvc ) ? 1 : 0;
}

# ---------------------------------------------------------------------------
# Learning the range - on the control socket, like everything else.
#
# `<VolumeRange/>` is a control command.  Verified live 2026-08-28 against
# engine 6.0.4, and again 2026-09-05:
#
#   <VolumeRange adaptive="1" enabled="1" max="0" min="-100"/>
#
# min and max are PLAIN dB.  There is no 1/256 fixed-point conversion here and
# there must not be one: that was UPnP RenderingControl's unit (MinValue
# -25600), and carrying its discriminator across would be one concept on two
# carriers.  The numbers agree with hqplayerd's own log, which prints
# `Volume max: 0` / `Volume min: -100` and `Control active volume range:
# -100 - 0 dB` from the same settings.
#
# This is what retired UPnP.pm.  The control API answers "Unknown command" to
# `GetVolumeDBRange`, which is true and was measured - but that is the UPnP
# ACTION NAME, and the conclusion drawn from its absence (that the control API
# cannot report a range) was wrong.  It stopped one command short of the
# vendor's own list.
#
# `enabled` and `adaptive` are DELIBERATELY NOT READ.  `enabled` was assumed to
# be a fixed-volume flag; it is measured not to be - see _volumeIsFixed.  Both
# are logged at debug so a future engine changing them is visible without
# anything depending on them.
# ---------------------------------------------------------------------------
sub refreshVolumeRange {
    my $self = shift;

    $self->_send( '<VolumeRange/>', sub {
        my $attrs = shift or return;

        my $min = Plugins::HQPlayerBridge::Control::pick( $attrs, 'min' );
        my $max = Plugins::HQPlayerBridge::Control::pick( $attrs, 'max' );

        return unless defined $min && defined $max;

        main::DEBUGLOG && $log->is_debug && $log->debug( $self->name
            . ": VolumeRange min=$min max=$max"
            . ' enabled=' . ( Plugins::HQPlayerBridge::Control::pick( $attrs, 'enabled' )  // '?' )
            . ' adaptive=' . ( Plugins::HQPlayerBridge::Control::pick( $attrs, 'adaptive' ) // '?' ) );

        # A range with no width would mean HQPlayer is not attenuating at all.
        # No configuration is known to report one - HQPlayer's own fixed-volume
        # setting leaves the range at full width - so this only declines to
        # store a nonsense range, and never decides anything about the slider.
        return if $max - $min <= 0;

        $self->_setRange( $min, $max );

        return;
    } );

    return;
}

sub _setRange {
    my ( $self, $min, $max ) = @_;

    return if defined $self->hqVolMin
           && defined $self->hqVolMax
           && $self->hqVolMin == $min
           && $self->hqVolMax == $max;

    $log->info( $self->name . ": HQPlayer volume range is ${min}dB to ${max}dB ("
        . sprintf( '%.2f', ( $max - $min ) / 100 ) . 'dB per LMS step)' );

    $self->hqVolMin($min);
    $self->hqVolMax($max);

    # The slider's meaning just changed under it.  Re-derive its position from
    # where HQPlayer actually is, or it would show the old range's number and
    # the next track start would act on it.
    my $at = $self->hqVolDb;

    $self->execute( [ 'mixer', 'volume', $self->_dbToLms($at) ] ) if defined $at;

    return;
}

# How long after our own send a status push is still read as an answer to it.
# The stream runs at ~1/s, so a couple of seconds covers the crossing case.
use constant CLAMP_WINDOW  => 3;

# ---------------------------------------------------------------------------
# The inbound half of the sync: HQPlayer's own level, off every <Status/>.
# ---------------------------------------------------------------------------
sub _followVolume {
    my ( $self, $db ) = @_;

    # hqVolDb is where HQPlayer IS, so record it before anything else decides
    # what to do about it - including the mixer command at the end, which lands
    # back in our own volume() and must find the level already current.
    $self->hqVolDb($db);

    $self->_learnFromClamp( $db );

    return if $self->_volumeIsFixed;

    # Compare against what the SLIDER means, not against the last value we
    # sent.  A level set on the endpoint's own remote will not land on LMS's
    # 101-step grid, and anything within half a step is the same slider
    # position as far as LMS can express it - so following it would only round
    # the user's own setting for them.  The outbound guard declines to correct
    # the same difference, which is what keeps the two from disagreeing.
    #
    # Read the PERSISTED volume rather than $self->volume: _Resume parks a
    # temporary 0 before its fade-in, and a push landing in that window would
    # otherwise read as "the endpoint just dropped to the floor".  A muted
    # player stores its level negated, and mutes to the floor.
    my $stored = $serverPrefs->client($self)->get('volume') || 0;
    my $ours   = $self->_lmsToDb( $stored > 0 ? $stored : 0 );

    return if abs( $db - $ours ) <= $self->_volTol;

    # FOLLOW IT, WHATEVER IT IS.  An earlier build refused an INCREASE in the
    # seconds after a link-up, because a re-registering endpoint announces its
    # own stored level and once jumped the output +21dB unasked.
    #
    # It was removed 2026-08-30 at Simon's call: the trigger it used
    # (`transport_serial`) turns over at EVERY TRACK BOUNDARY, not just on a
    # re-registration, so the guard was armed for ten seconds after every
    # track change and pulled back the user's OWN volume changes.  A control
    # that second-guesses the person holding the remote is worse than the
    # noise it was protecting against.
    #
    # If this is ever revisited, the trigger has to be something that means
    # "the endpoint re-registered" and nothing else - transport_serial is not
    # that signal.
    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ": volume changed outside LMS to ${db}dB - following" );

    # Go through the mixer command rather than the accessor: it is what
    # notifies Material and anything else watching the slider.
    $self->execute( [ 'mixer', 'volume', $self->_dbToLms($db) ] );

    return;
}

# The fallback for a range the renderer will not report, and the only route
# that survives the user reconfiguring HQPlayer without a reconnect: ask for a
# level beyond the limit and HQPlayer answers with the limit itself.  VERIFIED
# live - <Volume value="-120"/> on the -100 instance reports back
# volume="-100".
#
# Deliberately conservative: it only reads a reply as a clamp when we asked for
# the limit we already believe in, or beyond it.  Anything looser would let a
# knob turn on the endpoint that happened to land inside the window be mistaken
# for a limit, which would collapse the range.
sub _learnFromClamp {
    my ( $self, $db ) = @_;

    my $sent = $self->hqVolSent;

    return unless defined $sent;
    return if ( Time::HiRes::time() - ( $self->hqVolSentAt || 0 ) ) > CLAMP_WINDOW;

    my $tol = $self->_volTol;

    if ( $db > $sent + $tol && $sent <= $self->_volMin + $tol ) {
        $self->hqVolSent(undef);
        $self->_setRange( $db, $self->_volMax );
    }
    elsif ( $db < $sent - $tol && $sent >= $self->_volMax - $tol ) {
        $self->hqVolSent(undef);
        $self->_setRange( $self->_volMin, $db );
    }

    return;
}

# ---------------------------------------------------------------------------
# Status polling - this is what drives the LMS side of the state machine.
# ---------------------------------------------------------------------------
sub _startPolling {
    my $self = shift;

    # One <Status/> subscribes; HQPlayer pushes the rest. Control.pm routes
    # every Status message here, asked for or not.
    $self->_send('<Status/>');

    $self->hqLastStatus( Time::HiRes::time() );

    Slim::Utils::Timers::killTimers( $self, \&_statusWatchdog );
    Slim::Utils::Timers::setTimer( $self, Time::HiRes::time() + STATUS_WATCHDOG, \&_statusWatchdog );

    return;
}

sub _stopPolling {
    my $self = shift;

    Slim::Utils::Timers::killTimers( $self, \&_statusWatchdog );

    return;
}

# Two jobs, and the second one is why this runs for as long as the CONTROL LINK
# does rather than for as long as a track does.
#
# It re-subscribes if the status stream lapses, which is what it was written
# for.  But the `<Status/>` it sends is also the only thing that ever proves
# the link is alive: the reader learns a link is dead from an EOF, and a host
# that is powered off, asleep or unplugged sends no EOF at all - the socket
# just goes quiet and `connected` stays 1 for ever.  A send with no reply trips
# REPLY_TIMEOUT, which drops the link properly, so a dead peer is noticed in
# about STATUS_WATCHDOG + REPLY_TIMEOUT seconds.
#
# It used to start at a track load and stop at a stop, so an IDLE player - the
# state a switched-off endpoint leaves you in for days - had no watchdog and no
# command in flight, and nothing could ever notice: the player went on reading
# "Connected" in the Apps list and the live view long after the instance was
# gone, and never reconnected.
#
# It never becomes a busy poll: it only sends when NOTHING has arrived for
# STATUS_WATCHDOG seconds, so on a playing instance - which pushes ~1/s - it
# fires not at all.
sub _statusWatchdog {
    my $self = shift;

    Slim::Utils::Timers::setTimer( $self, Time::HiRes::time() + STATUS_WATCHDOG, \&_statusWatchdog );

    my $ctl = $self->hqControl;
    return unless $ctl && $ctl->connected;

    my $quiet = Time::HiRes::time() - ( $self->hqLastStatus || 0 );
    return if $quiet < STATUS_WATCHDOG;

    main::DEBUGLOG && $log->is_debug && $log->debug(
        $self->name . sprintf( ': no status for %.0fs, re-subscribing', $quiet ) );

    $self->_send('<Status/>');

    return;
}

# LMS will not write player.source debug to log.txt, so report the controller's
# own state alongside ours.  pause() is a silent no-op unless playingState is
# PLAYING(3) or PAUSED(4) - BUFFERING(1) and WAITING_TO_SYNC(2) both still
# report mode="play" to a status query, which makes a stuck state invisible.
my @PLAYING_STATE = qw(STOPPED BUFFERING WAITING_TO_SYNC PLAYING PAUSED);
my @STREAM_STATE  = qw(IDLE STREAMING STREAMOUT TRACKWAIT);

sub _ctlState {
    my $c = shift or return '';

    my $p = $c->{'playingState'};
    my $s = $c->{'streamingState'};

    return sprintf( ' [playing=%s streaming=%s]',
        defined $p ? ( $PLAYING_STATE[$p] || $p ) : '?',
        defined $s ? ( $STREAM_STATE[$s]  || $s ) : '?' );
}

# Does this status push describe the track we have MOVED ON FROM?
#
# HQPlayer pushes status ~1/s, so a track change (stop, then set the next URI
# and play) always straddles one or two of them, and a push describing the old
# track can arrive after we have set up the new one.  Read as current, a stale
# PLAYING latches the start of a track HQPlayer has not begun, and the stop
# that follows it then reads as end-of-track - LMS advances, and the track it
# has just started is skipped.
#
# The test is deliberately one-sided: a push counts as stale only when its uri
# is EXACTLY the one we were playing before and is not the current one.
# Anything unrecognised - a uri HQPlayer has normalised, a missing metadata
# child, or a url HQPlayer never echoed back - is
# treated as current, so this can only ever suppress a push we can positively
# identify as belonging to the previous track.  It can never wedge playback.
use constant STALE_LIMIT => 5;

sub _isStale {
    my ( $self, $uri ) = @_;

    return 0 unless defined $uri && $uri ne '';

    my $prev = $self->hqPrevURL;

    if ( !( defined $prev && $prev ne '' && $uri eq $prev ) ) {
        $self->hqStaleRun( 0 );
        return 0;
    }

    my $cur = $self->hqURL;

    if ( defined $cur && $uri eq $cur ) {
        $self->hqStaleRun( 0 );
        return 0;
    }

    # THE SUPPRESSION IS BOUNDED, and it has to be.
    #
    # This test suppresses a push because our bookkeeping says it describes a
    # track we have moved on from.  If that bookkeeping is ever WRONG - and a
    # spurious hand-over made it wrong, live - then every push is suppressed,
    # the position freezes, LMS keeps showing a track HQPlayer is not playing,
    # and there is no path out of it short of restarting the player.
    #
    # A track change straddles one or two pushes, which is what this exists
    # for; it never legitimately straddles five.  Past that, HQPlayer's account
    # of what it is playing beats ours, so adopt it and carry on.  A few
    # seconds of wrong elapsed time is a far better failure than a player that
    # has to be restarted.
    my $run = ( $self->hqStaleRun || 0 ) + 1;
    $self->hqStaleRun( $run );

    if ( $run > STALE_LIMIT ) {
        $log->warn( $self->name
            . ": $run consecutive status pushes suppressed as stale - our idea of the"
            . " current track is wrong.  Adopting HQPlayer's: $uri" );

        $self->hqPrevURL( undef );
        $self->hqURL( $uri );
        $self->hqStaleRun( 0 );

        return 0;
    }

    main::DEBUGLOG && $log->is_debug && $log->debug(
        $self->name . ": ignoring a status push for the previous track ($run)" );

    return 1;
}

# Has HQPlayer advanced into the track we pre-queued?
#
# THIS IS THE SIGNAL THAT REPLACES state 0 BETWEEN TRACKS.  With two items on
# HQPlayer's playlist it never stops at a track boundary - which is the point -
# so the transition has to be read out of the status stream some other way.
# Two attributes carry it, and either is enough:
#
#   * `track` is HQPlayer's own playlist index, numbered from 1, and it is on
#     every <Status/> next to `tracks_total`.  This is the primary signal and
#     it works whatever the uri looks like.
#   * the <metadata uri=""> child, which on tier 1 is unique per track.  Kept
#     as corroboration for an engine that does not report `track`.
#
# BOTH ARE ONE-SIDED.  This only runs while something has actually been
# pre-queued (`hqNext`, mode `queue`), so neither can misfire on ordinary
# single-track playback, and the uri test additionally has to match the exact
# url we queued.  The worst either can do is fail to notice an advance, which
# degrades to the pre-gapless behaviour: HQPlayer reaches the end of its
# playlist, reports state 0, and LMS loads the next track the slow way.
sub _handedOver {
    my ( $self, $track, $meta ) = @_;

    my $next = $self->hqNext;

    return 0 unless $next && $next->{mode} eq 'queue';

    # Not until HQPlayer has CONFIRMED it holds the track.  Before the ack
    # there is nothing to advance into, and an index that moves inside that
    # window is describing something else.
    return 0 unless $next->{acked};

    my $seen = $self->hqTrackNo;
    my $uri  = $meta ? $meta->{uri} : undef;
    my $want = $next->{url} || '';

    # THE URI IS A VETO, NOT A HINT.  This is the correction to the first cut,
    # which took "the playlist index changed" OR "the uri matches" and fired on
    # either.  Live, it declared the hand-over 0.2s after queueing the track -
    # while HQPlayer was still playing the previous one.
    #
    # A SPURIOUS ADVANCE IS THE WORST FAILURE IN THIS FILE, because it is not
    # self-correcting: it points hqURL at a track HQPlayer is not playing and
    # hqPrevURL at the one it IS, so _isStale then suppresses EVERY push from
    # then on as "the previous track".  Position freezes, LMS shows the wrong
    # track, and nothing recovers it.
    #
    # On tier 1 every track has its own url, so a push naming a url that is not
    # the one we queued is positive evidence the hand-over has NOT happened,
    # whatever the index says.  Require the match; never merely prefer it.
    # ...UNLESS THE TWO TRACKS SHARE A URL, in which case the uri cannot tell
    # them apart and "HQPlayer is playing $want" is true before the advance as
    # well as after.  That fires instantly: observed live with the same track
    # twice in a row, two advances 0.2s apart, and LMS skipped an entry.
    # A duplicate in the queue and repeat-one both produce it.
    # ...AND UNLESS HQPLAYER HAS STRIPPED THE PART THAT MADE THEM DIFFERENT.
    #
    # HQPlayer removes the QUERY STRING from every uri it reports - the same
    # display quirk that faked the old "it cannot fetch a `?` url" rule. On
    # tier 5 the whole identity of a track is in that query string, so every
    # Qobuz track comes back as the identical `.../file` and the uri carries
    # ZERO discriminating information:
    #
    #   uri =.../file                                  <- reported, every track
    #   want=.../file?uid=355122&eid=193171336&hmac=..  <- what we queued
    #
    # Treating that as a veto meant the hand-over could NEVER be detected on a
    # streaming service: LIVE 2026-08-30, `track` went 1 -> 2 (the advance
    # demonstrably happened, and it sounded gapless) while every check said
    # "not yet". LMS never advanced, the next track was never armed, and
    # HQPlayer ran out of playlist and stopped mid-album with time still on the
    # counter.
    #
    # So compare like for like, on the stripped form. When the two tracks are
    # indistinguishable once stripped, the uri cannot tell them apart and this
    # is exactly the ambiguous case already handled below - fall through to the
    # index. Local tiers have no query string, so nothing changes for them.
    my $wantBase = _stripQuery($want);
    my $prevBase = _stripQuery( $self->hqURL );

    my $ambiguous = ( $wantBase ne '' && $wantBase eq $prevBase );

    my $moved;

    if ( !$ambiguous && defined $uri && $uri ne '' ) {
        # Both sides stripped: what HQPlayer reports never has a query string.
        $moved = ( _stripQuery($uri) eq $wantBase );
    }
    else {
        # Nothing to judge by but the index, so only an INCREASE counts:
        # HQPlayer reports track="0" whenever it is not playing, so "changed"
        # reads an ordinary stop as an advance.
        # `$seen > 0` is belt and braces for the same thing: a baseline of 0
        # means "HQPlayer was not playing when we last looked", which is not a
        # position to measure an advance from. See the note at hqTrackNo.
        $moved = ( defined $track && defined $seen
                   && $track =~ /^\d+$/ && $seen =~ /^\d+$/
                   && $seen > 0
                   && $track > $seen );
    }

    main::DEBUGLOG && $log->is_debug && $log->debug( $self->name
        . sprintf( ': hand-over check - track=%s seen=%s uri=%s want=%s%s -> %s',
            defined $track ? $track : '?', defined $seen ? $seen : '?',
            defined $uri ? $uri : '(none)', $want,
            $ambiguous ? ' (same url - index only)' : '',
            $moved ? 'ADVANCED' : 'not yet' ) );

    return 0 unless $moved;

    my $controller = $self->controller or return 0;

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ': HQPlayer advanced into the pre-queued track' . _ctlState($controller) );

    $self->hqNext( undef );

    # The pre-queued track is now the current one.  hqStarted and hqPlayAck
    # both stay set: HQPlayer never stopped, and the <Play/> that is running is
    # still the one we sent - which is exactly why there is no re-arming of
    # hqExpectStop here either.  A stop from now on is a real end of playlist.
    $self->hqPrevURL( $self->hqURL );
    $self->hqURL( $next->{url} );
    $self->hqTier( $next->{tier} ) if defined $next->{tier};
    $self->_rememberArt( $next->{art} );

    # Position is HQPlayer's own, and it restarts with the new track.  The seek
    # offset belonged to the track that has just finished; a hand-over is never
    # seeked (see _canHandOver), so the new one starts at zero.
    $self->hqPosition( 0 );
    $self->hqSeekOffset( 0 );
    $self->hqStartedAt( Time::HiRes::time() );

    # Started in the PLAYING row of the state table is _Playing: it retires the
    # song that finished and promotes the one that was streaming.  It is the
    # ONLY thing to report - there was no end of stream and no stop, and saying
    # otherwise would make LMS load the track it is already playing.
    $controller->playerTrackStarted($self);

    # And line up the one after it.
    $self->_armNextTrack;

    return 1;
}

sub _onStatus {
    my ( $self, $attrs, $raw ) = @_;

    $self->hqLastStatus( Time::HiRes::time() );

    my $controller = $self->controller or return;

    my $state = Plugins::HQPlayerBridge::Control::pick( $attrs, 'state' );
    return unless defined $state && $state =~ /^\d+$/;

    # Position: HQPlayer gives a plain seconds attribute, and also a min/sec
    # pair. Prefer the former, fall back to reassembling the latter.
    my $pos = Plugins::HQPlayerBridge::Control::pick( $attrs, 'position' );

    if ( !defined $pos || $pos !~ /^[\d.]+$/ ) {
        my $mn = Plugins::HQPlayerBridge::Control::pick( $attrs, 'min' );
        my $sc = Plugins::HQPlayerBridge::Control::pick( $attrs, 'sec' );
        $pos = ( $mn || 0 ) * 60 + ( $sc || 0 ) if defined $mn || defined $sc;
    }

    # The real stream format lives on a <metadata/> child of <Status/>, not on
    # the root element.  The same child carries the uri HQPlayer is playing,
    # which is the only per-track identity in the status stream.
    my $stale = 0;
    my $meta;

    if ( $raw && $raw =~ /<metadata\b/ ) {
        ($meta) = Plugins::HQPlayerBridge::Control::parseChildren( $raw, 'metadata' );

        if ($meta) {
            $stale = $self->_isStale( $meta->{uri} );

            if ( !$stale ) {
                $self->hqRate( $meta->{samplerate} );
                $self->hqBits( $meta->{bits} );
                $self->hqMime( $meta->{mime} );
            }
        }
    }

    $self->hqRate( $self->hqRate || Plugins::HQPlayerBridge::Control::pick( $attrs, 'active_rate' ) );

    # THE SIGNAL PATH, and it costs nothing: every one of these rides the
    # <Status/> push we are already subscribed to, so reading them adds no
    # command and no round trip.
    #
    # The two halves are on DIFFERENT elements, and that is the whole point of
    # showing them together.  The <metadata/> child above is the SOURCE - what
    # LMS handed over - while these root attributes are what HQPlayer is
    # actually feeding the NAA after its DSP.  Measured live 2026-09-05: a
    # 44100/16 FLAC arriving as 96000/24 PCM.
    #
    # `active_filter` and `active_shaper` come through as NAMES
    # ("poly-sinc-gauss-long", "TPDF"), so no GetFilters/GetShapers lookup is
    # needed.  <State/> carries only the numeric ids (filter1x=37, filterNx=40,
    # shaper=7) and would need one - which is exactly why these are read here
    # and not there.  HQPlayer reports the filter ACTUALLY IN USE, so a 44.1k
    # source shows the 1x filter and a 96k source the Nx one; that is the
    # honest answer to "what is it doing now", not a copy of both dropdowns.
    for my $f (qw( active_rate active_bits active_mode active_filter active_shaper process_speed )) {
        my $v = Plugins::HQPlayerBridge::Control::pick( $attrs, $f );
        $self->hqPath->{$f} = $v if defined $v && $v ne '';
    }

    # Volume changed at HQPlayer, or on the endpoint's own remote: mirror it
    # into LMS so the two never diverge.  Every <Status/> carries it in dB, so
    # this costs nothing extra - the subscribe is already running.
    my $db = Plugins::HQPlayerBridge::Control::pick( $attrs, 'volume' );

    $self->_followVolume( $db + 0 )
        if defined $db && $db =~ /^-?[\d.]+$/;

    # THE FIRST PUSH AFTER A LINK DROP - see linkDropped. LMS stopped at the
    # drop, and HQPlayer's own state is not followed now: a settings change can
    # leave it PLAYING (the link drops, the audio does not), a restart leaves it
    # STOPPED with its queue cleared. Nothing below may read this push as a
    # change made outside LMS.
    #
    # The one command sent is <Stop/>, and ONLY to an HQPlayer still playing a
    # track LMS handed it (the uris linkDropped kept), so LMS's music does not
    # play on under a stopped LMS. Anything else HQPlayer is playing - a local
    # file from its own UI, another controller - is not LMS's, and is left
    # alone. It goes out only now, on the link that has come back.
    #
    # AHEAD OF THE STALE TEST, and ahead of the bookkeeping below. Play
    # pressed during the outage fails on the down link, but _startTrack has
    # already made the track HQPlayer is playing hqPrevURL - so its pushes
    # read as stale, and behind `return if $stale` the <Stop/> waited for
    # STALE_LIMIT pushes (~5s) until _isStale adopted it. Nothing of this
    # push is applied either way (it returns).
    #
    # A LOAD'S hqPlayAck IS NEVER THE ONE CLEARED HERE, and not because of
    # which reply comes first - that depends on when the load was queued. One
    # queued while the link was CONNECTING goes out ahead of the link-up
    # <Status/>, so its PlaylistAdd reply arrives FIRST; one sent after
    # link-up comes behind the <Status/> reply. What holds either way: the
    # PlaylistAdd reply clears hqReconcile (_queueTrack), and it always
    # precedes that load's <Play/> ack. So by the time a load can have an
    # ack, no reconcile is left to clear it. (Review 2026-09-28 round 6,
    # finding 4: this said the link-up reply was always first.)
    if ( my $ours = $self->hqReconcile ) {
        $self->hqReconcile(0);

        # linkDropped moved these into $ours; anything a dead-link stop added
        # since is covered by the same decision - see _keepUnstopped.
        $self->hqUnstopped(undef);

        # With LMS not loading anything (stopped at the drop), no track
        # change is straddling this push, so there is nothing for the stale
        # test to protect - and a failed load's hqPrevURL, naming the track
        # HQPlayer still reports, would run the stale count up to a false
        # "our idea of the current track is wrong" adoption. A load in
        # flight ('play') keeps it: its straddle is what the test is for.
        $self->hqPrevURL(undef) if ( $self->hqWanted || '' ) ne 'play';

        $self->_forgetTrack;

        my $uri = $meta ? $meta->{uri} : undef;

        # Compared without the query string, as _isOurUri does: HQPlayer strips
        # it from every uri it REPORTS, so on tier 5 the kept '.../file?...'
        # never equals the pushed '.../file' and the <Stop/> never went out.
        my $u = _stripQuery($uri);

        if (   $state == HQP_PLAYING
            && ( $self->hqWanted || '' ) ne 'play'
            && $u ne ''
            && ref $ours eq 'ARRAY'
            && grep { _stripQuery($_) eq $u } @$ours )
        {
            main::INFOLOG && $log->is_info && $log->info( $self->name
                . ': HQPlayer played on through the link drop - stopping it to match LMS' );

            # KEPT UNTIL HQPLAYER ANSWERS, exactly as stop()'s <Stop/> is - this
            # is the THIRD stop-sender, and _keepUnstopped cannot be called
            # here: _forgetTrack above has already cleared the
            # hqStarted/hqPlayAck gate it tests. So the uri is recorded
            # directly. Missed, a SECOND drop inside this stop's reply window
            # kept NOTHING - hqStarted/hqPlayAck are 0 and LMS is stopped, so
            # linkDropped returns on !$playing before it ever reads hqURL - set
            # no hqReconcile, and no further <Stop/> was sent by any path:
            # HQPlayer played on for good under a stopped LMS. Reachable by a
            # restart, a link-back, and a second restart (tools/hqrestart).
            # (Review 2026-09-28 round 7, finding 1.)
            $self->hqUnstopped( [$uri] );

            $self->_send( '<Stop/>',
                sub { $self->hqUnstopped(undef) if defined $_[1] } );
        }

        return;
    }

    # SKIP BACK AT HQPLAYER, to an earlier track LMS put in its playlist - see
    # _skippedBack. LMS follows it with a jump; nothing else in this push is
    # read. AHEAD OF THE STALE TEST: on a local album the track HQPlayer went
    # back to is usually hqPrevURL, so its pushes read as stale and were
    # suppressed, then ADOPTED after STALE_LIMIT and followed as a resume of
    # LMS's own track - LMS showing one track while HQPlayer played another.
    return if $self->_skippedBack( $state, $attrs, $meta );

    # Volume is a property of the instance, not of the track, so it is followed
    # even from a stale push.  Position and transport state are not: they
    # describe a track we have already moved on from.
    return if $stale;

    # HQPLAYER PLAYING SOMETHING THAT IS NOT LMS'S - a local file from its own
    # UI, another controller - while LMS is not playing. Simon's rule
    # 2026-09-28: "I played directly from HQPlayer - this should never affect
    # LMS." The PLAYING branch below read "LMS paused + HQPlayer playing" as a
    # resume on HQPlayer's remote WHATEVER was playing (release behaviour since
    # the follow was written), so LMS resumed its own track - and its stored
    # volume went out with it. Now: once a push names a uri LMS never handed
    # over, HQPlayer is DETACHED from LMS's transport until LMS next loads a
    # track - no resume, no clock, no end-of-track, and stop() sends no <Stop/>.
    # Only the volume (above) is still followed: HQPlayer is the master. The
    # next play in LMS reloads LMS's track - see resume().
    if (   !$self->hqForeign
        && ( $self->hqWanted || '' ) ne 'play'
        && ( $state == HQP_PLAYING || $state == HQP_PAUSED ) )
    {
        my $uri = $meta ? $meta->{uri} : undef;

        if ( defined $uri && $uri ne '' && !$self->_isOurUri($uri) ) {
            main::INFOLOG && $log->is_info && $log->info( $self->name
                . ": HQPlayer is playing something LMS did not hand it ($uri) - not following" );

            $self->_detach;
        }
    }

    return if $self->hqForeign;

    # Did HQPlayer advance into a track we handed it early?  This has to run
    # before the position below, because from this push on the position belongs
    # to the NEW track.
    my $track = Plugins::HQPlayerBridge::Control::pick( $attrs, 'track' );

    # THE PLAYLIST CURSOR, AND WHY IT IS READ HERE RATHER THAN WITH `track`.
    #
    # `track_serial` counts ADVANCES OF HQPLAYER'S PLAYLIST CURSOR, and it is
    # the only field that survives the push which blanks everything else.
    # Measured live 2026-09-10 across every transition type:
    #
    #   track started          4 -> 5    cursor moved
    #   gapless boundary       2 -> 3    cursor moved
    #   END of the playlist    3 -> 4    cursor moved (past the last item)
    #   pause, then resume     5 -> 5    unchanged
    #   stopped 12s into a track  5 -> 5 unchanged
    #
    # So it does NOT say "a next track exists" - it stepped at the end of a
    # one-track list where nothing followed. What it says is whether the track
    # RAN OUT or was ABANDONED, and that is the question the stop path below
    # actually needs. Whether a completed track is a boundary or the end of the
    # playlist is LMS's to answer, not HQPlayer's - see the HQP_STOPPED branch.
    my $serial = Plugins::HQPlayerBridge::Control::pick( $attrs, 'track_serial' );

    $serial = undef unless defined $serial && $serial =~ /^\d+$/;

    # Compared BEFORE it is stored: the blanked push may already carry the NEW
    # value, so storing first would erase the very difference being tested.
    my $seenSerial = $self->hqTrackSerial;

    # ...BUT WITH A NEXT TRACK HANDED OVER, MEASURED FROM THE HAND-OVER, NOT
    # FROM THE PREVIOUS PUSH. The cursor does NOT always step in the stopped
    # push. HQPlayer steps it at `End of track` / `Next`, and the stop is its
    # `Idle for tail`, a moment later; a push in between carries the new value
    # while still reporting PLAYING the old track. Captured on the rig
    # 2026-12-06, a Qobuz 44.1k -> 48k boundary, HQPlayer logging
    # `End of track` + `Next` at 12:06:44 and `Idle for tail` at 12:06:45:
    #
    #   12:06:44.455  state=2 track=3 track_serial=14   <- A playing
    #   12:06:44.870  state=2 track=3 track_serial=15   <- still A, cursor moved
    #   12:06:45.080  state=0 track=0 track_serial=15   <- the stop: "unchanged"
    #   12:06:47.391  state=2 track=4 track_serial=15   <- B playing
    #
    # Against the previous push that stop read as ABANDONED: LMS was stopped
    # and HQPlayer detached while it went on to play B - LMS frozen on A. The
    # same pair 12 minutes earlier had the step IN the stopped push and handed
    # over; which push carries it is luck. The cursor as it stood when the next
    # track was handed over (the stamp _appendTrack and _handOver put on
    # hqNext, while that track was still playing) is the same value whichever
    # push the step lands in. Nothing handed over, or nothing stamped: the
    # previous push, exactly as before.
    my $held = $self->hqNext;

    my $fromSerial = ( $held && defined $held->{serial} ) ? $held->{serial} : $seenSerial;

    my $cursorMoved = defined $serial && defined $fromSerial && $serial > $fromSerial;

    # HQPLAYER HAS FINISHED THE PLAYING TRACK - remembered ON the hand-over.
    #
    # The first push with the cursor past the hand-over's stamp is HQPlayer's
    # `End of track` / `Next`. The mark lives on the handed-over item, so it
    # goes with it: B entered (_handedOver), a load, a seek, a stop, a playlist
    # edit (flush). Only resume() reads it. LATCHED, never recounted: a pause
    # that reaches HQPlayer in its gap between tracks makes it step the cursor
    # AGAIN, back onto the finished track (captured 2026-12-06 14:26:09, stamp
    # 73 -> 74 at the end -> 75 back on A) - see resume().
    $held->{ended} = 1 if $held && defined $held->{serial} && $cursorMoved;

    $self->hqTrackSerial($serial) if defined $serial;

    # ...AND IT IS READ AND STORED BEFORE THE HAND-OVER CHECK BELOW.
    #
    # `_handedOver` ends by calling `_armNextTrack`, and for a LOCAL track LMS
    # answers `playerReadyToStream` by re-entering `play()` SYNCHRONOUSLY - the
    # whole chain, ReadyToStream -> _NextIfMore -> _getNextTrack -> getNextSong
    # ("the simple case", which calls its success callback inline for a file)
    # -> NextTrackReady -> _StreamIfReady -> _Stream -> play(), is direct calls
    # with no timer anywhere. So `_appendTrack` runs INSIDE this sub, and the
    # `serial` it stamps on the held item is whatever is stored at that moment.
    #
    # Stored after the check, every append chained off a hand-over was stamped
    # with the PREVIOUS cursor - one low. The first append of a run was right
    # (it is armed from the PLAYING branch, below the store) which is why the
    # suites were green. From the second boundary on, _endOfStream then read
    # the difference as 2 rather than 1, decided the held track had already
    # played, and reported the end of the playlist instead of loading it -
    # which is exactly the mid-album stop 0.2.82 was written to remove.
    #
    # $seenSerial, $fromSerial and $cursorMoved are still taken BEFORE the
    # store - and $fromSerial before _handedOver can clear hqNext - so the stop
    # classification below is unchanged. DO NOT MOVE THIS BACK DOWN.

    $self->_handedOver( $track, $meta ) if $self->hqNext;

    # ZERO IS NOT A PLAYLIST POSITION, AND MUST NEVER BECOME THE BASELINE.
    # HQPlayer numbers its playlist from 1 and reports track="0" whenever it is
    # not playing - including in the push that arrives between the <Play/> ack
    # and its index catching up, where `state` already reads as playing.
    # Storing that 0 makes the NEXT push (track="1") look like an increase, and
    # the ambiguous-url path fires on exactly that. Live 2026-08-30:
    #
    #   12:47:07.7074  _onStatus     HQPlayer is playing        <- track="0"
    #   12:47:07.7078  _armNextTrack asking LMS for the next track
    #   12:47:08.0498  _handedOver   track=1 seen=0 -> ADVANCED <- WRONG
    #   12:47:08.0502  _armNextTrack asking LMS for the next track
    #
    # LMS advanced into a track HQPlayer was not playing, armed again, and
    # queued a THIRD track. It stayed exactly one track ahead for the rest of
    # the album. The `>` test was already there to stop a STOP reading as an
    # advance; it does not help when 0 is the baseline, because 0 -> 1 is an
    # increase. Whether it happens is a race on how fast HQPlayer's index
    # catches up, which is why identical code was clean on earlier loads.
    $self->hqTrackNo($track)
        if defined $track && $track =~ /^\d+$/ && $track > 0;


    if ( defined $pos && $pos =~ /^[\d.]+$/ ) {
        $self->hqPosition( $pos + 0 );
        # Store the stream-relative value, so anything reading the plain
        # accessor sees the same figure our override reports.
        my $rel = $pos - ( $self->hqSeekOffset || 0 );
        $self->SUPER::songElapsedSeconds( $rel > 0 ? $rel : 0 );
    }


    if ( $state == HQP_PLAYING ) {

        # Playing again, so any stop we were holding was a track boundary.
        $self->_cancelEndOfStream;

        # Only once HQPlayer has accepted Play for the CURRENT track is a
        # PLAYING push evidence that THIS track is running.  Before that it is
        # the previous one still winding down, and treating it as a start both
        # disarms the end-of-track guard and reports a track as started that
        # HQPlayer has not begun.
        my $ack = $self->hqPlayAck;

        $self->hqExpectStop( 0 ) if $ack;

        # Resumed at HQPlayer itself, or on the endpoint's own remote.
        if ( ( $self->hqWanted || '' ) eq 'pause' ) {

            main::INFOLOG && $log->is_info && $log->info(
                $self->name . ': resumed outside LMS - following' . _ctlState($controller) );

            # Set this FIRST: the resume below calls back into our resume(),
            # which must not send <Play/> to something already playing.
            $self->hqWanted('play');

            # Resume in any other state is _Invalid and only logs an error.
            $controller->resume if $controller->isPaused;
        }

        if ( $ack && !$self->hqStarted ) {
            $self->hqStarted( 1 );
            $self->hqStartedAt( Time::HiRes::time() );

            # A track that actually plays is the proof the link and the daemon
            # are healthy, so the consecutive-failure run starts again from
            # here. This is the ONLY reset besides the trip itself.
            $self->hqFailRun( 0 );

            # It started within the deadline - that is what the deadline was
            # waiting for.
            $self->_cancelStartDeadline;

            main::INFOLOG && $log->is_info && $log->info(
                $self->name . ': HQPlayer is playing' . _ctlState($controller) );

            # Started, and then - separately - ReadyToStream.
            #
            # ReadyToStream while a track is playing is the "I can take another
            # stream" signal, and LMS answers it by resolving the next song and
            # calling play() again.  That used to be fatal here, because every
            # play() ran the four-command load and clobbered the track that was
            # still playing.  It is now the FIRST HALF OF GAPLESS: play()
            # recognises the call and appends rather than replaces.  See
            # _armNextTrack, which also declines to ask on tier 4.
            $controller->playerTrackStarted($self);

            $self->_armNextTrack;
        }

        # THE LATE ARM: every PLAYING push of a running track looks again, so
        # the next track is asked for once this one is within ARM_LEAD s of its
        # end (_armNextTrack decides; it returns at once if one is already up).
        # No PLAYING push while paused, so a pause never opens the next source.
        elsif ( $ack && $self->hqStarted && ( $self->hqWanted || '' ) eq 'play' ) {
            $self->_armNextTrack;
        }

        # What HQPlayer sends the DAC, onto LMS's playing song - see
        # _reportOutput. HERE, after _handedOver and the start above, so a
        # track that started on this very push already is LMS's playing song.
        $self->_reportOutput( $controller, $attrs, $meta );

        $controller->playerStatusHeartbeat($self);
    }
    elsif ( $state == HQP_PAUSED ) {

        # Paused at HQPlayer itself, or on the endpoint's own remote.
        if ( $self->hqStarted && ( $self->hqWanted || '' ) eq 'play' ) {

            main::INFOLOG && $log->is_info && $log->info(
                $self->name . ': paused outside LMS - following' . _ctlState($controller) );

            $self->hqWanted('pause');

            # TRAP: the controller's pause() is a TOGGLE - the Pause event in
            # the PAUSED row of the state table is _Resume/_JumpOrResume.  Only
            # send it when the controller is not already paused.
            $controller->pause unless $controller->isPaused;
        }

        $controller->playerStatusHeartbeat($self);
    }
    elsif ( $state == HQP_STOPPED ) {

        if ( $self->hqStarted && !$self->hqExpectStop ) {

            # LMS IS PAUSED: A STOP NOW IS HQPLAYER'S OWN, NOT THE END OF LMS'S
            # TRACK. Seen live 2026-09-28, twice, HQPlayer HUNG both times:
            # LMS paused, a library item played from HQPlayer's own UI -
            # HQPlayer reports STOPPED as it switches, with no uri to tell the
            # bridge it is not LMS's (hqForeign needs one) - and this branch
            # either followed it (controller->stop, whose stop() echoed a
            # <Stop/>) or reported the end of the track (LMS loading its next
            # one: Stop/PlaylistClear/PlaylistAdd/Play). Either way a command
            # landed mid-switch, `no reply to <Stop> after 30s`. A paused LMS is
            # not expecting its track to progress, so: follow nothing, send
            # nothing, detach as for HQPlayer's own playback (hqForeign) - LMS
            # stays paused and its next play reloads LMS's track.
            if ( ( $self->hqWanted || '' ) eq 'pause' ) {
                main::INFOLOG && $log->is_info && $log->info( $self->name
                    . ': HQPlayer stopped while LMS is paused - not following, LMS stays paused' );

                $self->_detach;

                return;
            }

            # START-UP NOISE, NOT THE END.  HQPlayer reports PLAYING as soon as
            # it accepts the stream and can then drop back to STOPPED for a
            # moment while the first bytes arrive - measured at 0.33s live on a
            # tier 4 track, where LMS has to spin up a transcode.  Read as the
            # end it skipped the track outright, 0.33s in.
            #
            # hqExpectStop already covers the window before the new track is
            # confirmed; this covers the window just after it.
            my $age = Time::HiRes::time() - ( $self->hqStartedAt || 0 );

            if ( $age < START_GRACE ) {
                main::DEBUGLOG && $log->is_debug && $log->debug( $self->name
                    . sprintf( ': ignoring a stop %.2fs into the track - too early to be the end', $age ) );
                return;
            }

            # THE TRACK WAS ABANDONED, NOT FINISHED - so nothing ended.
            #
            # A stop whose playlist cursor did NOT move means HQPlayer gave up
            # part way through the track (measured: a stop 12s in, and another
            # 35s in, both left `track_serial` alone; a pause and a resume do
            # not move it either). There is no end of stream to report and no
            # boundary to wait for, and reporting one makes LMS advance or stop
            # over a track that was simply interrupted.
            #
            # The bridge's OWN stops never reach here - `hqExpectStop` covers
            # those - so this is a stop nothing on our side asked for. Follow it
            # the way the PAUSED branch follows an outside pause, then let LMS
            # stop. The playlist is left intact.
            #
            # AND DO NOT ECHO IT. stop() never read hqWanted, so setting it
            # first did NOT stop the bounce, whatever this comment used to
            # claim: controller->stop -> stop() sent <Stop/> to an HQPlayer
            # that had already stopped - harmless alone, fatal if the listener
            # is already starting something else at HQPlayer (see the paused
            # case above). HQPlayer is detached (hqForeign) first, which is
            # what stop() checks; LMS's next play is a fresh load either way.
            #
            # AND IT IS TESTED FIRST, ahead of the held-track branch below.
            # A stop made at HQPlayer's own UI can land with a tier 4 track
            # already held, and that branch does not look at the cursor at all
            # - evaluated first, it answers the listener's stop by playing the
            # NEXT track. The order is safe the other way round because a track
            # that genuinely RAN OUT moves the cursor, so this branch cannot
            # fire at a real end of track and the held load still runs there
            # exactly as it did before.
            #
            # "Did not move" is measured from the HAND-OVER when there is one
            # ($fromSerial): at a boundary the step can land in the PLAYING
            # push just before this one, and against that push a track that
            # RAN OUT reads as abandoned - LMS stopped while HQPlayer played
            # the next track (captured 2026-12-06, see $fromSerial).
            if ( defined $serial && defined $fromSerial && !$cursorMoved ) {

                main::INFOLOG && $log->is_info && $log->info( $self->name
                    . ': stopped outside LMS part way through the track - following'
                        . _ctlState($controller) );

                $self->hqWanted('stop');
                $self->_detach;

                $controller->stop;

                return;
            }

            # A track LMS handed over early that could NOT ride HQPlayer's own
            # playlist - an unsized tier 4 one, or any tier 4 one while a tier 4
            # stream was still being read, see _handOver.  Load it now, the
            # ordinary way.
            # There is nothing to report to LMS: it has been streaming this
            # song since the hand-over, and the playerTrackStarted at the far
            # end of the load is what retires the one that just finished.
            #
            # This is the pre-gapless gap, and on tier 4 it is unavoidable -
            # but LMS resolved the track minutes ago, so the gap is now just
            # HQPlayer's own load.
            my $next = $self->hqNext;

            if ( $next && $next->{mode} eq 'load' ) {
                $self->hqNext( undef );

                main::INFOLOG && $log->is_info && $log->info(
                    $self->name . ': end of track - loading the tier 4 track LMS handed over early'
                        . _ctlState($controller) );

                $self->_startTrack( $next->{song}, $next->{seek} );

                return;
            }

            # A GAPLESS BOUNDARY LOOKS EXACTLY LIKE THE END OF THE PLAYLIST.
            #
            # Observed live 2026-08-28, 200ms after a correct hand-over into
            # the pre-queued track:
            #
            #   state="2" track="2/3" uri=".../437344.flac"   <- handed over
            #   state="0" track="0"   tracks_total="0"        <- 200ms later
            #   state="2" track="3/4" uri=".../437344.flac"   <- 2s later
            #
            # That middle push is byte-identical to the one a genuine end of
            # playlist produces - everything zeroed, no metadata child - so
            # there is nothing in it to tell the two apart.  Read as the end,
            # it reported EndOfStream/Stopped mid-album: LMS advanced an extra
            # track, stopped, and every later push arrived at a controller in
            # STOPPED/IDLE where TrackStarted is _Invalid.
            #
            # THE ONLY DISCRIMINATOR IS TIME, so the report is debounced - but
            # only while a hand-over is pending. This includes the short window
            # before PlaylistAdd acknowledges: HQPlayer fetches and probes the
            # item before replying, so treating that stop as final throws away
            # the very append which may be about to complete. Anything else
            # (nothing queued, or a held tier 4 track) is reported at once, as
            # before, because there is nothing for HQPlayer to move into and
            # the stop can only be real.
            #
            # A genuine stop is still reported, just END_GRACE later - which
            # matters for a stop made at HQPlayer's own UI while a hand-over
            # happens to be queued.
            if ( $next && $next->{mode} eq 'queue' ) {

                main::DEBUGLOG && $log->is_debug && $log->debug( $self->name
                    . ': stopped with a hand-over pending - waiting '
                    . END_GRACE . 's to see if this is a track boundary' );

                Slim::Utils::Timers::killTimers( $self, \&_endOfStream );
                Slim::Utils::Timers::setTimer(
                    $self, Time::HiRes::time() + END_GRACE, \&_endOfStream );

                return;
            }

            $self->_endOfStream;
        }
    }

    return;
}

# WHAT HQPLAYER SENDS THE DAC, IN LMS'S NOW PLAYING (1.0.41, Simon 2026-11-20).
#
# LMS 9.2's status query says whether a stream is transcoded (is_transcoded)
# and gives the stream's own samplerate and samplesize beside the track's;
# Material shows the two as Source and Transcoded. LMS fills them from the
# playing song, and for this player it only knows what IT streams to
# HQPlayer, never what HQPlayer makes of it. So the song is given HQPlayer's
# output from the <Status/> root: active_rate, and active_bits (1 for DSD,
# e.g. "11289600 Hz / 1 bit SDM (DSD)" on the rig). No command is sent.
#
# NOT LMS's handleSampleAndBitrate hook (SqueezeDSP's route). LMS asks that
# once, as it opens a TRANSCODE, before HQPlayer has played anything, and never
# on tiers 1 and 5, which transcode nothing. HQPlayer's rate exists only once
# it plays, so it is written here, on every tier, the same way.
#
# ONLY LMS's CURRENT track: HQPlayer has confirmed it (hqStarted) and this
# push names it (its uri is hqURL, both compared without the query, which
# HQPlayer strips). Stale pushes, HQPlayer's own playback and the link-back
# reconcile return before the PLAYING branch that calls this.
#
# The song's stream FORMAT and BITRATE stay LMS's own: Stream.pm reads the
# format to serve tier 4, and LMS sizes its buffer and radio-title delay from
# the bitrate. LMS 9.2 on only: earlier servers show none of these fields.
#
# A CHANGE IS ANNOUNCED. Material reads the status by subscription, which LMS
# re-runs on a notification for the player (0.3s later, merged with any other
# in that window) or every 30s. At a track start LMS's own newsong is in the
# same window, so this adds no refresh; a change made in HQPlayer mid-track
# shows in 0.3s rather than 30s.
sub _reportOutput {
    my ( $self, $controller, $attrs, $meta ) = @_;

    return unless _lmsShowsStream();
    return unless $self->hqStarted;

    my $uri = $meta ? $meta->{uri} : undef;
    return unless defined $uri && $uri ne '';
    return unless _stripQuery($uri) eq _stripQuery( $self->hqURL );

    my $rate = Plugins::HQPlayerBridge::Control::pick( $attrs, 'active_rate' );
    my $bits = Plugins::HQPlayerBridge::Control::pick( $attrs, 'active_bits' );
    return unless defined $rate && $rate =~ /^[0-9]+$/ && $rate > 0;
    return unless defined $bits && $bits =~ /^[0-9]+$/ && $bits > 0;
    $rate += 0;
    $bits += 0;

    my $song = eval { $controller->playingSong } or return;

    my $changed = eval {
        my $was = join ',', map { defined $_ ? $_ : '' }
            $song->transcoded, $song->samplerate, $song->samplesize;

        $song->_transcoded(1);
        $song->samplerate($rate);
        $song->samplesize($bits);

        $was ne "1,$rate,$bits";
    };

    Slim::Control::Request::notifyFromArray( $self, [ 'hqplayerbridge', 'output' ] )
        if $changed;

    return;
}

# LMS 9.2 or later: the first status query with is_transcoded and the stream's
# own fields (Queries.pm, public/9.2). Read each time: a regex a second.
sub _lmsShowsStream {
    my ( $maj, $min ) = ( defined $::VERSION ? $::VERSION : '' ) =~ /^([0-9]+)\.([0-9]+)/;
    return 0 unless defined $min;
    return ( $maj > 9 || ( $maj == 9 && $min >= 2 ) ) ? 1 : 0;
}


# Cancel a pending end-of-stream: HQPlayer is playing again, so the stop that
# armed it was a track boundary after all.
sub _cancelEndOfStream {
    Slim::Utils::Timers::killTimers( $_[0], \&_endOfStream );
    return;
}

sub _endOfStream {
    my $self = shift;

    Slim::Utils::Timers::killTimers( $self, \&_endOfStream );

    my $controller = $self->controller or return;

    return unless $self->hqStarted;

    # LMS PAUSED DURING THE WAIT: SEND HQPLAYER NOTHING, LOOK AGAIN LATER.
    # pause() sends <Pause/> and sets hqWanted, but nothing cancels this timer,
    # and every branch below either LOADS a track (Stop/PlaylistClear/
    # PlaylistAdd/Play - HQPlayer playing under a paused LMS, the outcome the
    # ledger's `A PAUSE ON A BOUNDARY BLIP IS DECLINED` calls the path 1.0.37
    # closed) or reports the end to a paused controller. The window is the
    # whole wait, 10 s since END_GRACE went up. Re-armed rather than dropped,
    # so a play in LMS BEFORE the watchdog speaks still ends the wait:
    # HQPlayer starting B (its PLAYING push cancels this) or, failing that,
    # this expiry. A pause held longer does NOT: the re-armed timer runs from
    # this expiry, but the watchdog counts from the last push, so its reply
    # (state 0, LMS paused) can come first, take the stopped-while-paused
    # branch in _onStatus and detach - the next play then reloads LMS's track
    # from its start (`A PAUSE ON A BOUNDARY BLIP IS DECLINED`); this timer then
    # finds hqStarted clear and returns. A stop or a skip in LMS cancels it
    # through _newGeneration, as before.
    if ( ( $self->hqWanted || '' ) eq 'pause' ) {
        Slim::Utils::Timers::setTimer( $self, Time::HiRes::time() + END_GRACE, \&_endOfStream );
        return;
    }

    # THE HAND-OVER MAY HAVE BEEN DEMOTED WHILE THIS TIMER RAN.
    #
    # The grace period is armed for a hand-over that has NOT acknowledged yet
    # (see _onStatus), and PlaylistAdd is the one ordinary command that makes
    # HQPlayer fetch and probe the media before it replies - so a refusal lands
    # INSIDE the window that the refusal's own lateness opened.  _appendTrack
    # answers a refusal by demoting the item to a held load, on the stated
    # promise that "the ordinary load runs at end of track".  This IS the end
    # of that track.
    #
    # Without this branch the promise was broken in the one case that needed
    # it: the timer cleared hqNext and reported the end of the playlist, so a
    # single refused append stopped an album mid-way.  Reproduced in
    # t_player.pl against a <PlaylistAdd result="Error"/> arriving inside the
    # grace window.
    #
    # THERE IS NO SECOND CHANCE ELSEWHERE.  The held-track branch in _onStatus
    # only runs on a fresh state 0, and a stopped instance says nothing at all
    # until the watchdog speaks STATUS_WATCHDOG seconds later - no earlier than
    # this END_GRACE timer's FIRST expiry (END_GRACE <= STATUS_WATCHDOG). A
    # timer re-armed by the paused case above has no such ordering.
    #
    # Nothing is reported to LMS here, for the same reason the _onStatus branch
    # reports nothing: LMS has been streaming this song since the hand-over,
    # and the playerTrackStarted at the far end of the load is what retires the
    # one that just finished.  A load that cannot run is not silent either -
    # _queueTrack answers a missing control link with _loadFailed (a stop - no
    # skip can help a missing link), and a second
    # refusal is reported properly there, which is the whole point of demoting
    # to a load rather than failing at append time.
    # A PENDING HAND-OVER IS PROOF THE PLAYLIST HAS NOT ENDED.
    #
    # `hqNext` exists only because LMS resolved a NEXT TRACK and handed it over,
    # so on this path "end of playlist" is not merely unlikely, it is the one
    # answer that cannot be true. The genuine end never arrives here: at the
    # last track LMS arms no hand-over, `hqNext` stays undef, and the stop is
    # reported immediately with no timer at all (confirmed live twice).
    #
    # This branch used to fire only for a REFUSED pre-queue (mode 'load'). An
    # ACCEPTED one that HQPlayer simply never entered (mode 'queue') fell
    # through and reported the end of the playlist instead. Observed live
    # 2026-09-10 at 20:47:59, on track 5 of an 11-track playlist with track 6
    # already queued: LMS was told the playlist had finished.
    #
    # Either way the held track has NEVER PLAYED, so loading it restarts
    # nothing the listener has already heard. That distinction is the whole
    # licence for this branch.
    my $held = $self->hqNext;

    # ...UNLESS HQPLAYER ENTERED IT AND WE FAILED TO NOTICE.
    #
    # "Never played" is _handedOver's answer, and _handedOver can be wrong in
    # the missing direction: it needs the PlaylistAdd ack before it looks at
    # anything, it treats a uri that does not match as a VETO, and on tier 5
    # every reported uri strips to the same string so the index is all it has.
    # A real advance that fails one of those leaves hqNext set on a track
    # HQPlayer has since played to the end, and loading it here plays it TWICE.
    #
    # The playlist CURSOR settles it, and this is NOT the claim the ledger
    # disproved (row 38): the cursor is not being asked whether a stop is a
    # boundary or the end of the list.  It is being asked how many times it has
    # moved since the append, which is exactly what the measurement says it
    # counts - the step past the final item included.
    #
    #   queued, never entered      append -> end of list           1 advance
    #   queued, entered, played    append -> into it -> end        2 advances
    #
    # So two or more means the listener has already heard it: say the stream
    # ended and let LMS move on.  Either side undef - an engine that does not
    # report the field - loads as before, because the failure observed live is
    # an album stopping mid-way and that is the direction to fail in.
    my $played = 0;

    if ( $held && $held->{mode} eq 'queue' ) {
        my $at  = $held->{serial};
        my $now = $self->hqTrackSerial;

        $played = 1 if defined $at && defined $now && $now - $at >= 2;

        main::INFOLOG && $log->is_info && $log->info( $self->name
            . ': the hand-over was entered after all (cursor '
            . $at . ' -> ' . $now . ') - not reloading it' ) if $played;
    }

    if ( $held && !$played && ( $held->{mode} eq 'load' || $held->{mode} eq 'queue' ) ) {
        $self->hqNext( undef );

        main::INFOLOG && $log->is_info && $log->info( $self->name
            . ': end of track, and HQPlayer did not enter the hand-over - loading it'
                . _ctlState($controller) );

        # No seek: a hand-over is never seeked (see _canHandOver), so the held
        # item carries none and the track starts where it should.
        $self->_startTrack( $held->{song}, $held->{seek} );

        return;
    }

    # HQPlayer ran off the end of its playlist under its own steam, so this is
    # end-of-stream: report it and let LMS advance.  Verified live: state goes
    # 2 -> 0 when the last track finishes.
    $self->hqStarted( 0 );

    # Whatever was queued belongs to the run that has just ended.  Leaving it
    # set let a hand-over fire AFTER the end of the playlist, against a
    # controller already in STOPPED/IDLE where TrackStarted is _Invalid -
    # observed live at the tail of a skip test.
    $self->hqNext( undef );
    $self->hqArmNext( 0 );

    # Nothing LMS asked for is playing any more, so read it as stopped, as
    # stop() does. LMS's _Stopped never calls stop() at a natural end, and
    # leaving 'play' here let HQPlayer's own playback after an album slip past
    # the hqForeign gate in _onStatus and latch as LMS's track (playerTrackStarted
    # and the rest landing on a STOPPED controller). Set BEFORE the calls below:
    # ReadyToStream can load LMS's next track through play() -> _startTrack,
    # which sets 'play' again, and must not be overwritten.
    $self->hqWanted('stop');
    $self->hqPlayAck( 0 );

    main::INFOLOG && $log->is_info && $log->info(
        $self->name . ': end of playlist' . _ctlState($controller) );

    # Now, and only now, is it safe to say we can take another stream.
    $controller->playerEndOfStream($self);
    $controller->playerReadyToStream($self);
    $controller->playerStopped($self);

    return;
}

sub songElapsedSeconds {
    my $self = shift;

    return $self->SUPER::songElapsedSeconds(@_) if @_;

    my $p = $self->hqPosition;

    return $self->SUPER::songElapsedSeconds() unless defined $p;

    # TRAP: this must be elapsed WITHIN THE STREAM, not absolute position in
    # the track.  playingSongElapsed computes startOffset + songElapsedSeconds,
    # so if we hand back an absolute position after a seek the offset is
    # counted twice and LMS runs at double the real time.  Tier 1 seeks inside
    # HQPlayer, so subtract what we asked it to skip; tiers 3 and 4 never set
    # it - one cannot seek and the other has the offset applied by LMS.  Tier 5
    # also seeks inside HQPlayer but sets 0: on a direct stream LMS's
    # startOffset stays 0, so the absolute position IS the elapsed time.
    my $t = $p - ( $self->hqSeekOffset || 0 );

    return $t > 0 ? $t : 0;
}

# ---------------------------------------------------------------------------
# One-off queries used by the status page
# ---------------------------------------------------------------------------
# Stop HQPlayer walking off the end of its own playlist, because doing so
# KILLS THE DAEMON.
#
# VERIFIED 2026-08-28 from hqplayerd's own log: at the end of a track HQPlayer
# advances by itself (`Next (0)`), and this bridge keeps its playlist at
# exactly one entry, so that advance runs past the end.  With the album-gain
# option on - `playlist_album_gain="1"`, and it is HQPlayer's ONLY replaygain
# mode, so a user who wants replaygain has it on - the overrun throws
# `clPlaylist::GetAlbumGain(): trackn > last`, which is UNHANDLED in
# `clPlayerDaemon::Main()` and takes the process down:
#
#   End of track at 185.472/188/2.528
#   Next  (0)
#   ! NextNL(): clPlaylist::GetAlbumGain(): trackn > last
#   ! Main(): Stop(): clPlaylist::GetAlbumGain(): trackn > last
#   - Server stopping...
#
# It fires on a COMPLETE track, not just a truncated one, so it is not a
# streaming artifact - and from LMS's side it reads as the bridge racing
# through the playlist, because `state` 0 means both "the engine died" and
# "end of track".
#
# THAT GUARD WAS `<SetRepeat value="1"/>`, AND IT WAS WRONG.  Its own note
# above asked the right question - whether HQPlayer with repeat on still
# reports state 0 at the end of a track, or loops and stays at 2 - and shipped
# without answering it.  It loops.  So the playlist never ended, `state` never
# reached 0, `_onStatus` never reported end-of-track, and LMS never sent the
# next track: a full LMS queue played its FIRST TRACK on repeat forever.
#
# Repeat is asserted OFF instead.  LMS owns the playlist, and the END of that
# playlist has to be observable as state 0 or the bridge can never stop.
# Asserting it also stops a user's own HQPlayer repeat setting from silently
# breaking the advance.
#
# NOTE since gapless: HQPlayer's playlist now holds up to TWO items, so a
# track boundary is no longer an end of playlist and no longer reaches
# GetAlbumGain at all - the advance the note below describes only happens once
# per run rather than once per track.  Repeat is still asserted off, for the
# same reason and with more force: with it on the playlist would never end and
# _onStatus would never see the state 0 that stops the player.
#
# AND THE OVERRUN NO LONGER HAPPENS.  Verified live 2026-08-28 against engine
# 6.0.4, repeat off, a complete 13.5s track played to its natural end:
#
#   t=6s   state="2" position="11.6"
#   t=8s   state="0" position="0"     <- clean end, daemon ALIVE
#   t=10s  state="2" position="0"     <- LMS sent the next track by itself
#
# The daemon survived, and LMS advanced from its own queue. The crash needed
# the two-channel load: with Stop on the control socket racing a UPnP
# SetAVTransportURI, the engine's playlist was emptied underneath a renderer
# that still believed it was playing, and THAT is what walked `trackn` past
# `last`.  On one ordered socket the playlist and the engine never disagree.
#
# If `GetAlbumGain(): trackn > last` is ever seen again, the fallback is the
# user-side switch, not repeat: `playlist_album_gain="0"` in
# `~/.hqplayer/hqplayerd.xml`.  Do NOT bring repeat back - it trades a crash
# for a player that cannot advance.
sub assertRepeatOff {
    my $self = shift;

    $self->_send('<SetRepeat value="0"/>');

    return 1;
}

sub refreshInfo {
    my $self = shift;

    # The volume range: <VolumeRange/>, on this same socket (GetInfo carries
    # none).  See refreshVolumeRange.
    $self->refreshVolumeRange;

    $self->assertRepeatOff;

    # GetTransport answers with a bare numeric id (e.g. value="240") and no
    # device name.  Verified 2026-08-26: the XML control API does not expose
    # the selected NAA's name at all - it appears only in hqplayerd's own log
    # ("NAA output endpoint 'name' : 'device'"), which is not reachable from
    # another host.  So report the id and be honest about it.
    $self->_send( '<GetTransport/>', sub {
        my $attrs = shift or return;

        $self->hqTransport( Plugins::HQPlayerBridge::Control::pick( $attrs, 'value' ) );
    } );

    return;
}

1;
