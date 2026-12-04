package Plugins::HQPlayerBridge::Stream;

# TIER 4 - the bridge player's own audio endpoint.
#
# WHY THIS EXISTS
#
# LMS normally serves a player's audio on `/stream.mp3?player=<mac>`. This
# endpoint gives each track a unique URL and resolves the player explicitly
# before handing the socket to LMS's streaming machinery. HQPlayer DOES fetch
# query strings; the older explanation that it did not was disproved on the
# wire by tier 5's signed service URLs. It does not follow redirects, so the URL
# handed over still has to be final and directly fetchable.
#
# WHAT IT DOES
#
#   http://<server>/hqp/<token>/<seq>.<ext>
#
# `token` is the player id with `:` replaced by `-` (no state to keep, and it
# survives a server restart).  `seq` makes every track's url unique, which is
# what stops HQPlayer treating a repeat of the same url as the item it is
# already holding.  `ext` is cosmetic - HQPlayer picks its decoder by HTTP
# Content-Type, never by filename - but a truthful one keeps the logs readable.
#
# There is no proxying and no second HTTP request.  The handler hands the
# socket to LMS's own player-streaming machinery, which is exactly what
# /stream.mp3 does: set %peerclient, write the headers, and let
# addStreamingResponse take it from there.  From that point the bytes come off
# `$client->nextChunk` like any other player's.
#
# A SIZED FLAC STREAM (2026-12-03): FREEWHEEL, THE RESTATE, THE IDLE GUARD, GAPLESS
#
# HQPlayer turns freewheel ON only for a stream with a length (MEASURED: an
# exact Content-Length alone does it; tier 4 without one logged `freewheel
# mode disabled`). So a FLAC stream with a duration is answered by OUR writer
# (_serve / _write) instead of LMS's sendStreamingResponse, and states a size:
# FLAC's most for its samples (StreamDirect's `_boundFor` without `sizecap` -
# that needs 30 s of stream held before it can say anything; Simon 2026-12-03:
# NO BUFFER LAYER, ledger `NO BUFFER LAYER IN THE BRIDGE FOR TIER 4`). Bytes go
# straight from $client->nextChunk to HQPlayer's socket; the only bytes ever
# kept are ones read from LMS and not yet written (the opening while the size
# is worked out, a write cut short by a close).
#
#   THE RESTATE (StreamDirect's, MEASURED on HQPlayer 2026-12-02/03): a
#   connection closed short of the size it was told is re-asked from the exact
#   byte it reached, and the 206's total is adopted, up or down. A 416 is NOT:
#   LIVE 2026-12-03 (1.0.49, TIDAL) `RequestOffset(): 416 for range request`,
#   then HQPlayer kept the OLD size, waited at the true end for bytes that never
#   came, `Read(): timeout`, DECODER_ABORTED, and stopped instead of moving to
#   the next item. So the connection must never REACH the true end while the
#   size told is wrong: until the source's end is known the last TAIL_HOLD
#   bytes read are not sent; at the end, told too big, it is closed short and
#   the re-ask gets a 206 with the true total and those bytes. Past the size
#   told (a duration that was short) the connection is cut there and the
#   re-ask told a bigger one.
#
#   THE IDLE GUARD (MEASURED 2026-12-03, ledger `A STALLING STREAM KILLS THE
#   TRACK ON HQPLAYER`): after ~10-11 s with no bytes HQPlayer ABANDONS a
#   connection - it stops reading it and never notices it close - and the
#   track ends when what it holds runs out, even if the source has recovered.
#   A connection that has carried nothing for GUARD_IDLE s is closed short, so
#   HQPlayer re-asks and its clock starts again.
#
#   GAPLESS (as tiers 1, 3 and 5): a client has ONE stream, so LMS may move on
#   to the next song only once HQPlayer has read this one to its end. In
#   freewheel that is long before it plays out, so the moment the source ends
#   (_sourceEnded) the player arms the next track exactly as tier 5 does
#   (Player::_armNextTrack), and it is appended to HQPlayer's playlist. Its
#   own url is answered by this writer when HQPlayer asks for it.
#
# Anything else - not FLAC, or no duration (radio) - goes out as it always has,
# unsized, through LMS's own writer.

use strict;
use warnings;

use POSIX qw(EAGAIN EWOULDBLOCK);
use Time::HiRes ();

use Slim::Networking::Select;
use Slim::Utils::Log;
use Slim::Utils::Timers;
use Slim::Music::Info;
use Slim::Player::Client;
use Slim::Web::Pages;
use Slim::Web::HTTP;

my $log = logger('plugin.hqplayerbridge');

use constant PATH_PREFIX => '/hqp/';

# TIER 3 - a local file HQPlayer cannot decode, transcoded by LMS.  A separate
# path because it is served a completely different way: see the tier 3 section
# at the bottom of this file.
use constant DOWNLOAD_PREFIX => '/hqp3/';

# HTTP wants CRLF regardless of what the platform thinks a newline is.
use constant CRLF => "\015\012";

# Last resort only.  The real type comes from the song LMS is streaming.
use constant FALLBACK_TYPE => 'audio/x-flac';

# One counter per player, so every track gets a url of its own.
my %SEQ;

# The sized writer (see the header).
use constant WRITE_CHUNK => 64 * 1024;   # one read from LMS, one write to HQPlayer
use constant WRITE_TURNS => 8;           # writes per call, so a fast reader cannot hold LMS
use constant GUARD_IDLE  => 6;           # s with nothing to send before a connection is closed short
use constant WAKE        => 0.25;        # s between looks at a connection waiting on LMS
use constant PAD_MARGIN  => 65536;       # metadata allowance where its length is not known
use constant PAD_SLACK   => 1;           # s over LMS's duration a stream may run (StreamDirect's)
use constant HEAD_MAX    => 4 * 1048576; # most read before a size is decided (a huge picture block)
use constant OVER_STEP   => 0.5;         # a size told again past the old one: +50%
use constant DECIDE_MAX  => 30;          # s a request may wait for the stream's first bytes
use constant TAIL_HOLD   => 8192;        # bytes kept back until the source's end is known (see _fill)
use constant KEEP_STATES => 4;           # sized streams' states kept per player (see _newState)

# Per player: the seq of the newest url minted (urlFor), and the state of the
# sized streams - the newest KEEP_STATES, so a re-ask of an earlier one (the
# track still playing) is answered.
my %LATEST;
my %LIVE;

sub init {
    Slim::Web::Pages->addRawFunction( qr{^/hqp/},  \&_handler );
    Slim::Web::Pages->addRawFunction( qr{^/hqp3/}, \&_downloadHandler );

    main::INFOLOG && $log->is_info && $log->info(
        'stream endpoints registered at ' . PATH_PREFIX . ' (tier 4) and '
            . DOWNLOAD_PREFIX . ' (tier 3)' );

    return;
}

