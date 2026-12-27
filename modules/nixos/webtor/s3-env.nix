# Environment of Webtor's S3 store (versitygw, posix backend), shared by the
# container (./default.nix) and the native unit (./native.nix).
# Without this, versitygw saves an object as an O_TMPFILE it then links into
# the bucket. On ZFS that link waits for the pool's next transaction group
# while it holds the bucket directory: on a busy pool saves queue up at
# seconds each, and every lookup of a torrent Webtor does not know waits
# behind them, past rest-api's 10 s (som 2026-12-28: minutes; a torrent
# nobody had played did not start). With it: a named file in the bucket's
# .sgwtmp, renamed into place. The price, for every bucket on ZFS (posters,
# subtitles, torrents): a power cut loses saves the pool has not committed yet
# (seconds, more on a busy one), as it does for any program that does not
# fsync.
{
  VGW_DISABLE_OTMP = "true";
}
