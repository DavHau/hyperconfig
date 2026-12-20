# content-transcoder's 4K and GPU settings, for both variants (./default.nix's
# container, ./native.nix's unit): a video over 1080p a browser can't get
# passed through (no UHD HEVC decoder, Dolby Vision 5/7, the source check
# failed) is encoded down to 1080p instead of refused
# (../../../pkgs/webtor/content-transcoder-vaapi-1080p.patch); with
# `hyper.webtor.vaapiDevice` the encode runs on that GPU (mesa's VAAPI
# drivers, radeonsi on som), in software after a failed GPU run.
{ lib, pkgs, cfg }:
{
  MAX_TRANSCODE_HEIGHT = "1080";
}
// lib.optionalAttrs (cfg.vaapiDevice != null) {
  VAAPI_DEVICE = cfg.vaapiDevice;
  LIBVA_DRIVERS_PATH = "${pkgs.mesa}/lib/dri";
}