# ---------------------------------------------------------------------------
# Minting the url
# ---------------------------------------------------------------------------

# The player id with the colons taken out.  A colon is legal in a path segment
# and HQPlayer does accept one, but it reads as a port separator to enough
# other things that it is not worth the argument.
sub tokenFor {
    my ( $class, $id ) = @_;

    return '' unless defined $id;

    $id =~ s/:/-/g;

    return $id;
}

sub urlFor {
    my ( $class, $client, $base, $song ) = @_;

    my $token = $class->tokenFor( $client->id );
    my $seq   = ++$SEQ{ $client->id };

    $LATEST{ $client->id } = $seq;

    return $base . PATH_PREFIX . $token . '/' . $seq . '.' . _extFor($song);
}

# Cosmetic - see the header.  `flac` is the right default: formats() puts flc
# first and initBitrateLimit clears the cap that used to silently make every
# stream an MP3.
sub _extFor {
    my $song = shift;

    my %EXT = ( flc => 'flac', mp3 => 'mp3', aif => 'aiff', pcm => 'wav', wav => 'wav', ogg => 'ogg' );

    my $fmt = eval { $song && $song->streamformat } || '';

    return $EXT{$fmt} || 'flac';
}

# ---------------------------------------------------------------------------
# Serving it
# ---------------------------------------------------------------------------

# A raw function is called as ($httpClient, $response) from the very top of
# Slim::Web::HTTP::processHTTP, BEFORE processURL - so nothing has guessed at a
# client for us and nothing will run after we return.  Whatever this does with
# the socket is the whole of the response.
sub _handler {
    my ( $httpClient, $response ) = @_;

    return unless $httpClient && $httpClient->connected;

    my $request = $response->request;
    my $path    = eval { $request->uri->path } || '';
    my $method  = $request->method || 'GET';

    my ($token) = $path =~ m{^/hqp/([^/]+)/};

    my $client = $token ? _clientFor($token) : undef;

    if ( !$client ) {
        $log->warn("no player for stream request $path");
        return _fail( $httpClient, $response, 404, 'no such player' );
    }

    my $type = _contentType($client);

    main::INFOLOG && $log->is_info && $log->info(
        $client->id . ": $method $path -> $type" );

    # A FLAC stream with a length to state: our writer (see the header). A url
    # already being served that way stays with it, whatever LMS streams now.
    my ($seq) = $path =~ m{^/hqp/[^/]+/(\d+)\.};
    if ( defined $seq && ( $LIVE{ $client->id }{$seq} || _sizable($client, $seq) ) ) {
        return _serve( $client, $httpClient, $response, $method, $seq, $type );
    }

    # WHILE OUR WRITER HAS THIS PLAYER, AN EARLIER URL IS NEVER GIVEN ITS
    # STREAM. Handing it to LMS's writer below would flush the chunk queue and
    # make it a SECOND consumer of the one stream our writer is reading. Only
    # the newest url minted is the stream LMS is feeding.
    if ( defined $seq && $LIVE{ $client->id } && %{ $LIVE{ $client->id } }
        && defined $LATEST{ $client->id } && $seq != $LATEST{ $client->id } ) {
        main::INFOLOG && $log->is_info && $log->info( $client->id . ": $method $path - not the stream LMS is feeding now" );
        return _fail( $httpClient, $response, 404, 'not the current stream' );
    }

    $response->code(200);
    $response->content_type($type);

    # There is no length to seek within and no way to satisfy a Range, so say
    # so rather than letting HQPlayer discover it by asking.
    $response->header( 'Accept-Ranges' => 'none' );
    $response->header( 'Cache-Control' => 'no-cache, no-store' );
    $response->header( Connection      => 'close' );

    # HQPlayer HEADs before it GETs.  Answer the HEAD as an ordinary response -
    # addHTTPResponse drops the body for us - and DO NOT hand over the socket:
    # attaching the player's stream to a HEAD would pour the track into a
    # connection that is about to be closed and leave the real GET with
    # nothing.
    if ( $method eq 'HEAD' ) {
        my $empty = '';
        Slim::Web::HTTP::addHTTPResponse( $httpClient, $response, \$empty );
        return;
    }

    if ( $method ne 'GET' ) {
        return _fail( $httpClient, $response, 405, 'method not allowed' );
    }

    # ONE CONNECTION AT A TIME, AND NOBODY ELSE WILL ENFORCE IT.
    #
    # LMS drops a player's previous streaming socket in two places, and both
    # are gated on Slim::Player::Squeezebox - which this player deliberately is
    # not (see Player::closeStream).  So on a re-load - a seek, a skip, the
    # load at the end of a held track - the OLD connection is still in LMS's
    # write-select list pulling $client->nextChunk when the new one arrives.
    # Two consumers drawing on one chunk queue each get half the bytes, and
    # what reaches HQPlayer is not a FLAC stream: LIVE 2026-08-28 a seek played
    # on for a moment and then stopped dead with an empty HQPlayer playlist and
    # LMS still reporting `play` at a frozen position.
    #
    # The arrival of a new connection is the clearest signal there is that the
    # old one is finished with, and a stream sent this way (unsized) is never
    # pre-queued (canSize), so there is never a second one we still want.
    if ( my $old = $client->streamingsocket ) {
        if ( $old != $httpClient ) {
            main::INFOLOG && $log->is_info && $log->info(
                $client->id . ': closing the previous stream connection' );

            Slim::Web::HTTP::closeStreamingSocket($old);
        }
    }

    # AND FLUSH THE CHUNK QUEUE, OR THE NEW CONNECTION INHERITS THE OLD ONE'S
    # END-OF-STREAM MARKER.
    #
    # Slim::Player::Source::_readNextChunk signals end of stream by pushing a
    # reference to an EMPTY STRING onto $client->chunks.  Slim::Web::HTTP's
    # sendStreamingResponse reads that as "the stream is over", calls
    # forgetClient and drops the connection - having sent ZERO bytes, and
    # without logging an error, because from LMS's point of view nothing failed.
    #
    # On a seek, LMS closes the old source and opens a new one, and the old
    # source's EOF lands on the queue AFTER _stopClient has flushed it.  The
    # marker is then still sitting there when HQPlayer's new connection makes
    # its first read, so the track it has just been told to play ends before it
    # starts.  LIVE 2026-08-28, hqplayerd's own log said it exactly:
    #
    #   Playlist add URI: .../10.flac
    #   Play (-1/0)
    #   Stream buffer 262144/0      <- 256K buffer, filled ZERO
    #   Playback engine running
    #   Stop request (tail)         <- immediate end of stream
    #
    # LMS's source was healthy throughout - reading the player stream directly
    # at that moment returned 49MB in four seconds.  Nothing was wrong with the
    # audio; the new connection was simply handed the previous one's full stop.
    #
    # Flushing here is safe: nothing has read a chunk for the new song yet, so
    # anything on the queue belongs to the stream this connection replaces.
    @{ $client->chunks } = ();

    # This is the whole handover, and it is what /stream.mp3 does internally.
    # %peerclient is how addStreamingResponse finds the player to attach the
    # socket to; without it the connection is adopted as an orphan and closed
    # on the first pass through sendStreamingResponse.
    $Slim::Web::HTTP::peerclient{$httpClient} = $client->id;

    # An audio stream is not a keep-alive candidate: it ends when the track
    # does.  Leaving the timer armed would close the socket mid-track.
    delete $Slim::Web::HTTP::keepAlives{$httpClient};
    Slim::Utils::Timers::killTimers( $httpClient, \&Slim::Web::HTTP::closeHTTPSocket );

    # A SEEKED FLAC STREAM ARRIVES WITH NO CONTAINER HEADER.  Put one back.
    my $prelude = _flacPrelude($client);

    my $headers = Slim::Web::HTTP::_stringifyHeaders($response) . CRLF . $prelude;

    # Shoutcast metadata is off (no icy-metaint header went out), but
    # sendStreamingResponse still counts bytes against this, and it counts the
    # headers too - hence the negative start. Same as the /stream.mp3 path.
    $Slim::Web::HTTP::metaDataBytes{$httpClient} = -length($headers);

    Slim::Web::HTTP::addStreamingResponse( $httpClient, $headers );

    return;
}

