# can-auto-unlock: may this server be rebooted unattended, i.e. will its
# root come back without a passphrase? Run on the target by the deploy
# tools before every reboot (../infra-space/auto-deploy/auto-deploy.sh;
# the fleet-change-delegation skill's deploy-parallel.sh goes through it).
#
#   bash -s -- PEER... < can-auto-unlock.sh
#
# PEER = ADDRESS%DEV of a Tang server that unlocks this root (the
# machine's hyper.selfHeal.bootHealth.tangPeers: vit <-> som). Unencrypted
# root: yes. Encrypted root (ZFS encryptionroot, or dm-crypt under the root
# device): yes only while one PEER's Tang answers on TCP 7654 right now.
# Anything unreadable fails closed. Prints one line; exit 0 yes, 1 no.
src=$(findmnt -no SOURCE /) || { echo "no: cannot read the root mount"; exit 1; }
fs=$(findmnt -no FSTYPE /)
if [ "$fs" = zfs ]; then
  er=$(zfs get -H -o value encryptionroot "$src" 2>/dev/null) || { echo "no: cannot read $src's encryption"; exit 1; }
  if [ "$er" = - ]; then
    # native encryption off: the pool's vdevs may still sit on dm-crypt
    vdevs=$(zpool status -P "${src%%/*}" 2>/dev/null | grep -o '/dev/[^ ]*') || { echo "no: cannot read the vdevs of ${src%%/*}"; exit 1; }
    for d in $vdevs; do
      t=$(lsblk -nso TYPE "$d" 2>/dev/null) || { echo "no: cannot read the device stack of $d"; exit 1; }
      if printf '%s\n' "$t" | grep -qx crypt; then src="$src (vdev $d)"; er=dm-crypt; fi
    done
  fi
  if [ "$er" = - ]; then echo "yes: root $src not encrypted"; exit 0; fi
  what="ZFS root $src (encryption root $er)"
else
  types=$(lsblk -nso TYPE "$src" 2>/dev/null) || { echo "no: cannot read the device stack of $src ($fs)"; exit 1; }
  if ! printf '%s\n' "$types" | grep -qx crypt; then echo "yes: root $src not encrypted"; exit 0; fi
  what="encrypted root $src"
fi
[ $# -gt 0 ] || { echo "no: $what and no Tang peer to unlock it (passphrase at boot)"; exit 1; }
for p in "$@"; do
  # our own address is no peer: it would "answer" with this machine's Tang
  if ip -6 -o addr show dev "${p#*%}" 2>/dev/null | grep -qF " ${p%%%*}/"; then
    echo "no: Tang peer $p is this machine's own address"
    exit 1
  fi
  # shellcheck disable=SC2016 # $1 expands in the inner bash
  if timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/7654"' _ "$p" 2>/dev/null; then
    echo "yes: $what, Tang peer $p answers"
    exit 0
  fi
done
echo "no: $what and no Tang peer answers ($*)"
exit 1
