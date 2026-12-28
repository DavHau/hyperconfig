# Which machine keeps the backups of which machine's container slots
# (./default.nix sends, ./server.nix stores).
{
  # null: off. A new target needs its line in `servers`.
  clients = {
    som = "nas";
    # Off until the slot's user agreed to it and to the machine that gets it
    # (a slot belongs to its user). To switch it on: nas = "bam";
    nas = null;
  };

  # Repos: <directory>/<client>/<slot>.
  servers = {
    # An encrypted dataset whose snapshots (30 daily, 6 monthly:
    # machines/nas/automount/snapshots.nix) no backup key can touch.
    nas = {
      address = "nas.d";
      directory = "/pool11/enc/clan-backup/slots";
    };
    # No snapshots there: whoever steals a slot's key can delete its backup.
    bam = {
      address = "bam.d";
      directory = "/var/lib/slot-backup-repos";
    };
  };

  # Size limit of a slot's repo, held by the server; a full one fails the
  # job. Well above what each holds today, compressed, with five weeks of
  # changes; raise it with a slot that grows.
  quota = "100G";
  quotas = {
    som.asof = "500G";
    som.asof-agents = "250G";
    nas.roman = "1T";
  };
}