# A SEEKED FLAC STREAM HAS NO `fLaC` HEADER, AND HQPLAYER CANNOT PLAY WHAT IT
# CANNOT IDENTIFY.
#
# On a seek LMS re-opens the source at a byte offset, so the stream starts in
# the middle of the FLAC container: no `fLaC` marker, no STREAMINFO.  A real
# Squeezebox does not care - it is told the format out of band, in the strm
# command, and its decoder syncs to the next frame header.  HQPlayer has no
# such channel: it sniffs the stream, and headerless FLAC is unidentifiable.
#
# VERIFIED LIVE 2026-08-28.  With nothing else reading the stream, a seeked
# Qobuz track began `b1 37 88 a8` with no `fLaC` anywhere in the first 64K.
# hqplayerd's own log shows the consequence, next to a healthy start:
#
#   good start:  Stream buffer 2880000/393216   <- format known, prefill sized
#   after seek:  Stream buffer  262144/0        <- default buffer, nothing
#                Stop request (tail)
#
# LMS DOES have a mechanism for this - Song::initialAudioBlock - but
# Protocols::HTTP::request only builds it when the track has a `processor` for
# the wanted format.  A straight FLAC passthrough has none, so LMS sets
# initialAudioBlock('') and sends the frames bare.  Nothing upstream is going
# to hand us a header, so synthesise one.
#
# The values that matter are the sample rate, channel count and bit depth,
# which LMS knows from the track.  Total samples 0 means "streaming, length not
# known" and a zero MD5 means "do not verify", both legal and both accepted.
#
# THE BLOCK SIZE IS NOT OPTIONAL, AND MIN MUST EQUAL MAX.  It reads like a hint
# - every frame carries its own block size - but a decoder sizes its buffers
# from the maximum, and the "unknown" encoding of 16/65535 is REFUSED.  Proven
# offline against a real FLAC, decoding 3MB of audio taken from the MIDDLE of
# the file, which is exactly what a seek delivers:
#
#   no header at all         -> refused        (this is the bug)
#   min 16    max 65535      -> refused
#   min 4096  max 16384      -> refused        (min != max is not accepted)
#   min 4096  max 4096       -> DECODES        4.8MB of PCM out
#
# So declare a fixed 4096, which is the reference encoder's default and what
# the sample files here actually use.  A stream that genuinely used another
# size still decodes: the per-frame headers carry the real value and libFLAC
# grows its buffer if it has to.
#
# A partial first frame is fine - the decoder resyncs on the next frame header.
use constant FLAC_BLOCK_SIZE => 4096;
sub _flacPrelude {
    my $client = shift;

    my $song = eval { $client->controller->songStreamController->song } or return '';

    return '' unless ( eval { $song->streamformat } || '' ) eq 'flc';

    # ONLY WHEN THE HEADER IS ACTUALLY MISSING - AND A SEEK DOES NOT MEAN IT IS.
    #
    # This used to fire on `timeOffset || sourceStreamOffset`, which is any seek
    # at all, and that was WRONG for half of them. The two are not alternatives:
    #
    #   sourceStreamOffset  a BYTE position. Slim::Player::Protocols::HTTP puts
    #                       it in the Range header (`requestString`: `my $first
    #                       = ... int($seekdata->{sourceStreamOffset})`), so the
    #                       source re-opens PART WAY INTO the container and the
    #                       `fLaC` marker and STREAMINFO are genuinely gone.
    #                       THIS is the case the header below exists for, and
    #                       the one verified live against a seeked passthrough.
    #
    #   timeOffset          SECONDS. Handed to a transcoder as its start time,
    #                       or to a protocol handler that fetches from there.
    #                       Either way the audio is ENCODED FRESH and arrives as
    #                       a complete container with its own header.
    #
    # A passthrough seek sets BOTH; a transcoded or handler-driven one sets only
    # `timeOffset`. Testing for either therefore prepended a SECOND header onto
    # a stream that already had one - which the note above says exactly what to
    # expect from: it is read as corrupt audio.
    #
    # FOUND LIVE 2026-09-06 on BBC Sounds, which is choppy on this bridge and
    # clean on a squeezelite player (slimproto never carries this header). Its
    # ProtocolHandler answers `getSeekData` with `{ timeOffset => $newtime }`
    # and NOTHING ELSE, so it can never set the byte offset - and LMS opens a
    # live station at the live edge, so `timeOffset` is set on an ordinary play.
    # The log line below fired on every one:
    #
    #   Stream::_flacPrelude: seeked stream - prepending a FLAC header
    #                         (48000Hz 16bit 2ch)
    #
    # The rate was right; the header simply should not have been there at all.
    my $seek = eval { $song->seekdata };
    return '' unless $seek && $seek->{sourceStreamOffset};

    # AND ONLY WHEN THE SOURCE IS FLAC ITSELF (review 2026-12-04). LMS seeks a
    # remote stream by byte whatever it is (Song::canDoSeek: canSeek 1 for any
    # remote, non-volatile handler), so a byte offset into an AAC podcast going
    # out as FLAC sets sourceStreamOffset too. But that source runs through a
    # transcoder (LMS's `faad | flac`, `sox ... -t flac`), and the FLAC encoder
    # writes a whole header of its own from the seek point on. wantFormat is
    # the format LMS opened the source as (Song::open); not set = not known,
    # and then as before.
    my $in = eval { $song->wantFormat };
    return '' if defined $in && $in ne '' && $in ne 'flc';

    my $track = eval { $song->currentTrack };

    my $rate = ( eval { $track->samplerate } ) || 44100;
    my $ch   = ( eval { $track->channels }   ) || 2;
    my $bits = ( eval { $track->samplesize } ) || 16;

    # STREAMINFO packs four fields across 8 bytes with no byte alignment:
    # 20 bits rate, 3 bits channels-1, 5 bits depth-1, then 36 bits of total
    # samples.  Split over two 32-bit words to stay off 64-bit integers.
    my $hi = ( $rate << 12 ) | ( ( $ch - 1 ) << 9 ) | ( ( $bits - 1 ) << 4 );

    my $streaminfo =
          pack( 'n', FLAC_BLOCK_SIZE )   # min block size - must equal the max
        . pack( 'n', FLAC_BLOCK_SIZE )   # max block size - decoders size buffers from this
        . "\0\0\0"                       # min frame size - unknown
        . "\0\0\0"                       # max frame size - unknown
        . pack( 'N2', $hi, 0 )           # rate / channels / depth, total samples 0
        . ( "\0" x 16 );                 # MD5 of the unencoded audio - unknown

    main::INFOLOG && $log->is_info && $log->info( $client->id
        . ": seeked stream - a FLAC header for it (${rate}Hz ${bits}bit ${ch}ch)" );

    # 'fLaC', then a metadata block header: 0x80 = last block, type 0
    # (STREAMINFO), followed by its 24-bit length.
    return 'fLaC' . pack( 'C', 0x80 ) . pack( 'C3', 0, 0, 34 ) . $streaminfo;
}

