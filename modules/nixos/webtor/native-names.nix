# Names and loopback ports of the native Webtor services (./native.nix),
# shared with ./default.nix (egress table, provision, backup). The ports
# replace the container's private 8090-8103/4222/6379/50051-50053 (its own
# network namespace) on this host's loopback: 3350-3369, after the other
# self-hosted services' 3333-3348; ./native.nix gates them to uid webtor.
{
  db = {
    app = "webtor";
    vault = "webtor_vault";
  };
  ports = {
    web-ui = 3350;
    rest-api = 3351;
    torrent-store = 3352;
    magnet2torrent = 3353;
    torrent-web-seeder = 3354;
    torrent-http-proxy = 3355;
    content-transcoder = 3356;
    content-prober = 3357;
    content-prober-http = 3358;
    content-prober-probe = 3359;
    torrent-archiver = 3360;
    srt2vtt = 3361;
    external-proxy = 3362;
    vault = 3363;
    nginx-vod = 3366;
    s3 = 3367;
    nats = 3368;
    redis = 3369;
  };
}
