# Changelog

All notable changes to **HQPlayer Bridge** are recorded here. This file records
what users receive: one entry per release published to `main`. Per-version
development notes live in `CLAUDE.md`.

## 1.0.57 — 2026-12-29

A setting for local files that drop out on a slow or busy network.

### Improvements

- **Freewheel for local files, On or Off.** HQPlayer normally fetches each
  track as fast as it can. With large files such as DSD, that can strain a
  slow or busy network and cause dropouts. The new setting, on the plugin's
  settings page, turns it off for your own music files. It starts as On, so
  nothing changes unless you turn it off, and streaming services always keep
  it on.

## 1.0.56 — 2026-12-06

Track changes that stay in step, and a pause at the end of a track that
resumes on the next one.

### Fixes

- **LMS follows a sample-rate change between streaming tracks.** When the
  next Qobuz or TIDAL track had a different sample rate, HQPlayer moved on
  to it but LMS could stay on the previous track and stop. LMS now follows
  HQPlayer into the next track.
- **More time for the output to settle between tracks.** The bridge now
  waits up to 10 seconds, instead of 3, for HQPlayer to start the next
  track, so the next track is no longer reloaded when the output takes more
  than 3 seconds to settle.
- **Pausing as a track ends.** A pause pressed in the last moment of a track
  could reach HQPlayer just after it finished. HQPlayer then went back to
  the start of that track, and play replayed it. Play now starts the next
  track. A pause anywhere else resumes where it left off, as before.

## 1.0.54 — 2026-12-04

TIDAL Hi-Res, HQPlayer's output shown in Material, and seeking that works on every route.

### Improvements

- **TIDAL Hi-Res plays.** HQPlayer cannot decode TIDAL's Hi-Res streams, so
  they are not handed to it directly. LMS turns them into FLAC first, and
  HQPlayer plays that at the track's full resolution. TIDAL at CD quality is
  still fetched by HQPlayer straight from TIDAL.
- **HQPlayer's output shown in Material.** Material now shows the rate and
  bit depth HQPlayer actually outputs (for example 11289600 Hz / 1 bit for
  DSD) as **Transcoded**, next to the **Source**. A change made in HQPlayer
  mid-track shows within a second. Needs LMS 9.2 or later; earlier servers
  don't show these fields.

### Fixes

- **Seeking in Qobuz and TIDAL tracks.** A seek in a track that HQPlayer
  fetches straight from the service now stays on that direct stream.
- **Seeking and gapless when LMS converts the stream.** When LMS has to
  convert a stream into a format HQPlayer can play, seeking lands where you
  asked, and the next track now joins without a gap.

## 1.0.40 — 2026-10-01

A settings page for connecting to HQPlayer by IP address, a one-tap HQPlayer
restart from Lyrion, and a bridge that stays in step when HQPlayer restarts or
is driven from its own screen.

### Improvements

- **Connect to HQPlayer by IP address.** A new settings page (Settings →
  Plugins → HQPlayer Bridge, or the **Settings** row in Apps) chooses how
  HQPlayer is found: **Automatically**, the default, or **Only at the
  addresses below**, for an HQPlayer on another subnet or VLAN, or on a
  network that blocks multicast. An address is saved only if HQPlayer answers
  there, and the page says what each save did. A player is identified by
  HQPlayer's name, so changing its address brings back the same player with
  its settings and playlist. Updates never change your choice.
- **Restart HQPlayer from Lyrion.** A **Restart** row under HQPlayer Live View
  in Apps restarts HQPlayer with its saved settings. That is what you need
  after power-cycling an NAA endpoint, and unlike HQPlayer's *Refresh devices*
  it keeps your output mode. It needs the small optional `hqrestart` helper
  (Python 3.7+) on the HQPlayer machine. It runs on macOS and Linux, and has
  been tested on macOS so far.
- **Live view: choose which HQPlayer you control.** With more than one
  instance, a row of names above the panel picks the one you see and drive.
  **Auto** follows whichever is playing, and the choice is remembered in that
  browser.
- **Live view: the service badge on the cover.** A streamed track's cover
  carries the service's badge, as Material shows it on its own lists.
- **Skip back in HQPlayer is followed.** Skipping back to an earlier track in
  HQPlayer's own playlist while it plays moves LMS to that track too.
- **New HQPlayers appear sooner.** A second HQPlayer switched on while another
  is connected used to take up to 10 minutes to show up. It now takes about
  15 seconds.
- **Connected means connected.** A player shows as connected only while
  HQPlayer is actually answering, as Lyrion's own players do, so an HQPlayer
  that is switched off no longer looks available. Its player is forgotten after
  5 minutes, as Lyrion does, instead of 15.

### Fixes

- **HQPlayer no longer plays on under a stopped LMS.** If the Bridge loses
  touch with HQPlayer mid-track (HQPlayer restarted, or a network drop), LMS
  stops and nothing is sent until the link is back. HQPlayer is then stopped
  too if it is still playing LMS's track. Nothing starts again by itself.
- **Play pressed while HQPlayer is unreachable stops cleanly.** It used to skip
  through the playlist, two tracks on, before giving up.
- **HQPlayer's own playback is left alone.** Music started from HQPlayer's own
  screen no longer resumes a paused LMS or plays LMS's track over it. Press
  play in LMS and it loads its own track again.
- **An address change no longer splits one HQPlayer into two players.** When
  HQPlayer's machine moved to a new address, the old address could count as a
  second HQPlayer, and the player carrying your settings was replaced.
- **The live view finishes loading.** It used to keep the browser's loading
  spinner going for over a minute after the page had appeared.
- **A quieter log.** A lost link is reported once per outage instead of on
  every retry, and the plugin's log now defaults to warnings only.

### Behaviour change