# ---------------------------------------------------------------------------
# The sized writer
# ---------------------------------------------------------------------------

# Is this url the track LMS is streaming now, as FLAC, with a duration? Only
# then is there a size to state; anything else goes out as it always has.
sub _sizable {
    my ( $client, $seq ) = @_;

    return 0 unless $seq == ( $LATEST{ $client->id } || 0 );

    my $song = eval { $client->controller->songStreamController->song } or return 0;

    return 0 unless ( eval { $song->streamformat } || '' ) eq 'flc';

    return _secsFor($song) > 0 ? 1 : 0;
}

# The seconds of audio the stream will carry: LMS's duration less a seek.
sub _secsFor {
    my $song = shift;

    my $dur = eval { $song->duration } || 0;
    my $off = eval { my $s = $song->seekdata; $s ? $s->{timeOffset} : 0 } || 0;

    return $dur > $off ? $dur - $off : 0;
}

# Will this song's stream be sized by our writer (FLAC, with a duration)? Only
# such a tier 4 track is pre-queued (Player::_handOver), behind a tier 1/3/5
# one or a tier 4 one read whole:
# an unsized one - a live station above all - would be opened by HQPlayer
# long before it plays, so it is held for a load at end of track, as before.
sub canSize {
    my ( $class, $song ) = @_;

    return 0 unless $song && ( eval { $song->streamformat } || '' ) eq 'flc';

    return _secsFor($song) > 0 ? 1 : 0;
}

# Is the stream behind tier 4 url $url - the PLAYING track's, from the player's
# hqURL - whole: every byte read from LMS? The player may then let LMS move on
# to the next song (_armNextTrack, _handOver). By the url, not the newest one
# minted: after a flush() the newest is a queued track LMS has just discarded.
sub isWhole {
    my ( $class, $client, $url ) = @_;

    my $seq = $class->seqOf($url);
    return 0 unless defined $seq;

    my $st = $LIVE{ $client->id } ? $LIVE{ $client->id }{$seq} : undef;

    return $st && $st->{eof} ? 1 : 0;
}

# The track number in a tier 4 url (urlFor's `/hqp/<token>/<seq>.<ext>`), or
# undef. The one parse of it outside _handler (Player::tier4StreamWhole too).
sub seqOf {
    my ( $class, $url ) = @_;

    my ($seq) = ( $url || '' ) =~ m{/hqp/[^/]+/(\d+)\.};

    return $seq;
}

# The player's stream is being stopped (Player::closeStream): every connection
# of ours goes, and the state with it.
sub dropFor {
    my ( $class, $client ) = @_;

    my $live = delete $LIVE{ $client->id } or return;

    _endAll( $_, 'the stream was stopped' ) for values %$live;

    return;
}

