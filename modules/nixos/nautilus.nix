# Nautilus right-click "Open in Ghostty" (folder background and folder
# items), via the nautilus-open-any-terminal extension. gvfs is Nautilus'
# backend for phones over USB (MTP, e.g. GrapheneOS "File transfer"),
# trash and network locations; udisks2 mounts USB drives from it.
{
  programs.nautilus-open-any-terminal = {
    enable = true;
    terminal = "ghostty";
  };
  services.gvfs.enable = true;
  services.udisks2.enable = true;
}
