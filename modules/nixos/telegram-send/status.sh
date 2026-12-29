# status.sh <exit status of the send's systemd-run>: exits with what it means
# to the caller (./default.nix, sendCmd): 0 sent, 1 surely not sent, 3 may
# have arrived, 4 daily cap. send.py says "not sent" with 10: systemd-run
# itself ends with 1 when the unit timed out or ran out of memory, which can
# be after the message went out. Whatever send.py did not say is a 3.
case "$1" in
  0 | 3 | 4) exit "$1" ;;
  10) exit 1 ;;
esac
echo "fleet-telegram-send: the send unit ended with $1; it may have arrived" >&2
exit 3
