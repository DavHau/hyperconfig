# Stefan's parquet container slot (not his agent's slot `stefan`): root
# with his keys, /vault/parquet read-only. id 24, isolated, v6
# 2405:9800:b901:94e3::5107:18 (container slots: ./container-slots.nix).
# The asof API (./asof-api.nix, api.slots): read-only token at
# /run/credentials/@system/asof-api-token, URL in
# /var/lib/container-slot/managed/asof-api-url; only that address and
# port open out of the isolation.
{
  services.container-slots.slots.stefan-pq = {
    id = 24;
    mode = "isolated";
    deployKeys = (import ../../modules/nixos/users/stefan-keys.nix).login;
    # Reads land on bam as slot-stefan-pq:vault-ro, which bam's ACLs admit
    # read-only on /vault/parquet only (../../modules/nixos/vault-ids.nix).
    shares."/vault/parquet" = {
      source = "/vault/parquet";
      user = "slot-stefan-pq";
      readOnly = true;
    };
  };

  # Stefan reaches this slot from his som login (som's known_hosts has
  # it; the slot logs som's address as the source). That login is also
  # the agent stefan's account, a noLan user (./hermes-agents-data.nix),
  # so its uid may reach the slot's ssh, and sshd forwards there (-J).
  hyper.ztEuLanGuard.noLan = {
    allow.stefan = [
      {
        address = "2405:9800:b901:94e3::5107:18";
        ports = [ 22 ];
      }
    ];
    sshLocalForwards.stefan = [ "[2405:9800:b901:94e3::5107:18]:22" ];
  };

  users.users.slot-stefan-pq = {
    isSystemUser = true;
    uid = 1219;
    group = "vault-ro";
    description = "stefan-pq container slot's read-only identity on /vault/parquet";
  };
}