- **Sync groups are not supported.** An HQPlayer player can't be synced with
  other players, and a sync group that includes one won't play. Play HQPlayer
  on its own.

## 1.0.2 — 2026-09-17

Streamed cover art now reaches the endpoint from Lyrion on your own network,
instead of from the streaming service over the internet.

### Improvements

- **Streaming covers are served by Lyrion.** Qobuz, Tidal, Spotify and radio
  artwork now goes out through Lyrion's image proxy, so the endpoint fetches
  every cover from the server on the LAN, just as it already did for library
  albums. It no longer has to open an HTTPS connection to a service's CDN at
  every track change.
- **Streaming covers are sized like library covers.** Every cover is capped at
  600x600, so large service artwork such as Tidal's 1280x1280 no longer goes to
  the endpoint at full size.

### Fixes

- **Covers with no file type stay JPEGs.** Some services (Spotify, for example)
  hand out cover URLs with no file extension. The proxy would have re-encoded
  them as PNGs about three times the size; they are now requested as JPEGs.

### Behaviour change

- **A dead streaming cover now shows a radio icon.** When a service's cover
  link has expired or can't be fetched, the endpoint shows Lyrion's radio
  placeholder, as Lyrion's own screens do, where it used to show nothing.

## 1.0.0 — 2026-09-11

**First stable release.** No functional change from 0.2.87 — this build marks
the plugin as feature-complete and ready for general use, and is the version
submitted to Lyrion's own plugin repository. See the 0.2.87 entry below, and
the full per-version history in `CLAUDE.md`, for everything that led here.

## 0.2.87 — 2026-09-11

A reliability release for track hand-overs, pre-queuing and control-command
ordering. No new features — every item below fixes a way the bridge could
already lose a beat, most of them narrow timing cases rather than anything
heard on ordinary playback.

### Playback

- **A stop is now told apart from the playlist running out.** HQPlayer's own
  playlist cursor is read on every stopped push, so a track stopped at
  HQPlayer's own front end is followed as a stop — instead of, in a narrow
  case, silently loading the next queued track and carrying on.
- **A held next track is no longer reloaded once it has already played.**
  The same cursor tells a hand-over that never happened apart from one that
  played through and was missed, so a track can no longer be replayed after
  a missed hand-over.
- **Slow and refused pre-queues no longer force an audible full reload.** An
  append still in flight when the current track ends is now given the same
  grace window already used for an acknowledged one, instead of falling
  straight through to a Stop/Clear/Add/Play reload.
- **The current track's reported format no longer flips early.** Resolving
  the next track no longer overwrites the tier shown for the one still
  playing; it is promoted only once the hand-over is confirmed.
- **A skip or playlist edit that arrives mid-load no longer waits behind
  stale work.** Commands superseded by a newer one are now cancelled out of
  the control queue by scope, so the load the user actually asked for is not
  held up by one that no longer matters.

### Artwork

- **Cover art now stays with its own track through a hand-over**, instead of
  flashing off and back on at the boundary.
- **Local artwork is capped at 600×600 before it reaches the endpoint**,
  instead of serving the original file at full resolution — some library
  covers ran to several megabytes at full size.

### Housekeeping

- Removed an unused, superseded framer left over from before the live status
  reader, and a vendor source copy that had been committed twice. No
  behaviour change.

## 0.2.77 — 2026-09-06

**First published release.** Presents each HQPlayer instance on the network as a
native Lyrion player, driven over HQPlayer's own XML control API. It replaces the
`squeeze2upnp` UPnP bridge and adds no audio stage of its own: HQPlayer fetches
the music from Lyrion itself.

### Playback

- **Your library, bit-perfect.** FLAC, WAV, AIFF, DSF/DFF, WavPack, MP3 and Ogg
  are handed over as the original file, including native DSD. ALAC, AAC and M4A —
  which HQPlayer cannot decode — are converted by Lyrion on the way out and
  served on a route of the plugin's own.
- **Streaming at full rate.** Qobuz and Tidal are handed to HQPlayer as the
  service's own URL, so it fetches them directly with no proxy or transcode.
  Deezer and internet radio go through Lyrion.
- **Gapless** on the library and on direct streaming: the next track goes into
  HQPlayer's own playlist before the current one ends, so HQPlayer makes the join.
- **ReplayGain** for library *and* streaming tracks, sent with the track exactly
  as Lyrion calculated it.
- **Artwork** reaches HQPlayer and its display, from the library or a service.

### Control

- **Volume both ways** — the Lyrion slider moves HQPlayer, and HQPlayer's own
  volume moves the slider. One slider step is one dB, and the range is read from
  HQPlayer at connect. Setting the player to fixed volume in Lyrion's own audio
  settings is honoured and never overridden.
- **Pause from either end** — pausing at HQPlayer or on the endpoint's remote
  pauses Lyrion too, within a second. Stop, seek and end-of-track likewise.
- **Found automatically**, with a stable player identity: prefs, playlist and
  sync group survive HQPlayer changing IP address.

### HQPlayer Live View

A page of its own, opened from **Apps → HQPlayer Bridge** or pinned as a Material
home-screen tile. Updates every second and shows what's playing, transport and
volume controls, and the live signal path — source format, output format, filter,
shaper and processing speed. It follows Material's theme and icons, and works on
a phone in either orientation.

### Known limitations

The player shows as present even when HQPlayer is off; a silent output-format
mismatch can only be seen in HQPlayer's own log; a sample-rate change between
tracks is audible; radio track names stop updating after the stream starts; and
HQPlayer's repeat setting is turned off while the bridge is connected. Selecting
HQPlayer's DSP settings, browsing HQPlayer's library, HTTP authentication and
multi-room sync with hardware players are not supported. See the README.