sub _newState {
    my ( $client, $seq, $type ) = @_;

    my $id = $client->id;

    # ONE STREAM AT A TIME (see _handler's note): whatever this player was
    # still serving is finished with - ours or LMS's.
    _endAll( $_, 'a new track was asked for' ) for values %{ $LIVE{$id} || {} };
    if ( my $old = $client->streamingsocket ) {
        Slim::Web::HTTP::closeStreamingSocket($old);
    }

    # The previous stream's end-of-stream marker must not end this one (see
    # _handler): nothing of the new song has been read yet.
    @{ $client->chunks } = ();

    my $song = eval { $client->controller->songStreamController->song };
    my $seek = eval { $song->seekdata };

    my $st = {
        seq     => $seq,
        type    => $type,
        secs    => $song ? _secsFor($song) : 0,
        pending => '',                 # read from LMS (or made), not yet written
        n       => 0,                  # every byte of the stream so far
        sent    => 0,                  # written to HQPlayer: where `pending` starts
        made    => _flacPrelude($client), # a header for a byte seek, if one may be missing
        settled => 0,                  # `made` is put in front, or dropped (_settle)
        # A SEEK: the stream does not start at the track's start, so a count
        # of samples in its header (LMS's own, from the whole file) is not
        # this stream's - toldFor goes by the duration left instead.
        seeked  => ( $seek && ( $seek->{sourceStreamOffset} || ( $seek->{timeOffset} || 0 ) > 0 ) ) ? 1 : 0,
        decided => 0,                  # the size is worked out (told, or none)
        conns   => [],                 # EVERY open request, waiting or not
        told    => undef,              # the size stated; undef = none (as before)
        eof     => 0,
    };

    # THE NEWEST KEEP_STATES (review 2026-12-04). A state is made only when
    # HQPlayer asks for a url, but urls are minted for queued tracks a
    # playlist edit then flushes, so "the one before" (seq - 1) was often a
    # url never asked for - and the PLAYING track's state went: isWhole said
    # no (the replacement was held, a gap) and a re-ask of it got a 404.
    # Each state holds at most what was read and not sent (TAIL_HOLD and a
    # chunk; HEAD_MAX for one dropped while its size was worked out).
    my $live = $LIVE{$id} ||= {};
    my @old = sort { $b <=> $a } grep { $_ != $seq } keys %$live;
    delete @{$live}{ @old[ KEEP_STATES - 1 .. $#old ] } if @old >= KEEP_STATES;
    $live->{$seq} = $st;

    main::INFOLOG && $log->is_info && $log->info( "$id: tier 4 track $seq - a sized stream" );

    return $st;
}

# THE HEADER MADE FOR A BYTE SEEK GOES IN FRONT ONLY IF THE STREAM HAS NONE
# (review 2026-12-04). _flacPrelude can only predict from what LMS says; what
# the stream actually starts with is the answer, and the writer has it before
# a byte goes out. A transcode to FLAC (`faad | flac`, `sox ... -t flac`) writes
# its own header from the seek point on, and so does LMS for a track with a
# header processor (HTTP::request's initialAudioBlock): a second one in front
# of it is what HQPlayer would get. Called once 4 bytes are in, or at the end.
sub _settle {
    my ( $client, $st ) = @_;

    return if $st->{settled}++;

    my $made = delete $st->{made};
    return unless defined $made && length $made;

    if ( substr( $st->{pending}, 0, 4 ) eq 'fLaC' ) {
        main::INFOLOG && $log->is_info && $log->info( sprintf
            '%s: track %d - the seeked stream has its own FLAC header: none added', $client->id, $st->{seq} );
        return;
    }

    $st->{pending} = $made . $st->{pending};
    $st->{n}      += length $made;

    return;
}

sub _serve {
    my ( $client, $httpClient, $response, $method, $seq, $type ) = @_;

    my $id = $client->id;

    if ( $method ne 'GET' && $method ne 'HEAD' ) {
        return _fail( $httpClient, $response, 405, 'method not allowed' );
    }

    my $st = $LIVE{$id}{$seq} || _newState( $client, $seq, $type );

    my $range = eval { $response->request->header('Range') };
    my ( $from, $ranged ) = ( 0, 0 );
    if ( defined $range && $range =~ /^\s*bytes\s*=\s*(\d+)\s*-/i ) {
        ( $from, $ranged ) = ( $1 + 0, 1 );
    }

    # LMS's HTTP layer lets go of this socket: from here it is ours.
    Slim::Networking::Select::removeRead($httpClient);
    delete $Slim::Web::HTTP::keepAlives{$httpClient};
    Slim::Utils::Timers::killTimers( $httpClient, \&Slim::Web::HTTP::closeHTTPSocket );

    my $conn = {
        sock => $httpClient, st => $st, client => $client, method => $method,
        from => $from, ranged => $ranged, pos => $from, out => '', hdr => 0,
        write => \&_syswrite,
    };

    push @{ $st->{conns} }, $conn;

    main::INFOLOG && $log->is_info && $log->info( sprintf '%s: track %d %s%s', $id, $seq, $method,
        $ranged ? " from byte $from" : '' );

    _advance($conn);

    return;
}

sub _syswrite { return syswrite( $_[0], $_[1] ) }

# The suite's view of a sized stream's state (and through it, its connection).
sub _stateFor { my ( $id, $seq ) = @_; return $LIVE{$id} ? $LIVE{$id}{$seq} : undef }

# Move a connection on: the size first, then the answer's head, then (a GET)
# the body. Called when it starts, and whenever it was waiting on LMS.
sub _advance {
    my $conn = shift;

    return if $conn->{ended};

    my $st = $conn->{st};

    if ( !$st->{decided} ) {
        return unless _decide($conn);
    }

    if ( !$conn->{answered} ) {
        $conn->{answered} = 1;

        my $a = answerFor( $st, $conn->{method}, $conn->{from}, $conn->{ranged} );

        my $head = "HTTP/1.1 $a->{code} $a->{status}" . CRLF;
        my @h = @{ $a->{headers} };
        while ( my ( $k, $v ) = splice @h, 0, 2 ) { $head .= "$k: $v" . CRLF }
        $head .= CRLF;

        $conn->{out}  = $head;
        $conn->{hdr}  = length $head;
        $conn->{body} = $a->{body};
        $conn->{code} = $a->{code};

        if ( $a->{code} == 416 ) {
            main::INFOLOG && $log->is_info && $log->info( sprintf '%s: track %d - 416 for byte %d (%s)',
                $conn->{client}->id, $st->{seq}, $conn->{from}, $a->{why} );
        }

        # The connection that carries the body: one at a time.
        if ( $a->{body} ) {
            _endConn( $st->{conn}, 'superseded by a new request' ) if $st->{conn} && $st->{conn} != $conn;
            $st->{conn} = $conn;
        }
    }

    Slim::Networking::Select::addWrite( $conn->{sock}, sub { _write($conn) } );

    return;
}

# Read from LMS until the size can be worked out: the FLAC header, to the end
# of its metadata. 1 = decided; 0 = waiting on LMS (woken by _poll).
sub _decide {
    my $conn = shift;

    my $st     = $conn->{st};
    my $client = $conn->{client};

    while ( !$st->{eof} && !defined flacInfo( $st->{pending}, 0 ) && length( $st->{pending} ) < HEAD_MAX ) {
        return 0 unless _feeding( $conn );

        my $ref = $client->nextChunk( WRITE_CHUNK, sub { _wake($conn) } );

        if ( !defined $ref ) {
            if ( Time::HiRes::time() - ( $conn->{idleSince} || Time::HiRes::time() ) >= DECIDE_MAX ) {
                _endConn( $conn, sprintf 'no bytes from LMS in %d s - nothing to answer with', DECIDE_MAX );
                return 0;
            }
            _idle( $conn, 0 );
            return 0;
        }

        if ( !length $$ref ) {
            _sourceEnded( $client, $st );
            last;
        }

        # Bytes came: DECIDE_MAX counts from the last of them, not the first
        # wait - a slow but steady opening (a big picture block) is not dead.
        _busy($conn);

        $st->{pending} .= $$ref;
        $st->{n}       += length $$ref;

        _settle( $client, $st ) if !$st->{settled} && length( $st->{pending} ) >= 4;
    }

    _settle( $client, $st ) unless $st->{settled};

    $st->{decided} = 1;

    if ( $st->{eof} ) {
        # Whole before anything went: its size is simply what it is.
        $st->{told} = $st->{n};
    }
    else {
        $st->{told} = toldFor( flacInfo( $st->{pending}, 1 ), $st->{secs}, $st->{seeked} );
    }

    main::INFOLOG && $log->is_info && $log->info( sprintf '%s: track %d - %s', $client->id, $st->{seq},
        defined $st->{told} ? "$st->{told} bytes stated" : 'no size can be stated - sent without one' );

    return 1;
}

# What a request is answered, by the state of the stream. PURE (the suite pins
# it): { code, status, headers => [k, v, ...], body (1 = send the stream), why }.
sub answerFor {
    my ( $st, $method, $from, $ranged ) = @_;

    my @h = (
        'Content-Type'  => $st->{type} || FALLBACK_TYPE,
        'Cache-Control' => 'no-cache, no-store',
        Connection      => 'close',
    );

    my $fail = sub {
        my ( $why, $total ) = @_;
        return { code => 416, status => 'Requested Range Not Satisfiable', body => 0, why => $why,
            headers => [ @h, ( defined $total ? ( 'Content-Range' => "bytes */$total" ) : () ), 'Content-Length' => 0 ] };
    };

    # No size (not worked out): as tier 4 always was - no length, no ranges.
    if ( !defined $st->{told} ) {
        return $fail->( 'no ranges on a stream with no length' ) if $from > 0;
        return { code => 200, status => 'OK', body => ( $method eq 'GET' ? 1 : 0 ),
            headers => [ @h, 'Accept-Ranges' => 'none' ] };
    }

    # Whole, its total is what it came to; until then, the size told.
    my $total = $st->{eof} ? $st->{n} : $st->{told};

    return $fail->( "byte $from is at or past the end ($total)", $total ) if $from >= $total;

    # NOTHING IS KEPT: a body can start only where the stream has got to.
    return $fail->( "the stream is at byte $st->{sent}, nothing before it is kept", $total )
        if $method eq 'GET' && $from != $st->{sent};

    push @h, 'Accept-Ranges' => 'bytes', 'Content-Length' => $total - $from;
    push @h, 'Content-Range' => sprintf( 'bytes %d-%d/%d', $from, $total - 1, $total ) if $ranged;

    return { code => ( $ranged ? 206 : 200 ), status => ( $ranged ? 'Partial Content' : 'OK' ),
        body => ( $method eq 'GET' ? 1 : 0 ), headers => \@h };
}

sub _write {
    my $conn = shift;

    return if $conn->{ended};

    my $st = $conn->{st};

    for ( 1 .. WRITE_TURNS ) {

        if ( !length $conn->{out} ) {
            # The head has gone: a HEAD, or a 416, is done.
            return _endConn( $conn, $conn->{code} == 416 ? 'answered 416' : 'answered' ) unless $conn->{body};
            return unless _fill($conn);
        }

        my $w = $conn->{write}->( $conn->{sock}, $conn->{out} );

        if ( !defined $w ) {
            return if $! == EAGAIN || $! == EWOULDBLOCK;
            return _endConn( $conn, 'closed by HQPlayer' );
        }

        my $head = $conn->{hdr} > 0 ? ( $w < $conn->{hdr} ? $w : $conn->{hdr} ) : 0;
        $conn->{hdr} -= $head;

        my $body = $w - $head;
        $conn->{pos}  += $body;
        $st->{sent}   += $body;

        substr( $conn->{out}, 0, $w, '' );

        return if length $conn->{out};
    }

    return;
}

# The next bytes for a body: what is pending, else LMS's next chunk. 1 = there
# is something to write; 0 = waiting (or the connection was ended here).
sub _fill {
    my $conn = shift;

    my $st     = $conn->{st};
    my $client = $conn->{client};

    while (1) {
        my $told = $st->{told};

        # AT THE SIZE TOLD.
        if ( defined $told && $conn->{pos} >= $told ) {
            if ( $st->{eof} && $conn->{pos} >= $st->{n} ) {
                _endConn( $conn, 'complete' );
                return 0;
            }

            # The stream runs on past it (a duration that was short): cut
            # here, and the re-ask is told a bigger size (the restate, OVER).
            # The source has not ended here: once it has, the size told is
            # always the true total (_decide; the WHOLE branch below runs in
            # the same call that reads the end), so `eof` never reaches this.
            my $new = $told + int( $told * OVER_STEP );
            $st->{told} = $new;
            _endConn( $conn, "restated - past the $told bytes told, now $new" );
            return 0;
        }

        # THE SOURCE HAS ENDED AND THE SIZE TOLD IS WRONG: close short of the
        # end (TAIL_HOLD bytes are still unsent), and the re-ask from here gets
        # a 206 with the true total (the restate, WHOLE). Never a 416 - see the
        # header: HQPlayer does not take one as the end.
        if ( $st->{eof} && defined $told && $told != $st->{n} ) {
            $st->{told} = $st->{n};
            _endConn( $conn, "restated - whole at $st->{n} bytes, told $told" );
            return 0;
        }

        # What may go now: everything once the end is known, else all but the
        # last TAIL_HOLD bytes read - so the end is never reached unannounced.
        my $avail = length $st->{pending};
        $avail -= TAIL_HOLD unless $st->{eof};

        if ( $avail > 0 ) {
            my $n = WRITE_CHUNK;
            $n = $avail if $avail < $n;
            $n = $told - $conn->{pos} if defined $told && $told - $conn->{pos} < $n;
            $conn->{out} = substr( $st->{pending}, 0, $n, '' );
            _busy($conn);
            return 1;
        }

        if ( $st->{eof} ) {
            _endConn( $conn, 'complete' );
            return 0;
        }

        return 0 unless _feeding( $conn );

        my $ref = $client->nextChunk( WRITE_CHUNK, sub { _wake($conn) } );

        # THE GUARD ONLY WHERE A SIZE WAS TOLD (review 2026-12-04). Its close
        # works because HQPlayer re-asks the bytes it was told it would get.
        # With no length a close IS the end of the track to HQPlayer, and the
        # re-ask would get a 416 anyway (no ranges): the guard would turn a
        # 6-10 s source pause, which HQPlayer survives, into a cut track.
        if ( !defined $ref ) {
            _idle( $conn, defined $told ? 1 : 0 );
            return 0;
        }

        if ( !length $$ref ) {
            _sourceEnded( $client, $st );
            next;
        }

        $st->{pending} .= $$ref;
        $st->{n}       += length $$ref;
    }
}

# Nothing from LMS yet: stop writing, look again every WAKE s (and when LMS's
# callback says it has more), and under the guard close a connection that has
# carried nothing for GUARD_IDLE s.
sub _idle {
    my ( $conn, $guard ) = @_;

    Slim::Networking::Select::removeWrite( $conn->{sock} );

    $conn->{idleSince} ||= Time::HiRes::time();
    $conn->{guard} = $guard;

    Slim::Utils::Timers::killTimers( $conn, \&_poll );
    Slim::Utils::Timers::setTimer( $conn, Time::HiRes::time() + WAKE, \&_poll );

    return;
}

sub _busy {
    my $conn = shift;

    if ( $conn->{idleSince} ) {
        $conn->{idleSince} = undef;
        Slim::Utils::Timers::killTimers( $conn, \&_poll );
    }

    return;
}

sub _wake {
    my $conn = shift;

    return if $conn->{ended} || !$conn->{idleSince};

    Slim::Utils::Timers::killTimers( $conn, \&_poll );
    Slim::Utils::Timers::setTimer( $conn, Time::HiRes::time(), \&_poll );

    return;
}

sub _poll {
    my $conn = shift;

    return if $conn->{ended};

    my $idle = Time::HiRes::time() - ( $conn->{idleSince} || Time::HiRes::time() );

    if ( $conn->{guard} && $idle >= GUARD_IDLE ) {
        return _endConn( $conn, sprintf 'closed short after %.1f s with nothing to send (the idle guard)', $idle );
    }

    _advance($conn);

    return;
}

# Every byte of this track has been read from LMS. Tell the player - one turn
# later, never inside LMS's own call - so it can arm the next track.
sub _sourceEnded {
    my ( $client, $st ) = @_;

    return if $st->{eof}++;

    main::INFOLOG && $log->is_info && $log->info( sprintf '%s: track %d - whole at %d bytes', $client->id, $st->{seq}, $st->{n} );

    my $seq = $st->{seq};
    Slim::Utils::Timers::setTimer( $client, Time::HiRes::time(), sub {
        my $c = shift;
        $c->tier4StreamWhole($seq) if $c->can('tier4StreamWhole');
    } );

    return;
}

# Is this connection's stream the one LMS is feeding this player now? Only that
# one may read from LMS: any other would take the NEXT track's bytes. A
# connection that is not is ended.
sub _feeding {
    my $conn = shift;

    my $st = $conn->{st};
    my $id = $conn->{client}->id;

    return 1 if $LIVE{$id} && ( $LIVE{$id}{ $st->{seq} } || 0 ) == $st
        && $st->{seq} == ( $LATEST{$id} || 0 );

    _endConn( $conn, 'no longer the stream LMS is feeding' );

    return 0;
}

sub _endAll {
    my ( $st, $why ) = @_;

    _endConn( $_, $why ) for @{ $st->{conns} || [] };
    _endConn( $st->{conn}, $why ) if $st->{conn};

    return;
}

sub _endConn {
    my ( $conn, $why ) = @_;

    return if !$conn || $conn->{ended}++;

    Slim::Utils::Timers::killTimers( $conn, \&_poll );
    Slim::Networking::Select::removeWrite( $conn->{sock} );

    my $st = $conn->{st};

    # A write cut short: its bytes were read from LMS and never sent - they are
    # the next ones owed, at `sent`.
    if ( $conn->{body} && $conn->{hdr} <= 0 && length $conn->{out} ) {
        $st->{pending} = $conn->{out} . $st->{pending};
        $conn->{out} = '';
    }

    $st->{conn} = undef if $st->{conn} && $st->{conn} == $conn;
    $st->{conns} = [ grep { $_ != $conn } @{ $st->{conns} || [] } ];

    main::INFOLOG && $log->is_info && $log->info( sprintf '%s: track %d %s%s at byte %d: %s',
        $conn->{client}->id, $st->{seq}, $conn->{method}, $conn->{ranged} ? " from $conn->{from}" : '', $conn->{pos}, $why );

    Slim::Web::HTTP::closeHTTPSocket( $conn->{sock} );

    return;
}

# STREAMINFO and the metadata's length from a FLAC stream's first bytes:
# { rate, channels, bits, minBlock, maxBlock, total, meta }; {} where it is not
# FLAC; undef where more bytes are needed - unless $final, which takes what
# there is (the metadata allowance PAD_MARGIN where its end was not reached).
sub flacInfo {
    my ( $b, $final ) = @_;

    return $final ? {} : undef if !defined $b || length($b) < 4;
    return {} if substr( $b, 0, 4 ) ne 'fLaC';
    return $final ? {} : undef if length($b) < 42;

    my ( $min, $max ) = unpack( 'nn', substr( $b, 8, 4 ) );
    my ( $hi, $lo ) = unpack( 'NN', substr( $b, 18, 8 ) );

    my $meta = flacMetaLength($b);
    return undef if !defined $meta && !$final;

    return {
        rate     => $hi >> 12,
        channels => ( ( $hi >> 9 ) & 7 ) + 1,
        bits     => ( ( $hi >> 4 ) & 31 ) + 1,
        minBlock => $min,
        maxBlock => $max,
        total    => ( $hi & 15 ) * 4294967296 + $lo,
        meta     => defined $meta ? $meta : PAD_MARGIN,
    };
}

# StreamDirect's Format::flacMetaLength, verbatim: the bytes from `fLaC` to the
# first frame, once the given bytes reach the LAST metadata block's header.
sub flacMetaLength {
    my $b = shift;
    return undef unless defined $b && length($b) >= 8 && substr( $b, 0, 4 ) eq 'fLaC';
    my $at = 4;
    while ( $at + 4 <= length $b ) {
        my $w = unpack( 'N', substr( $b, $at, 4 ) );
        $at += 4 + ( $w & 0xFFFFFF );
        return $at if $w & 0x80000000;
    }
    return undef;
}

# StreamDirect's Format::flacMaxBytes, verbatim: the most a FLAC stream of
# $samples can take - every frame verbatim, no encoder writes one bigger.
sub flacMaxBytes {
    my ( $samples, $minBlock, $ch, $bits, $lr ) = @_;
    return undef unless $samples && $samples > 0 && $ch && $ch >= 1 && $ch <= 8 && $bits && $bits >= 4 && $bits <= 32;
    $minBlock = 16 unless $minBlock && $minBlock >= 16;
    my $frames   = int( ( $samples + $minBlock - 1 ) / $minBlock );
    my $perFrame = 16 + $ch * int( ( $bits + 14 ) / 8 ) + 2 + 1;
    my $perPair  = ( $ch == 2 && !$lr ) ? 2 * $bits + 1 : $ch * $bits;
    return $frames * $perFrame + int( ( $samples * $perPair + 7 ) / 8 );
}

# The size a FLAC stream is told (StreamDirect's `_boundFor` without `sizecap`):
# its metadata + FLAC's most for its samples - STREAMINFO's count where the
# encoder stated one and the stream starts at the track's start (not a seek:
# a header made for one says 0, and LMS's own header counts the whole file),
# else LMS's duration left + PAD_SLACK and one block. undef where it cannot be
# worked out (not FLAC, no rate, no duration): sent without a size, as before.
sub toldFor {
    my ( $info, $secs, $seeked ) = @_;

    return undef unless $info && $info->{rate} && $info->{channels} && $info->{bits};

    my $samples = ( $info->{total} && !$seeked ) ? $info->{total} : 0;

    if ( !$samples ) {
        return undef unless $secs && $secs > 0;
        my $block = ( $info->{maxBlock} && $info->{maxBlock} >= 16 ) ? $info->{maxBlock} : 65535;
        $samples = int( ( $secs + PAD_SLACK ) * $info->{rate} ) + $block;
    }

    my $max = flacMaxBytes( $samples, $info->{minBlock}, $info->{channels}, $info->{bits}, 0 ) or return undef;

    return $info->{meta} + $max;
}

# Reverse of tokenFor.  Scanning the client list rather than keeping a map
# means there is no registry to get out of step with the players that exist.
sub _clientFor {
    my $token = shift;

    for my $client ( Slim::Player::Client::clients() ) {
        return $client if __PACKAGE__->tokenFor( $client->id ) eq $token;
    }

    return undef;
}

# What LMS has actually decided to stream, which is not necessarily what
# formats() asked for: the source format, the transcode table and the bitrate
# cap all get a say. Reading it here rather than at mint time means the header
# is right even if that decision changed after the url was handed over.
sub _contentType {
    my $client = shift;

    my $type = eval {
        my $sc   = $client->controller->songStreamController or return;
        my $song = $sc->song                                 or return;
        my $fmt  = $song->streamformat                       or return;

        return $Slim::Music::Info::types{$fmt};
    };

    if ( !$type ) {
        main::INFOLOG && $log->is_info && $log->info(
            $client->id . ': no stream format yet, falling back to ' . FALLBACK_TYPE );

        return FALLBACK_TYPE;
    }

    return $type;
}

sub _fail {
    my ( $httpClient, $response, $code, $text ) = @_;

    $response->code($code);
    $response->content_type('text/plain');
    $response->header( Connection => 'close' );

    Slim::Web::HTTP::addHTTPResponse( $httpClient, $response, \$text );

    return;
}

# ---------------------------------------------------------------------------
# TIER 3 - a local file in a format HQPlayer cannot decode
# ---------------------------------------------------------------------------
#
# HQPlayer's mime table has no m4a/mp4/aac/alac entry, so those have to be
# transcoded on the way out.  LMS already does that, correctly and without
# blocking, at /music/<id>/download.<ext> - and 0.2.31 moved this tier OFF that
# url because the transcode arrived `Transfer-Encoding: chunked` and HQPlayer
# DOES NOT DE-CHUNK: it reads the chunk-size lines as audio and its FLAC
# decoder tears itself apart on them (lost sync / unparseable stream / CRC
# error).  That was the garbled-mp4 report.
#
# THE CHUNKING IS THE ONLY THING WRONG, AND IT IS ONE `if`.  From LMS's own
# Slim::Web::HTTP::downloadMusicFile:
#
#     my $is11 = $response->request->protocol eq 'HTTP/1.1';
#     if ($is11) {
#         # Use chunked TE for HTTP/1.1 clients
#         $response->header( 'Transfer-Encoding' => 'chunked' );
#     }
#
# and `$is11` is what every write in its non-blocking writer then branches on -
# false means raw bytes and close-at-EOF, which is exactly the framing tier 4
# hand-rolls and HQPlayer is happy with.  Confirmed against the live server:
# the same url over HTTP/1.0 answers with no Transfer-Encoding and a valid
# body; over HTTP/1.1 it chunks.  HQPlayer asks in 1.1, which is why it broke.
#
# So: take the request, say HTTP/1.0 on its behalf, and hand it to LMS.
#
# WHY THIS AND NOT THE TIER 4 ENDPOINT.  0.2.31 routed tier 3 through the
# player stream above, which fixed the framing but cost gapless: that endpoint
# IS the player stream, it draws on $client->chunks, and there is one of those
# per player - so a pre-queued second track would fight the one playing (and
# _handler would close its socket outright).  This route touches none of that.
# Every request is an independent transcode of a numbered track, so two can be
# open at once and tier 3 can be pre-queued exactly like tier 1.  Gapless is
# back and the audio is still correctly framed.
#
# NOT SEEKABLE - a transcode has no length, so LMS answers `Accept-Ranges:
# none`.  Same as before; _queueTrack does not send <Seek> for this tier.

# The url HQPlayer is given.  It has to contain `download.<ext>` because that
# is the regex downloadMusicFile reads the output format out of. Keep this
# generated route path-only; it needs no parameters and a stable canonical URL
# is easier for both LMS and HQPlayer to identify.
sub downloadUrlFor {
    my ( $class, $base, $id, $ext ) = @_;

    return $base . DOWNLOAD_PREFIX . $id . '/download.' . ( $ext || 'flac' );
}

sub _downloadHandler {
    my ( $httpClient, $response ) = @_;

    return unless $httpClient && $httpClient->connected;

    my $request = $response->request;
    my $path    = eval { $request->uri->path } || '';

    my ($id) = $path =~ m{^/hqp3/(\d+)/download\.};

    if ( !$id ) {
        $log->warn("malformed tier 3 download request $path");
        return _fail( $httpClient, $response, 404, 'no such track' );
    }

    # SET THE STATUS CODE.  A RAW FUNCTION IS HANDED AN "ALMOST UNMODIFIED"
    # RESPONSE OBJECT AND LMS NEVER SETS A CODE ON IT - the dispatcher's own
    # comment says "$rawFunc shall call addHTTPResponse", and it means all of
    # it.  downloadMusicFile sets a code only on its ERROR paths (406, 400), so
    # a successful download went out with the code missing entirely:
    #
    #   HTTP/1.1  <-- sprintf("%s %s %s", protocol, code, message), code empty
    #
    # LMS's own /music/ route works because the ordinary page path sets the code
    # before dispatch; a raw function is on its own.  _handler and _fail both
    # set one, which is exactly why tier 4 and our 404s worked while every tier
    # 3 download produced a headerless-looking response.
    #
    # HQPlayer's reader parses the code out of that line and gets an empty
    # string, which is the whole of the reported failure:
    #
    #   clPlaylist::AddURI(".../hqp3/470893/download.flac"):
    #     clStreamReaderHTTP::clStreamReaderHTTP(): clString::ToUInt(): not an integer ''
    #
    # ALAC, AAC and everything else in an m4a wrapper therefore never played on
    # tier 3 at all - shipped broken in 0.2.32 and not heard until 2026-08-30,
    # because the offline suite stubs downloadMusicFile and never sees a socket.
    $response->code(200);

    # downloadMusicFile reads the request's protocol to decide
    # whether to chunk, and nothing else in it cares - the transcode, the
    # non-blocking writer and the headers are identical either way.
    $request->protocol('HTTP/1.0');

    # downloadMusicFile matches `download\.([^\?]+)` against the request uri to
    # pick the output format, and our path already carries it - but point the
    # uri at the canonical route as well so anything it logs reads sensibly and
    # any future parsing of that uri finds what it expects.
    my $ext = $path =~ m{download\.([^/?]+)$} ? $1 : 'flac';
    eval { $request->uri( '/music/' . $id . '/download.' . $ext ) };

    main::INFOLOG && $log->is_info && $log->info(
        "tier 3 download: track $id as $ext, unchunked" );

    # Returns a false value when the id is not a local song, in which case
    # nothing has been written to the socket yet and we still owe a response.
    return if Slim::Web::HTTP::downloadMusicFile( $httpClient, $response, $id );

    $log->warn("tier 3 download: track $id is not a local file");

    return _fail( $httpClient, $response, 404, 'not a local track' );
}

1;
