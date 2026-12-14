[
  "/home/**/cache/"
  "/home/*/.cabal"
  "/home/*/.cache"
  "/home/*/.cargo"
  "/home/*/.config/Ferdium/Cache"
  "/home/*/.config/Ferdium/Partitions"
  "/home/*/.config/Mullvad VPN"
  "/home/*/.config/VSCodium"
  "/home/*/.local/share/containers"
  "/home/*/.local/share/Steam/steamapps/common"
  "/home/*/.local/share/TelegramDesktop"
  "/home/*/.local/share/TelegramDesktop/tdata/user_data/cache"
  "/home/*/.local/state/wireplumber"
  "/home/*/.nix-portable"
  "/home/*/.node-gyp"
  "/home/*/.npm"
  "/home/*/.platformio"
  "/home/*/.stack"
  "/home/*/.vagrant.d"
  "/home/*/.youtube-dl-gui"
  "/home/*/**/DawnCache"  # electron
  "/home/*/**/GPUCache"  # electron
  "/home/*/temp"
  "/home/*/bigfiles"
  "/home/*/VirtualBox VMs"
  "/home/*/.local/share/clan/"
  # sbox session scratch (omp worktree clones; see nixos/sbox-omp-worktrees.nix)
  "/home/*/.local/share/sbox/scratch"
  # agents' worktrees (omp task isolation, PR checkouts): scratch-like,
  # aged out after 15 days (nixos/afk-worktree-age-out)
  "/home/*/.omp/wt"
  "/home/*/.omp/profiles/*/wt"

  # filter out nix dev-shell builds
  "/home/**/*.o"
  "/home/**/nix/outputs"

  # invokeai models
  "/home/**/invokeai/models"
  "/home/*/.ollama"

  # localai models (manually specified via CLI args)
  "/home/*/.local/share/localai/"

  # Webtor vault: re-downloadable films (6-80 GB each); its storage moves to
  # bam's /vault (docs/webtor-vault-storage.md), never into the backup
  "/var/lib/webtor/state/storage/vault"
]
